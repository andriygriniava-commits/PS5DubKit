import Foundation
import Combine
import CoreImage
import CoreVideo
import QuartzCore
import Vision
import AVFoundation
import Translation

/// Область субтитрів у частках кадру відео (початок координат - лівий верхній кут).
struct SubtitleRegion: Codable, Equatable {
	var x: Double = 0.10
	var y: Double = 0.78
	var width: Double = 0.80
	var height: Double = 0.14

	func clamped() -> SubtitleRegion {
		var r = self
		r.width = min(max(r.width, 0.05), 1.0)
		r.height = min(max(r.height, 0.03), 1.0)
		r.x = min(max(r.x, 0.0), 1.0 - r.width)
		r.y = min(max(r.y, 0.0), 1.0 - r.height)
		return r
	}
}

/// Режим перекладу. За замовчуванням - на пристрої (без ключа й інтернету).
enum TranslationMode: String, CaseIterable, Identifiable {
	case device
	case geminiThenDevice
	var id: String { rawValue }
	var label: String {
		switch self {
		case .device: return "На пристрої (основний)"
		case .geminiThenDevice: return "Gemini якісніше, при ліміті - на пристрої"
		}
	}
}

/// Мови, з яких перекладаємо (мова субтитрів у грі). Цільова завжди українська.
struct DubbingLanguage: Identifiable {
	let id: String
	let name: String
}

let dubbingSourceLanguages: [DubbingLanguage] = [
	DubbingLanguage(id: "en", name: "Англійська"), DubbingLanguage(id: "ru", name: "Російська"),
	DubbingLanguage(id: "de", name: "Німецька"), DubbingLanguage(id: "fr", name: "Французька"),
	DubbingLanguage(id: "es", name: "Іспанська"), DubbingLanguage(id: "it", name: "Італійська"),
	DubbingLanguage(id: "pl", name: "Польська"), DubbingLanguage(id: "pt-BR", name: "Португальська (Бразилія)"),
	DubbingLanguage(id: "tr", name: "Турецька"), DubbingLanguage(id: "ja", name: "Японська"),
	DubbingLanguage(id: "ko", name: "Корейська"), DubbingLanguage(id: "zh-Hans", name: "Китайська (спрощена)")
]

/// Конвеєр озвучки: кадр з Remote Play -> вирізання рамки -> OCR (Apple Vision) -> переклад (Gemini) -> озвучка.
/// processFrame викликається з відеопотоку декодера: тут лише дешева перевірка часу, важка робота йде в черзі.
public final class DubbingController: ObservableObject {

	public static let shared = DubbingController()

	// MARK: Стан для інтерфейсу

	@Published var isEnabled: Bool {
		didSet {
			UserDefaults.standard.set(isEnabled, forKey: "Dub.enabled")
			lock.lock(); mirrorEnabled = isEnabled; lock.unlock()
			if isEnabled {
				setStatus("Очікую субтитри...")
			} else {
				speech.stop()
				setStatus("Вимкнено")
			}
		}
	}
	@Published var showRegion: Bool {
		didSet { UserDefaults.standard.set(showRegion, forKey: "Dub.showRegion") }
	}
	@Published var region: SubtitleRegion {
		didSet {
			let clamped = region.clamped()
			if clamped != region { region = clamped }
			if let data = try? JSONEncoder().encode(clamped) { UserDefaults.standard.set(data, forKey: "Dub.region") }
			lock.lock(); mirrorRegion = clamped; lock.unlock()
		}
	}
	@Published var apiKey: String {
		didSet { translator.setApiKey(apiKey) }
	}
	@Published var mode: TranslationMode {
		didSet {
			UserDefaults.standard.set(mode.rawValue, forKey: "Dub.mode")
			work.async { self.cache.removeAll() }
		}
	}
	@Published var sourceLanguage: String {
		didSet {
			UserDefaults.standard.set(sourceLanguage, forKey: "Dub.source")
			work.async { self.cache.removeAll() }
			refreshDeviceStatus()
		}
	}
	@Published var deviceStatus: String = "Перевіряю..."
	@Published var keyStatus: String = "Ключ не перевірено"
	@Published var keyOK: Bool = false
	@Published var pipelineStatus: String = "Вимкнено"
	@Published var lastRecognized: String = "-"
	@Published var lastTranslation: String = "-"
	@Published var framesChecked: Int = 0
	@Published var textsFound: Int = 0
	@Published var translated: Int = 0
	@Published var failures: Int = 0
	@Published var voiceInfo: String = ""

	// MARK: Службове

	private let translator = GeminiTranslator()
	private let speech = SpeechOutput()
	private let ciContext = CIContext()
	private let work = DispatchQueue(label: "dubbing.work", qos: .userInitiated)

	private let lock = NSLock()
	private var mirrorEnabled = false
	private var mirrorRegion = SubtitleRegion()
	private var busy = false
	private var lastTick: CFTimeInterval = 0
	private let interval: CFTimeInterval = 0.5

	// Лише в черзі work
	private var pendingNorm = ""
	private var lastSpokenNorm = ""
	private var cache: [String: String] = [:]
	private var appleBox: Any?

