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
			work.async {
				self.pendingNorm = ""; self.lastSpokenNorm = ""; self.lastSpeaker = nil
				self.lastLanguage = nil; self.recentSpoken.removeAll(); self.knownSpeakers.removeAll()
			}
			DubLog.add(isEnabled
				? "=== Dubbing ON: translation=\(translatesWithGemini ? "Gemini" : "device"), voice=\(useGeminiVoice && hasGeminiKey ? "Gemini" : "system"), speed=\(Int(speed * 100))%"
				: "=== Dubbing OFF")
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
		didSet {
			translator.setApiKey(apiKey)
			applyVoiceChoice()
		}
	}
	/// "system" (the phone's language) or a language code: translation and voice go into this language
	@Published var targetLanguage: String {
		didSet {
			UserDefaults.standard.set(targetLanguage, forKey: TargetLanguage.storageKey)
			work.async { self.cache.removeAll(); self.recentSpoken.removeAll() }
			voiceInfo = speech.voiceDescription
			DubLog.add("Target language: " + (TargetLanguage.isSystem ? "system (\(TargetLanguage.code))" : TargetLanguage.code))
		}
	}
	/// The voice test is running / which voice spoke
	@Published var isTesting = false
	@Published var testResult = ""
	/// Until when the Gemini voice is paused because its quota is used up
	@Published var voiceBlockedUntil: Date?
	/// Voice pace multiplier, 1.0 = base pace
	@Published var speed: Double {
		didSet {
			UserDefaults.standard.set(speed, forKey: "Dub.speed")
			speech.speed = speed
		}
	}
	/// Translate with Gemini (needs the key); otherwise on the device
	@Published var useGeminiTranslation: Bool {
		didSet { UserDefaults.standard.set(useGeminiTranslation, forKey: "Dub.geminiTranslation") }
	}
	/// Use the Gemini voice (needs the key); otherwise the system voice
	@Published var useGeminiVoice: Bool {
		didSet {
			UserDefaults.standard.set(useGeminiVoice, forKey: "Dub.geminiVoice")
			applyVoiceChoice()
		}
	}
	@Published var geminiVoice: String {
		didSet {
			UserDefaults.standard.set(geminiVoice, forKey: "Dub.geminiVoiceName")
			speech.geminiVoice = geminiVoice
		}
	}
	@Published var keyStatus: String = tr("Key not checked", "Ключ не перевірено")
	@Published var keyOK: Bool = false
	@Published var pipelineStatus: String = tr("Stopped", "Зупинено")
	@Published var lastRecognized: String = "-"
	@Published var lastTranslation: String = "-"
	@Published var voiceInfo: String = ""
	/// Set when a language pack must be downloaded: the screen shows Apple's download dialog
	@Published var languagePackRequest: LanguagePackRequest?

	/// Gemini voices offered to the user (names are Google's own)
	static let geminiVoices: [(id: String, label: String)] = [
		("Kore", tr("Kore (female)", "Kore (жіночий)")),
		("Leda", tr("Leda (female)", "Leda (жіночий)")),
		("Puck", tr("Puck (male)", "Puck (чоловічий)")),
		("Charon", tr("Charon (male)", "Charon (чоловічий)"))
	]

	var hasGeminiKey: Bool { !apiKey.trimmingCharacters(in: .whitespaces).isEmpty }

	/// Gemini translates only when it is switched on AND a key is set
	private var translatesWithGemini: Bool { useGeminiTranslation && hasGeminiKey }

	// MARK: Internals

	private let translator = GeminiTranslator()
	private let liveVoice = LiveVoice()
	private let speech = SpeechOutput()
	private let ciContext = CIContext()
	private let work = DispatchQueue(label: "dubbing.work", qos: .userInitiated)

	private let lock = NSLock()
	private var mirrorEnabled = false
	private var mirrorRegion = SubtitleRegion()
	private var busy = false
	private var busySince: CFTimeInterval = 0
	private var lastTick: CFTimeInterval = 0
	private let interval: CFTimeInterval = 0.5

	// Work queue only
	private var pendingNorm = ""
	private var lastSpokenNorm = ""
	private var cache: [String: String] = [:]
	private var lastSpeaker: String?
	private var lastLoggedOCR = ""
	private var lastLanguage: String?
	private var knownSpeakers: [String] = []
	private var recentSpoken: [(norm: String, time: CFTimeInterval)] = []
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
		let savedSpeed = d.double(forKey: "Dub.speed")
		speed = savedSpeed > 0 ? min(max(savedSpeed, 0.6), 1.4) : 1.0
		targetLanguage = d.string(forKey: TargetLanguage.storageKey) ?? TargetLanguage.systemChoice
		useGeminiTranslation = d.bool(forKey: "Dub.geminiTranslation")
		useGeminiVoice = d.bool(forKey: "Dub.geminiVoice")
		geminiVoice = d.string(forKey: "Dub.geminiVoiceName") ?? "Kore"
		mirrorRegion = region
		speech.speed = speed
		speech.geminiVoice = geminiVoice
		let live = liveVoice
		speech.synthesize = { text, voice, done in live.synthesize(text, voice: voice, completion: done) }
		speech.onNote = { [weak self] note in self?.setStatus(note) }
		speech.blockedUntil = { live.blockedUntil }
		speech.onVoiceUsed = { [weak self] name in
			guard let self = self, self.isTesting else { return }
			self.testResult = tr("Spoken by: ", "Говорить: ") + name
		}
		speech.onIdle = { [weak self] in
			guard let self = self, self.isTesting else { return }
			self.isTesting = false
		}
		voiceBlockedUntil = live.blockedUntil
		live.onBlockChanged = { [weak self] until in self?.voiceBlockedUntil = until }
		applyVoiceChoice()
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

	/// The test button: lifts the Gemini pause, speaks a short phrase and tells which voice spoke it
	func testVoice() {
		guard !isTesting else { return }
		isTesting = true
		testResult = tr("Speaking...", "Говорю...")
		liveVoice.clearBlock()
		DubLog.add("Voice: test requested by the user")
		voiceInfo = speech.voiceDescription
		speech.speak(tr("Hello! This is a voice test.", "Привіт! Це перевірка озвучки."))
		// Safety: the button must never stay blocked
		DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
			if self?.isTesting == true { self?.isTesting = false }
		}
	}

	/// The Gemini voice is used only when it is switched on AND a key is set
	private func applyVoiceChoice() {
		speech.useGemini = useGeminiVoice && hasGeminiKey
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
		// Watchdog: a cycle that never finished must not freeze the recognition for good
		if busy && now - busySince > 25 {
			busy = false
			DubLog.add("WATCHDOG: the cycle was stuck for \(Int(now - busySince)) s, reset")
		}
		let due = mirrorEnabled && !busy && (now - lastTick) >= interval
		let rect = mirrorRegion
		if due {
			lastTick = now
			busySince = now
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

	/// Language of the recognised text and how sure the system is (0...1)
	private static func detectLanguage(_ text: String) -> (code: String?, confidence: Double) {
		let recognizer = NLLanguageRecognizer()
		recognizer.processString(text)
		guard let dominant = recognizer.dominantLanguage, dominant != .undetermined else { return (nil, 0) }
		let confidence = recognizer.languageHypotheses(withMaximum: 1)[dominant] ?? 0
		return (dominant.rawValue, confidence)
	}

	/// Drops stray one-character tokens that come from button icons or recognition noise
	/// (a capital G or C instead of a button, arrows, bullets). Real one-letter words stay.
	private static func cleanBody(_ s: String) -> String {
		let keepPunctuation = CharacterSet(charactersIn: ".,!?:;-–—'\"…&")
		var out: [Substring] = []
		for token in s.split(whereSeparator: { $0.isWhitespace }) {
			if token.count == 1, let ch = token.first {
				if ch.isLetter {
					if ch.isASCII && ch.isUppercase && !"AIOYWZE".contains(ch) { continue }
				} else if !ch.isNumber {
					if !ch.unicodeScalars.allSatisfy({ keepPunctuation.contains($0) }) { continue }
				}
			}
			out.append(token)
		}
		return out.joined(separator: " ")
	}

	private static func distance(_ a: String, _ b: String) -> Int {
		let x = Array(a), y = Array(b)
		if x.isEmpty { return y.count }
		if y.isEmpty { return x.count }
		var previous = Array(0...y.count)
		var current = [Int](repeating: 0, count: y.count + 1)
		for i in 1...x.count {
			current[0] = i
			for j in 1...y.count {
				current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
			}
			swap(&previous, &current)
		}
		return previous[y.count]
	}

	/// The same phrase, or one that differs by a recognition slip or a few missing letters at the end
	private static func nearlySame(_ a: String, _ b: String) -> Bool {
		if a == b { return true }
		let maxLength = max(a.count, b.count)
		guard maxLength >= 8, maxLength <= 200 else { return false }
		let (short, long) = a.count <= b.count ? (a, b) : (b, a)
		if long.count - short.count <= 6, long.hasPrefix(short) { return true }
		return distance(a, b) <= max(2, maxLength / 12)
	}

	private func isRecentDuplicate(_ norm: String, now: CFTimeInterval) -> Bool {
		recentSpoken.removeAll { now - $0.time > 25 }
		return recentSpoken.contains { Self.nearlySame($0.norm, norm) }
	}

	// MARK: Speaker names

	private struct Segment {
		let speaker: String?
		let body: String
	}

	/// "Name: " at the start of the text, or after the end of a sentence
	private static let labelRegex = try! NSRegularExpression(
		pattern: #"(?:^|(?<=[.!?…"”’')\]]\s))(\p{L}[\p{L}'’.\-]*(?:\s\p{L}[\p{L}'’.\-]*){0,2}):\s*"#)

	/// A short label that looks like a name: 2...24 letters, up to 3 words, starts with a capital letter
	private static func isSpeakerLabel(_ s: String) -> Bool {
		guard s.count >= 2, s.count <= 24, s.split(separator: " ").count <= 3 else { return false }
		guard let first = s.first, first.isLetter, !first.isLowercase else { return false }
		return s.allSatisfy { $0.isLetter || $0.isNumber || " .'-\u{2019}".contains($0) }
	}

	/// The name for a label, or nil if the label is not a name. A name seen before is recognised
	/// even when the recognition lost or misread its first letter (loy -> Aloy, lavan -> Ravan).
	private func acceptSpeaker(_ label: String, atStart: Bool) -> String? {
		let l = label.lowercased()
		for name in knownSpeakers {
			let n = name.lowercased()
			if n == l { return name }
			if l.count >= 4, Self.distance(l, n) <= 1 { return name }
			if atStart, l.count >= 2, n.hasSuffix(l), n.count - l.count <= 2 { return name }
		}
		if Self.isSpeakerLabel(label) {
			knownSpeakers.append(label)
			if knownSpeakers.count > 40 { knownSpeakers.removeFirst() }
			return label
		}
		// One or two letters before the colon: a name whose beginning was lost; the speaker did not change
		if atStart, label.count <= 2, label.allSatisfy({ $0.isLetter }) { return lastSpeaker ?? "?" }
		return nil
	}

	private static func splitBracketSpeaker(_ t: String) -> (speaker: String?, body: String) {
		for (open, close) in [("(", ")"), ("[", "]")] {
			if t.hasPrefix(open), let end = t.firstIndex(of: Character(close)) {
				let label = String(t[t.index(after: t.startIndex)..<end]).trimmingCharacters(in: .whitespaces)
				let body = String(t[t.index(after: end)...]).trimmingCharacters(in: .whitespacesAndNewlines)
				if isSpeakerLabel(label), !body.isEmpty { return (label, body) }
			}
		}
		return (nil, t)
	}

	/// Splits a line into parts by speaker: "Aloy: Hi. Ravan: Hello." gives two parts
	private func splitSegments(_ text: String) -> [Segment] {
		let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
		let ns = t as NSString
		var cuts: [(speaker: String, range: NSRange)] = []
		for m in Self.labelRegex.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
			let label = ns.substring(with: m.range(at: 1))
			if let speaker = acceptSpeaker(label, atStart: m.range.location == 0) {
				cuts.append((speaker, m.range))
			}
		}
		if cuts.isEmpty {
			let (speaker, body) = Self.splitBracketSpeaker(t)
			if let speaker { return [Segment(speaker: acceptSpeaker(speaker, atStart: true) ?? speaker, body: body)] }
			return [Segment(speaker: nil, body: t)]
		}
		var result: [Segment] = []
		if cuts[0].range.location > 0 {
			let lead = ns.substring(to: cuts[0].range.location).trimmingCharacters(in: .whitespacesAndNewlines)
			if !lead.isEmpty { result.append(Segment(speaker: nil, body: lead)) }
		}
		for (index, cut) in cuts.enumerated() {
			let start = cut.range.location + cut.range.length
			let end = index + 1 < cuts.count ? cuts[index + 1].range.location : ns.length
			let body = ns.substring(with: NSRange(location: start, length: max(0, end - start)))
				.trimmingCharacters(in: .whitespacesAndNewlines)
			if !body.isEmpty { result.append(Segment(speaker: cut.speaker, body: body)) }
		}
		return result.isEmpty ? [Segment(speaker: nil, body: t)] : result
	}

	// MARK: Text -> translation -> voice

	/// Runs on the work queue.
	private func handle(_ raw: String) {
		let text = Self.cleanBody(raw)
		let norm = Self.normalize(text)
		if norm.isEmpty {
			pendingNorm = ""
			lastSpokenNorm = ""   // the subtitle is gone, the same line may be spoken again later
			setStatus(tr("No subtitles in the area", "Субтитрів у зоні не видно"))
			finishCycle(after: 0)
			return
		}
		onMain { self.lastRecognized = text }
		if raw != lastLoggedOCR {
			lastLoggedOCR = raw
			DubLog.add("OCR: \(DubLog.short(raw))")
		}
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

		let parts = splitSegments(text)
		processParts(parts, index: 0)
	}

	private func processParts(_ parts: [Segment], index: Int) {
		guard index < parts.count else {
			finishCycle(after: 1.0)
			return
		}
		process(parts[index]) { [weak self] in
			self?.processParts(parts, index: index + 1)
		}
	}

	/// One part (one speaker). `done` is called on the work queue when the part is finished.
	private func process(_ part: Segment, done: @escaping () -> Void) {
		let body = part.body
		let bodyNorm = Self.normalize(body)
		if bodyNorm.isEmpty {
			done()
			return
		}
		let changedSpeaker = part.speaker != nil && part.speaker != "?" && part.speaker != lastSpeaker
		if let speaker = part.speaker, speaker != "?" { lastSpeaker = speaker }

		if isRecentDuplicate(bodyNorm, now: CACurrentMediaTime()) {
			DubLog.add("Skipped: nearly the same as a phrase spoken a moment ago: \(DubLog.short(body, 60))")
			done()
			return
		}

		// Language of the subtitles: short or unclear text takes the language of the previous lines
		let detected = Self.detectLanguage(body)
		let words = body.split(separator: " ").count
		var sourceCode = detected.code
		if detected.code != nil, detected.confidence >= 0.7, words >= 3 {
			lastLanguage = detected.code
		} else if let last = lastLanguage {
			if sourceCode != last { DubLog.add("Language unclear (\(sourceCode ?? "?"), \(Int(detected.confidence * 100))%), assuming \(last)") }
			sourceCode = last
		}
		DubLog.add("Text: \(DubLog.short(body)) | language=\(sourceCode ?? "?")\(part.speaker.map { " | speaker=\($0)\(changedSpeaker ? " (new, pause)" : "")" } ?? "")")

		// Subtitles already in the target language: speak them as they are (if the user wants), no translation
		if let sourceCode, TargetLanguage.base(of: sourceCode) == TargetLanguage.baseCode {
			DubLog.add("Subtitles are already in the target language: speaking without translation")
			setStatus(tr("Speaking (no translation needed)", "Озвучую (переклад не потрібен)"))
			deliver(body, pause: changedSpeaker, norm: bodyNorm, done: done)
			return
		}

		if let hit = cache[bodyNorm] {
			setStatus(tr("Speaking (from memory)", "Озвучую (з пам'яті)"))
			deliver(hit, pause: changedSpeaker, norm: bodyNorm, done: done)
			return
		}

		setStatus(translatesWithGemini ? tr("Translating (Gemini)...", "Переклад (Gemini)...")
		                               : tr("Translating on the device...", "Переклад на пристрої..."))
		let translateStarted = CFAbsoluteTimeGetCurrent()
		translate(body, sourceCode: sourceCode) { [weak self] result in
			guard let self = self else { return }
			self.work.async {
				switch result {
				case .success(let outcome):
					DubLog.add("Translation OK via \(outcome.provider) in \(DubLog.ms(since: translateStarted)) ms: \(DubLog.short(outcome.text))")
					self.cache[bodyNorm] = outcome.text
					if self.cache.count > 300 { self.cache.removeAll() }
					self.setStatus(tr("Speaking (", "Озвучую (") + outcome.provider + ")")
					self.deliver(outcome.text, pause: changedSpeaker, norm: bodyNorm, done: done)
				case .failure(let failure):
					DubLog.add("Translation FAILED after \(DubLog.ms(since: translateStarted)) ms: \(DubLog.short(failure.message, 200))")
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
		guard translatesWithGemini else {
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

	/// Sends the text to the voice. Work queue only.
	private func deliver(_ spoken: String, pause: Bool, norm: String, done: @escaping () -> Void) {
		recentSpoken.append((norm: norm, time: CACurrentMediaTime()))
		if recentSpoken.count > 8 { recentSpoken.removeFirst() }
		onMain { self.lastTranslation = spoken }
		speech.speak(spoken, pause: pause)
		done()
	}
}
