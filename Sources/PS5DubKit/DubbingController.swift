import Foundation
import Combine
import CoreImage
import CoreVideo
import QuartzCore
import Vision
import AVFoundation
import NaturalLanguage
import Translation

/// Subtitle area in fractions of the video frame (origin = top-left corner).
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

/// A language pack the user still has to download (Apple asks for confirmation on screen).
struct LanguagePackRequest: Equatable {
	let source: String
}

/// Pipeline: video frame -> crop to the area -> OCR (Apple Vision) -> detect language ->
/// translate into the phone's language (on the device first, Gemini optionally) -> speak.
/// processFrame is called from the decoder thread: it only does a cheap time check, the heavy work runs on a queue.
public final class DubbingController: ObservableObject {

	public static let shared = DubbingController()

	// MARK: UI state

	/// Dubbing on/off (started by the user on the dubbing screen)
	@Published public var isEnabled: Bool = false {
		didSet {
			lock.lock(); mirrorEnabled = isEnabled; lock.unlock()
			work.async { self.pendingNorm = ""; self.lastSpokenNorm = "" }
			if isEnabled {
				setStatus(tr("Waiting for subtitles...", "Очікую субтитри..."))
			} else {
				speech.stop()
				setStatus(tr("Stopped", "Зупинено"))
			}
		}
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
	@Published var keyStatus: String = tr("Key not checked", "Ключ не перевірено")
	@Published var keyOK: Bool = false
	@Published var pipelineStatus: String = tr("Stopped", "Зупинено")
	@Published var lastRecognized: String = "-"
	@Published var lastTranslation: String = "-"
	@Published var voiceInfo: String = ""
	/// Set when a language pack must be downloaded: the screen shows Apple's download dialog
	@Published var languagePackRequest: LanguagePackRequest?

	var hasGeminiKey: Bool { !apiKey.trimmingCharacters(in: .whitespaces).isEmpty }

	// MARK: Internals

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

	// Work queue only
	private var pendingNorm = ""
	private var lastSpokenNorm = ""
	private var cache: [String: String] = [:]
	private var appleBox: Any?

	private init() {
		let d = UserDefaults.standard
		if let data = d.data(forKey: "Dub.region"),
		   let saved = try? JSONDecoder().decode(SubtitleRegion.self, from: data) {
			region = saved.clamped()
		} else {
			region = SubtitleRegion()
		}
		apiKey = d.string(forKey: "UserGeminiAPIKey") ?? ""
		mirrorRegion = region
		voiceInfo = speech.voiceDescription
	}

	// MARK: Controls from the UI

	func validateKey(done: @escaping () -> Void) {
		keyStatus = tr("Checking...", "Перевірка...")
		translator.validateKey { [weak self] ok, message in
			DispatchQueue.main.async {
				self?.keyOK = ok
				self?.keyStatus = message
				done()
			}
		}
	}

	func testVoice() {
		speech.speak(tr("Hello! This is a voice test.", "Привіт! Це перевірка озвучки."))
		voiceInfo = speech.voiceDescription
	}

	func languagePackFinished() {
		languagePackRequest = nil
		work.async { self.pendingNorm = ""; self.lastSpokenNorm = "" }
	}

	private func setStatus(_ text: String) {
		DispatchQueue.main.async { self.pipelineStatus = text }
	}

	private func onMain(_ block: @escaping () -> Void) {
		DispatchQueue.main.async(execute: block)
	}

	// MARK: Frames

	/// Called by the decoder for every frame. Returns quickly if dubbing is off or it is not time yet.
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
			setStatus(tr("Could not crop the area from the frame", "Не вдалося вирізати зону з кадру"))
			finishCycle(after: 1.0)
			return
		}
		recognize(cropped)
	}

	private func crop(_ buffer: CVPixelBuffer, region r: SubtitleRegion) -> CGImage? {
		let w = CGFloat(CVPixelBufferGetWidth(buffer))
		let h = CGFloat(CVPixelBufferGetHeight(buffer))
		// CIImage has its origin at the bottom, so flip y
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
				self.setStatus(tr("Recognition error: ", "Помилка розпізнавання: ") + error.localizedDescription)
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

	/// Language code of the recognised text (e.g. "en"), nil if it cannot be determined
	private static func detectLanguage(_ text: String) -> String? {
		let recognizer = NLLanguageRecognizer()
		recognizer.processString(text)
		guard let dominant = recognizer.dominantLanguage, dominant != .undetermined else { return nil }
		return dominant.rawValue
	}

	/// Runs on the work queue.
	private func handle(_ text: String) {
		let norm = Self.normalize(text)
		if norm.isEmpty {
			pendingNorm = ""
			setStatus(tr("No subtitles in the area", "Субтитрів у зоні не видно"))
			finishCycle(after: 0)
			return
		}
		onMain { self.lastRecognized = text }
		if norm == lastSpokenNorm {
			finishCycle(after: 0)
			return
		}
		// The same line twice in a row, so half-typed text is not translated
		if norm != pendingNorm {
			pendingNorm = norm
			setStatus(tr("Text found, waiting for it to settle...", "Текст знайдено, чекаю стабільності..."))
			finishCycle(after: 0)
			return
		}
		pendingNorm = ""
		lastSpokenNorm = norm

		let sourceCode = Self.detectLanguage(text)
		if let sourceCode, sourceCode == TargetLanguage.code {
			setStatus(tr("Subtitles are already in your language", "Субтитри вже вашою мовою"))
			finishCycle(after: 0)
			return
		}

		if let hit = cache[norm] {
			setStatus(tr("Speaking (from memory)", "Озвучую (з пам'яті)"))
			deliver(hit)
			return
		}

		setStatus(hasGeminiKey ? tr("Translating (Gemini)...", "Переклад (Gemini)...")
		                       : tr("Translating on the device...", "Переклад на пристрої..."))
		translate(text, sourceCode: sourceCode) { [weak self] result in
			guard let self = self else { return }
			self.work.async {
				switch result {
				case .success(let outcome):
					self.cache[norm] = outcome.text
					if self.cache.count > 300 { self.cache.removeAll() }
					self.setStatus(tr("Speaking (", "Озвучую (") + outcome.provider + ")")
					self.deliver(outcome.text)
				case .failure(let failure):
					self.lastSpokenNorm = ""   // let the same line be tried again
					self.setStatus((failure.isQuota ? tr("Limit: ", "Ліміт: ") : tr("Translation error: ", "Помилка перекладу: ")) + failure.message)
					self.finishCycle(after: 2.0)
				}
			}
		}
	}

	/// With a Gemini key: Gemini first, and on any failure the device. Without a key: the device only.
	private func translate(_ text: String, sourceCode: String?,
	                       completion: @escaping (Result<(text: String, provider: String), TranslationFailure>) -> Void) {
		guard hasGeminiKey else {
			deviceTranslate(text, sourceCode: sourceCode) { result in
				completion(result.map { (text: $0, provider: tr("on the device", "на пристрої")) })
			}
			return
		}
		translator.translate(text) { [weak self] result in
			guard let self = self else { return }
			switch result {
			case .success(let translated):
				completion(.success((text: translated, provider: "Gemini")))
			case .failure(let geminiFailure):
				self.deviceTranslate(text, sourceCode: sourceCode) { fallback in
					switch fallback {
					case .success(let translated):
						completion(.success((text: translated, provider: tr("on the device, Gemini: ", "на пристрої, Gemini: ") + geminiFailure.message)))
					case .failure(let deviceFailure):
						completion(.failure(TranslationFailure(
							message: "Gemini: \(geminiFailure.message). \(deviceFailure.message)",
							isQuota: geminiFailure.isQuota)))
					}
				}
			}
		}
	}

	private func deviceTranslate(_ text: String, sourceCode: String?,
	                             completion: @escaping (Result<String, TranslationFailure>) -> Void) {
		guard #available(iOS 26.0, *) else {
			completion(.failure(TranslationFailure(message: tr("On-device translation needs iOS 26 or newer", "Переклад на пристрої потребує iOS 26 або новішої"), isQuota: false)))
			return
		}
		guard let sourceCode else {
			completion(.failure(TranslationFailure(message: tr("Could not tell the subtitle language", "Не вдалося визначити мову субтитрів"), isQuota: false)))
			return
		}
		let engine = appleEngine()
		Task {
			let status = await LanguageAvailability().status(from: Locale.Language(identifier: sourceCode), to: TargetLanguage.language)
			switch status {
			case .installed:
				completion(await engine.translate(text, fromCode: sourceCode))
			case .supported:
				await MainActor.run { self.languagePackRequest = LanguagePackRequest(source: sourceCode) }
				completion(.failure(TranslationFailure(message: tr("Download the language pack in the dialog", "Завантажте мовний пакет у вікні, що з'явилось"), isQuota: false)))
			case .unsupported:
				completion(.failure(TranslationFailure(message: tr("This language pair is not supported by Apple: ", "Apple не підтримує цю пару мов: ") + sourceCode, isQuota: false)))
			@unknown default:
				completion(.failure(TranslationFailure(message: tr("Unknown language status", "Невідомий стан мови"), isQuota: false)))
			}
		}
	}

	@available(iOS 26.0, *)
	private func appleEngine() -> AppleTranslator {
		if let existing = appleBox as? AppleTranslator { return existing }
		let created = AppleTranslator()
		appleBox = created
		return created
	}

	private func deliver(_ translated: String) {
		onMain { self.lastTranslation = translated }
		speech.speak(translated)
		finishCycle(after: 1.0)
	}
}