	private init() {
		let d = UserDefaults.standard
		isEnabled = d.bool(forKey: "Dub.enabled")
		showRegion = d.bool(forKey: "Dub.showRegion")
		if let data = d.data(forKey: "Dub.region"),
		   let saved = try? JSONDecoder().decode(SubtitleRegion.self, from: data) {
			region = saved.clamped()
		} else {
			region = SubtitleRegion()
		}
		apiKey = d.string(forKey: "UserGeminiAPIKey") ?? ""
		mode = TranslationMode(rawValue: d.string(forKey: "Dub.mode") ?? "") ?? .device
		sourceLanguage = d.string(forKey: "Dub.source") ?? "en"
		mirrorEnabled = isEnabled
		mirrorRegion = region
		pipelineStatus = isEnabled ? "Очікую субтитри..." : "Вимкнено"
		voiceInfo = speech.voiceDescription
	}

	// MARK: Керування з інтерфейсу

	func validateKey(done: @escaping () -> Void) {
		keyStatus = "Перевірка..."
		translator.validateKey { [weak self] ok, message in
			DispatchQueue.main.async {
				self?.keyOK = ok
				self?.keyStatus = message
				done()
			}
		}
	}

	func testVoice() {
		speech.speak("Привіт! Це перевірка української озвучки.")
		voiceInfo = speech.voiceDescription
	}

	func resetCounters() {
		framesChecked = 0
		textsFound = 0
		translated = 0
		failures = 0
	}

	private func setStatus(_ text: String) {
		DispatchQueue.main.async { self.pipelineStatus = text }
	}

	private func onMain(_ block: @escaping () -> Void) {
		DispatchQueue.main.async(execute: block)
	}

	// MARK: Обробка кадрів

	/// Викликається декодером для кожного кадру. Швидко повертається, якщо озвучка вимкнена або ще не час.
	public func processFrame(_ pixelBuffer: CVPixelBuffer) {
		lock.lock()
		let now = CACurrentMediaTime()
		let due = mirrorEnabled && !busy && (now - lastTick) >= interval
		let rect = mirrorRegion
		if due {
			lastTick = now
			busy = true
		}
		lock.unlock()
		guard due else { return }

		guard let cropped = crop(pixelBuffer, region: rect) else {
			setStatus("Не вдалося вирізати рамку з кадру")
			finishCycle(after: 1.0)
			return
		}
		onMain { self.framesChecked += 1 }
		recognize(cropped)
	}

	private func crop(_ buffer: CVPixelBuffer, region r: SubtitleRegion) -> CGImage? {
		let w = CGFloat(CVPixelBufferGetWidth(buffer))
		let h = CGFloat(CVPixelBufferGetHeight(buffer))
		// CIImage має початок координат унизу, тому y перевертаємо
		let rect = CGRect(x: CGFloat(r.x) * w,
		                  y: h - CGFloat(r.y + r.height) * h,
		                  width: CGFloat(r.width) * w,
		                  height: CGFloat(r.height) * h).integral
		let image = CIImage(cvPixelBuffer: buffer).cropped(to: rect)
		return ciContext.createCGImage(image, from: image.extent)
	}

	private func finishCycle(after delay: Double) {
		work.asyncAfter(deadline: .now() + delay) { [weak self] in
			guard let self = self else { return }
			self.lock.lock()
			self.busy = false
			self.lock.unlock()
		}
	}

	private func recognize(_ image: CGImage) {
		work.async { [weak self] in
			guard let self = self else { return }
			let request = VNRecognizeTextRequest()
			request.recognitionLevel = .accurate
			request.usesLanguageCorrection = true
			request.automaticallyDetectsLanguage = true
			let handler = VNImageRequestHandler(cgImage: image, options: [:])
			do {
				try handler.perform([request])
			} catch {
				self.setStatus("Помилка розпізнавання: \(error.localizedDescription)")
				self.finishCycle(after: 1.0)
				return
			}
			let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
			let text = lines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
			self.handle(text)
		}
	}

	private static func normalize(_ s: String) -> String {
		var out = ""
		for scalar in s.lowercased().unicodeScalars {
			if CharacterSet.alphanumerics.contains(scalar) || scalar == " " {
				out.unicodeScalars.append(scalar)
			}
		}
		return out.split(separator: " ").joined(separator: " ")
	}

