import Foundation
import AVFoundation

/// Speaks translated phrases one after another. A phrase is never cut off by a newer one:
/// new phrases wait in a short queue (at most `maxWaiting`; the oldest waiting one is dropped so the voice does not fall behind the picture).
/// Voice: the system voice, or the Gemini voice (falls back to the system voice for a phrase when Gemini fails).
/// Does NOT touch the audio session: the stream's AudioOutput owns it, the voice plays through it.
/// Everything runs on the main queue.
final class SpeechOutput: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {

	private struct Item {
		let text: String
		let pause: Bool
	}

	/// 1.0 = the base pace (a little slower than the iOS default). The user changes it with a slider.
	var speed: Double = 1.0
	var useGemini = false
	var geminiVoice = "Kore"
	/// Asks Gemini for the audio of a phrase
	var synthesize: ((String, String, @escaping (Result<Data, TranslationFailure>) -> Void) -> Void)?
	/// Short messages for the status line (e.g. the Gemini voice failed)
	var onNote: ((String) -> Void)?
	/// Until when the Gemini voice is paused (quota used up); nil = available
	var blockedUntil: (() -> Date?)?
	private var limitAnnounced = false
	/// Called when a phrase starts: which voice speaks it (for the test button)
	var onVoiceUsed: ((String) -> Void)?
	/// Called when everything queued has been spoken
	var onIdle: (() -> Void)?

	private let synthesizer = AVSpeechSynthesizer()
	private var player: AVAudioPlayer?
	private var waiting: [Item] = []
	private var busy = false
	private var epoch = 0
	private let maxWaiting = 2
	/// The base pace is the iOS default (a little faster than before, by the user's request)
	private let basePace: Float = 0.50
	private let geminiBaseRate: Float = 1.08
	private let speakerPause: TimeInterval = 0.7

	override init() {
		super.init()
		synthesizer.delegate = self
	}

	private var voice: AVSpeechSynthesisVoice? {
		AVSpeechSynthesisVoice(language: TargetLanguage.voiceLocale) ?? AVSpeechSynthesisVoice(language: TargetLanguage.code)
	}

	var voiceDescription: String {
		if let voice {
			return tr("System voice: ", "Системний голос: ") + voice.name
		}
		return tr("No voice for your language. Add one: Settings > Accessibility > Read & Speak > Voices",
		          "Для вашої мови немає голосу. Додайте: Параметри → Доступність → Читання і мовлення → Голоси")
	}

	/// `pause`: a different character starts talking, so wait a moment first.
	func speak(_ raw: String, pause: Bool = false) {
		let text = speechClean(raw)
		guard !text.isEmpty else { return }
		DispatchQueue.main.async {
			self.waiting.append(Item(text: text, pause: pause))
			while self.waiting.count > self.maxWaiting {
				let dropped = self.waiting.removeFirst()
				DubLog.add("Voice: dropped the oldest waiting phrase (queue full): \(DubLog.short(dropped.text, 50))")
			}
			if !self.busy { self.next() }
		}
	}

	func stop() {
		DispatchQueue.main.async {
			self.epoch += 1
			self.waiting.removeAll()
			self.busy = false
			self.player?.stop()
			self.player = nil
			if self.synthesizer.isSpeaking { self.synthesizer.stopSpeaking(at: .immediate) }
		}
	}

	// MARK: Playing

	private func next() {
		guard !waiting.isEmpty else {
			busy = false
			onIdle?()
			return
		}
		busy = true
		ensurePlaybackSession()
		let item = waiting.removeFirst()
		guard useGemini, let synthesize else {
			speakWithSystem(item)
			return
		}
		// Quota used up: no requests until Google allows again, the system voice speaks meanwhile
		if let until = blockedUntil?(), until > Date() {
			if !limitAnnounced {
				limitAnnounced = true
				let note = limitText(until)
				DubLog.add("Voice: " + note + ". The system voice speaks, no requests are sent")
				onNote?(note)
			}
			speakWithSystem(item)
			return
		}
		limitAnnounced = false
		let myEpoch = epoch
		let asked = CFAbsoluteTimeGetCurrent()
		DubLog.add("Voice: asking Gemini for \(DubLog.short(item.text, 50)) (waiting: \(waiting.count))")
		synthesize(item.text, geminiVoice) { [weak self] result in
			DispatchQueue.main.async {
				guard let self = self, self.epoch == myEpoch else { return }
				switch result {
				case .success(let wav):
					DubLog.add("Voice: Gemini audio ready after \(DubLog.ms(since: asked)) ms")
					self.play(wav, item: item)
				case .failure(let failure):
					DubLog.add("Voice: Gemini FAILED after \(DubLog.ms(since: asked)) ms: \(failure.message). Using the system voice")
					self.onNote?(tr("Gemini voice failed, using the system voice: ", "Голос Gemini недоступний, звучить системний: ") + failure.message)
					self.speakWithSystem(item)
				}
			}
		}
	}

	/// Outside a stream the app's audio session is the default one, which obeys the silent switch and can play quietly.
	/// Playback category: sound does not depend on the silent switch. The stream sets the same category itself, so nothing conflicts.
	private func ensurePlaybackSession() {
		let session = AVAudioSession.sharedInstance()
		if session.category == .playback || session.category == .playAndRecord { return }
		do {
			try session.setCategory(.playback, mode: .default, options: [])
			try session.setActive(true)
			DubLog.add("Voice: audio session set to playback")
		} catch {
			DubLog.add("Voice: could not set the audio session: \(error.localizedDescription)")
		}
	}

	private func speakWithSystem(_ item: Item) {
		DubLog.add("Voice: system voice speaks \(DubLog.short(item.text, 50))")
		onVoiceUsed?(tr("system voice", "системний голос") + (voice.map { " (\($0.name))" } ?? ""))
		let utterance = AVSpeechUtterance(string: item.text)
		let wanted = basePace * Float(speed)
		utterance.rate = min(max(wanted, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
		utterance.voice = voice
		utterance.preUtteranceDelay = item.pause ? speakerPause : 0
		synthesizer.speak(utterance)
	}

	private func play(_ wav: Data, item: Item) {
		do {
			let created = try AVAudioPlayer(data: wav)
			created.enableRate = true
			created.rate = min(max(Float(speed) * geminiBaseRate, 0.5), 2.0)
			created.delegate = self
			player = created
			created.prepareToPlay()
			let started: Bool
			if item.pause {
				started = created.play(atTime: created.deviceCurrentTime + speakerPause)
			} else {
				started = created.play()
			}
			DubLog.add("Voice: play() returned \(started), Gemini audio \(String(format: "%.1f", created.duration)) s, volume \(created.volume), output: \(AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portName }.joined(separator: ","))")
			onVoiceUsed?("Gemini (\(geminiVoice))")
			if !started {
				DubLog.add("Voice: Gemini audio did not start, using the system voice")
				speakWithSystem(item)
			}
		} catch {
			DubLog.add("Voice: could not play the Gemini audio: \(error.localizedDescription)")
			onNote?(tr("Could not play the Gemini voice, using the system voice", "Не вдалося відтворити голос Gemini, звучить системний"))
			speakWithSystem(item)
		}
	}

	// MARK: Delegates

	func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
		DispatchQueue.main.async { self.next() }
	}

	func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
		// stop() already cleared the queue; nothing more to do
	}

	func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
		DubLog.add("Voice: Gemini audio finished (success=\(flag))")
		DispatchQueue.main.async { self.next() }
	}

	func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
		DubLog.add("Voice: Gemini audio decode error: \(error?.localizedDescription ?? "?")")
		DispatchQueue.main.async { self.next() }
	}
}