/// Speech in the phone's language. Does NOT touch the audio session: the stream's AudioOutput owns it, the voice plays through it.
final class SpeechOutput {

	private let synthesizer = AVSpeechSynthesizer()

	private var voice: AVSpeechSynthesisVoice? {
		AVSpeechSynthesisVoice(language: TargetLanguage.voiceLocale) ?? AVSpeechSynthesisVoice(language: TargetLanguage.code)
	}

	var voiceDescription: String {
		if let voice {
			return tr("Voice: ", "Голос: ") + voice.name
		}
		return tr("No voice for your language. Add one: Settings > Accessibility > Spoken Content > Voices",
		          "Для вашої мови немає голосу. Додайте: Налаштування > Універсальний доступ > Усний вміст > Голоси")
	}

	func speak(_ text: String) {
		DispatchQueue.main.async {
			if self.synthesizer.isSpeaking { self.synthesizer.stopSpeaking(at: .immediate) }
			let utterance = AVSpeechUtterance(string: text)
			utterance.rate = min(AVSpeechUtteranceDefaultSpeechRate * 1.1, AVSpeechUtteranceMaximumSpeechRate)
			utterance.voice = self.voice
			self.synthesizer.speak(utterance)
		}
	}

	func stop() {
		DispatchQueue.main.async {
			if self.synthesizer.isSpeaking { self.synthesizer.stopSpeaking(at: .immediate) }
		}
	}
}