	/// Працює в черзі work.
	private func handle(_ text: String) {
		let norm = Self.normalize(text)
		if norm.isEmpty {
			pendingNorm = ""
			setStatus("Субтитрів у рамці не видно")
			finishCycle(after: 0)
			return
		}
		onMain { self.lastRecognized = text }
		if norm == lastSpokenNorm {
			finishCycle(after: 0)
			return
		}
		// Рядок має бути однаковим у двох перевірках підряд, щоб не перекладати напівпрописаний текст
		if norm != pendingNorm {
			pendingNorm = norm
			setStatus("Розпізнано, чекаю стабільний текст...")
			finishCycle(after: 0)
			return
		}
		pendingNorm = ""
		lastSpokenNorm = norm
		onMain { self.textsFound += 1 }

		if let hit = cache[norm] {
			setStatus("Озвучую (з пам'яті)")
			deliver(hit)
			return
		}

		setStatus(mode == .device ? "Переклад на пристрої..." : "Переклад (Gemini)...")
		translateWithMode(text) { [weak self] result in
			guard let self = self else { return }
			self.work.async {
				switch result {
				case .success(let outcome):
					self.cache[norm] = outcome.text
					if self.cache.count > 300 { self.cache.removeAll() }
					self.onMain { self.translated += 1 }
					self.setStatus("Озвучую (\(outcome.provider))")
					self.deliver(outcome.text)
				case .failure(let failure):
					self.onMain { self.failures += 1 }
					self.setStatus((failure.isQuota ? "Ліміт: " : "Помилка перекладу: ") + failure.message)
					self.finishCycle(after: 2.0)
				}
			}
		}
	}

	/// Переклад згідно з режимом. У режимі Gemini при будь-якій невдачі Gemini переходить на пристрій.
	private func translateWithMode(_ text: String,
	                               completion: @escaping (Result<(text: String, provider: String), TranslationFailure>) -> Void) {
		let source = sourceLanguage
		switch mode {
		case .device:
			deviceTranslate(text, source: source) { result in
				completion(result.map { (text: $0, provider: "на пристрої") })
			}
		case .geminiThenDevice:
			translator.translate(text) { [weak self] result in
				guard let self = self else { return }
				switch result {
				case .success(let ukrainian):
					completion(.success((text: ukrainian, provider: "Gemini")))
				case .failure(let geminiFailure):
					self.deviceTranslate(text, source: source) { fallback in
						switch fallback {
						case .success(let ukrainian):
							completion(.success((text: ukrainian, provider: "на пристрої, бо Gemini: \(geminiFailure.message)")))
						case .failure(let deviceFailure):
							completion(.failure(TranslationFailure(
								message: "Gemini: \(geminiFailure.message). \(deviceFailure.message)",
								isQuota: geminiFailure.isQuota)))
						}
					}
				}
			}
		}
	}

	private func deviceTranslate(_ text: String, source: String,
	                             completion: @escaping (Result<String, TranslationFailure>) -> Void) {
		guard #available(iOS 26.0, *) else {
			completion(.failure(TranslationFailure(message: "Переклад на пристрої потребує iOS 26 або новішої", isQuota: false)))
			return
		}
		let engine = appleEngine()
		Task {
			let result = await engine.translate(text, from: source)
			completion(result)
		}
	}

	@available(iOS 26.0, *)
	private func appleEngine() -> AppleTranslator {
		if let existing = appleBox as? AppleTranslator { return existing }
		let created = AppleTranslator()
		appleBox = created
		return created
	}

	/// Стан мовної пари на пристрої (для сторінки налаштувань).
	func refreshDeviceStatus() {
		guard #available(iOS 18.0, *) else {
			deviceStatus = "Потрібна iOS 18 або новіша"
			return
		}
		let code = sourceLanguage
		Task {
			let status = await LanguageAvailability().status(from: Locale.Language(identifier: code),
			                                                 to: Locale.Language(identifier: "uk"))
			var text: String
			switch status {
			case .installed: text = "Мовна пара встановлена: працює без інтернету"
			case .supported: text = "Підтримується, але ще не завантажена: натисніть кнопку нижче"
			case .unsupported: text = "Apple не підтримує цю пару мов"
			@unknown default: text = "Невідомий стан"
			}
			if #unavailable(iOS 26.0) { text += ". Увага: сам переклад на пристрої працює з iOS 26" }
			await MainActor.run { self.deviceStatus = text }
		}
	}

	private func deliver(_ ukrainian: String) {
		onMain { self.lastTranslation = ukrainian }
		speech.speak(ukrainian)
		finishCycle(after: 1.0)
	}
}

/// Озвучка українською. Аудіосесію НЕ чіпає: нею керує AudioOutput стріму, голос грає через неї.
final class SpeechOutput {

	private let synthesizer = AVSpeechSynthesizer()

	var voiceDescription: String {
		if let voice = AVSpeechSynthesisVoice(language: "uk-UA") {
			return "Український голос: \(voice.name)"
		}
		return "Українського голосу в iOS немає: Налаштування > Універсальний доступ > Усний вміст > Голоси"
	}

	func speak(_ text: String) {
		DispatchQueue.main.async {
			if self.synthesizer.isSpeaking { self.synthesizer.stopSpeaking(at: .immediate) }
			let utterance = AVSpeechUtterance(string: text)
			utterance.rate = min(AVSpeechUtteranceDefaultSpeechRate * 1.1, AVSpeechUtteranceMaximumSpeechRate)
			utterance.voice = AVSpeechSynthesisVoice(language: "uk-UA")
			self.synthesizer.speak(utterance)
		}
	}

	func stop() {
		DispatchQueue.main.async {
			if self.synthesizer.isSpeaking { self.synthesizer.stopSpeaking(at: .immediate) }
		}
	}
}
