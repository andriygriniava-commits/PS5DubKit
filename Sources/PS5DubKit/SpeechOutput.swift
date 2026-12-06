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

	private let synthesizer = AVSpeechSynthesizer()
	private var player: AVAudioPlayer?
	private var waiting: [Item] = []
	private var busy = false
	private var epoch = 0
	private let maxWaiting = 2
	private let basePace: Float = 0.46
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
		return tr("No voice for your language. Add one: Settings > Accessibility > Spoken Content > Voices",
		          "Для вашої мови немає голосу. Додайте: Налаштування > Універсальний доступ > Усний вміст > Голоси")
	}

	/// `pause`: a different character starts talking, so wait a moment first.
	func speak(_ text: String, pause: Bool = false) {
		DispatchQueue.main.async {
			self.waiting.append(Item(text: text, pause: pause))
			while self.waiting.count > self.maxWaiting { self.waiting.removeFirst() }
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
			return
		}
		busy = true
		let item = waiting.removeFirst()
		guard useGemini, let synthesize else {
			speakWithSystem(item)
			return
		}
		let myEpoch = epoch
		synthesize(item.text, geminiVoice) { [weak self] result in
			DispatchQueue.main.async {
				guard let self = self, self.epoch == myEpoch else { return }
				switch result {
				case .success(let wav):
					self.play(wav, item: item)
				case .failure(let failure):
					self.onNote?(tr("Gemini voice failed, using the system voice: ", "Голос Gemini недоступний, звучить системний: ") + failure.message)
					self.speakWithSystem(item)
				}
			}
		}
	}

	private func speakWithSystem(_ item: Item) {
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
			created.rate = Float(min(max(speed, 0.5), 2.0))
			created.delegate = self
			player = created
			created.prepareToPlay()
			if item.pause {
				created.play(atTime: created.deviceCurrentTime + speakerPause)
			} else {
				created.play()
			}
		} catch {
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
		DispatchQueue.main.async { self.next() }
	}
}
