import Foundation

/// Gemini "live" voice: one WebSocket connection stays open and every phrase is sent as a text turn; the answer is audio.
/// The free tier has no per-day request limit for this API (only tokens per minute), unlike the ordinary TTS models.
/// Audio is raw 16-bit PCM, 24 kHz, mono.

private enum LiveError: LocalizedError {
	case timeout
	case noAudio
	case closed(String)
	case badSetup

	var errorDescription: String? {
		switch self {
		case .timeout: return tr("no answer in time", "немає відповіді вчасно")
		case .noAudio: return tr("the answer had no audio", "у відповіді немає звуку")
		case .closed(let reason): return tr("connection closed: ", "з'єднання закрито: ") + reason
		case .badSetup: return tr("the service did not accept the setup", "сервіс не прийняв налаштування")
		}
	}
}

/// The connection itself. An actor, so phrases never mix on the wire.
private actor LiveVoiceSession {

	private var socket: URLSessionWebSocketTask?
	private var signature = ""
	private var openedAt = Date.distantPast
	private var phrases = 0

	/// A fresh connection after this many phrases or this long: the session keeps all phrases as context
	/// and has its own limits, so it is cheaper to start over than to risk an error in the middle of a game.
	private let maxPhrases = 40
	private let maxAge: TimeInterval = 12 * 60

	func speak(_ text: String, voice: String, key: String) async throws -> Data {
		try await connectIfNeeded(voice: voice, key: key)
		do {
			let pcm = try await withTimeout(25) { try await self.collectTurn(text) }
			phrases += 1
			return pcm
		} catch {
			close(reason: "error")
			throw error
		}
	}

	func close(reason: String) {
		if socket != nil { DubLog.add("Live voice: connection closed (\(reason))") }
		socket?.cancel(with: .goingAway, reason: nil)
		socket = nil
		signature = ""
		phrases = 0
	}

	private func abort() {
		socket?.cancel(with: .goingAway, reason: nil)
	}

	// MARK: Connection

	private func connectIfNeeded(voice: String, key: String) async throws {
		let wanted = voice + "|" + TargetLanguage.englishName
		if let socket, socket.state == .running, signature == wanted,
		   phrases < maxPhrases, Date().timeIntervalSince(openedAt) < maxAge {
			return
		}
		close(reason: signature.isEmpty ? "new" : "refresh")

		guard let url = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=\(key)") else {
			throw LiveError.badSetup
		}
		let started = CFAbsoluteTimeGetCurrent()
		let task = URLSession.shared.webSocketTask(with: url)
		task.maximumMessageSize = 16 * 1024 * 1024
		socket = task
		task.resume()

		let setup: [String: Any] = [
			"setup": [
				"model": "models/gemini-3.8-live",
				"generationConfig": [
					"responseModalities": ["AUDIO"],
					"speechConfig": ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voice]]]
				],
				"systemInstruction": ["parts": [["text":
					"You are a text-to-speech voice. Read aloud exactly the text the user sends, in \(TargetLanguage.englishName), "
					+ "with natural pace and correct stress, and add nothing: no greetings, no comments, no extra words."]]]
			]
		]
		do {
			try await send(setup)
			_ = try await withTimeout(15) { () -> Data in
				while true {
					let data = try await self.receiveData()
					if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["setupComplete"] != nil {
						return Data()
					}
				}
			}
		} catch {
			close(reason: "setup failed")
			throw error
		}
		signature = wanted
		openedAt = Date()
		phrases = 0
		DubLog.add("Live voice: connected in \(DubLog.ms(since: started)) ms (voice \(voice))")
	}

	// MARK: One phrase

	private func collectTurn(_ text: String) async throws -> Data {
		let payload: [String: Any] = [
			"clientContent": [
				"turns": [["role": "user", "parts": [["text": text]]]],
				"turnComplete": true
			]
		]
		let started = CFAbsoluteTimeGetCurrent()
		try await send(payload)
		var pcm = Data()
		var firstAudio: Int?
		while true {
			let data = try await receiveData()
			guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
			if object["goAway"] != nil {
				DubLog.add("Live voice: the service announced it will close the connection")
				phrases = maxPhrases   // next phrase starts a new connection
			}
			guard let content = object["serverContent"] as? [String: Any] else { continue }
			if let turn = content["modelTurn"] as? [String: Any], let parts = turn["parts"] as? [[String: Any]] {
				for part in parts {
					if let inline = part["inlineData"] as? [String: Any],
					   let base64 = inline["data"] as? String,
					   let chunk = Data(base64Encoded: base64) {
						if firstAudio == nil { firstAudio = DubLog.ms(since: started) }
						pcm.append(chunk)
					}
				}
			}
			if content["turnComplete"] as? Bool == true { break }
		}
		guard !pcm.isEmpty else { throw LiveError.noAudio }
		DubLog.add("Live voice: first sound after \(firstAudio ?? -1) ms, whole phrase \(DubLog.ms(since: started)) ms, \(String(format: "%.1f", Double(pcm.count) / 48000)) s of audio")
		return pcm
	}

	// MARK: Wire

	private func send(_ object: [String: Any]) async throws {
		guard let socket else { throw LiveError.closed("no connection") }
		let data = try JSONSerialization.data(withJSONObject: object)
		try await socket.send(.string(String(decoding: data, as: UTF8.self)))
	}

	private func receiveData() async throws -> Data {
		guard let socket else { throw LiveError.closed("no connection") }
		do {
			switch try await socket.receive() {
			case .data(let data): return data
			case .string(let string): return Data(string.utf8)
			@unknown default: return Data()
			}
		} catch {
			// The service explains why it closed in the close reason (for example a used-up quota)
			let reason = socket.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
			if !reason.isEmpty { throw LiveError.closed(reason) }
			throw error
		}
	}

	private func withTimeout<T: Sendable>(_ seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
		try await withThrowingTaskGroup(of: T.self) { group in
			group.addTask { try await operation() }
			group.addTask {
				try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
				await self.abort()   // wakes the waiting receive() so the group can finish
				throw LiveError.timeout
			}
			defer { group.cancelAll() }
			guard let first = try await group.next() else { throw LiveError.timeout }
			return first
		}
	}
}

/// What the rest of the package uses: ask for the audio of a phrase, with a short pause after a failure
/// so that a broken connection or a used-up quota does not make every phrase wait for a timeout.
final class LiveVoice {

	private let session = LiveVoiceSession()
	private let lock = NSLock()
	private var blocked: Date?

	/// Called on the main queue when the pause starts or ends
	var onBlockChanged: ((Date?) -> Void)?

	var blockedUntil: Date? {
		lock.lock(); defer { lock.unlock() }
		if let blocked, blocked > Date() { return blocked }
		return nil
	}

	func clearBlock() {
		lock.lock(); blocked = nil; lock.unlock()
		DispatchQueue.main.async { self.onBlockChanged?(nil) }
	}

	private func block(for seconds: TimeInterval) {
		let until = Date().addingTimeInterval(seconds)
		lock.lock(); blocked = until; lock.unlock()
		DubLog.add("Live voice paused for \(Int(seconds)) s")
		DispatchQueue.main.async { self.onBlockChanged?(until) }
	}

	func synthesize(_ text: String, voice: String, completion: @escaping (Result<Data, TranslationFailure>) -> Void) {
		let key = (UserDefaults.standard.string(forKey: "UserGeminiAPIKey") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
		guard !key.isEmpty else {
			completion(.failure(TranslationFailure(message: tr("Gemini key is not set", "Ключ Gemini не задано"), isQuota: false)))
			return
		}
		if let until = blockedUntil {
			completion(.failure(TranslationFailure(message: limitText(until), isQuota: true)))
			return
		}
		Task {
			do {
				let pcm = try await session.speak(text, voice: voice, key: key)
				completion(.success(GeminiTranslator.asWAV(pcm, mime: "audio/pcm;rate=24000")))
			} catch {
				var message = error.localizedDescription
				message = message.replacingOccurrences(of: key, with: "***")
				let lower = message.lowercased()
				let isQuota = lower.contains("quota") || lower.contains("429") || lower.contains("resource_exhausted") || lower.contains("rate limit")
				DubLog.add("Live voice FAILED: \(DubLog.short(message, 200))")
				self.block(for: isQuota ? 300 : 30)
				completion(.failure(TranslationFailure(message: message, isQuota: isQuota)))
			}
		}
	}
}
