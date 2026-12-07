import Foundation

struct TranslationFailure: Error {
	let message: String
	/// true: ліміт/недоступність моделей, а не помилка ключа чи мережі
	let isQuota: Bool
}

/// Переклад субтитрів через Gemini API (ключ користувача, BYOK).
/// Моделі не прописані жорстко: ключ перевіряється реальним запитом по черзі до кожної кандидатки,
/// а під час роботи при 404/429 береться наступна модель зі збереженого списку.
final class GeminiTranslator {

	private let host = "https://generativelanguage.googleapis.com/v1beta"
	private let preferred = ["gemini-3.8-flash", "gemini-3.7-flash", "gemini-3.6-flash",
	                         "gemini-3.5-flash", "gemini-3-flash-preview", "gemini-3.1-flash-lite"]
	private let defaults = UserDefaults.standard
	private let lock = NSLock()
	private var apiKey: String
	private var models: [String]

	init() {
		apiKey = defaults.string(forKey: "UserGeminiAPIKey") ?? ""
		models = defaults.stringArray(forKey: "UserGeminiModels") ?? ["gemini-3.6-flash"]
	}

	func setApiKey(_ key: String) {
		let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
		lock.lock()
		apiKey = trimmed
		lock.unlock()
		defaults.set(trimmed, forKey: "UserGeminiAPIKey")
	}

	private func snapshot() -> (key: String, models: [String]) {
		lock.lock()
		defer { lock.unlock() }
		return (apiKey, models)
	}

	private func storeModels(_ list: [String]) {
		lock.lock()
		models = list
		lock.unlock()
		defaults.set(list, forKey: "UserGeminiModels")
	}

	private func googleMessage(_ data: Data?) -> String {
		guard let data = data,
		      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
		      let err = json["error"] as? [String: Any],
		      let message = err["message"] as? String else { return "" }
		return String(message.prefix(160))
	}

	private func makeRequest(path: String, key: String, body: [String: Any]?) -> URLRequest? {
		guard let url = URL(string: "\(host)/\(path)") else { return nil }
		var request = URLRequest(url: url)
		request.timeoutInterval = 20
		request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
		if let body = body {
			request.httpMethod = "POST"
			request.setValue("application/json", forHTTPHeaderField: "Content-Type")
			request.httpBody = try? JSONSerialization.data(withJSONObject: body)
		}
		return request
	}

	// MARK: - Перевірка ключа

	func validateKey(completion: @escaping (Bool, String) -> Void) {
		let key = snapshot().key
		guard !key.isEmpty else {
			completion(false, tr("Key is empty", "Ключ порожній"))
			return
		}
		guard let listRequest = makeRequest(path: "models?pageSize=200", key: key, body: nil) else {
			completion(false, tr("Could not build the request", "Не вдалося сформувати запит"))
			return
		}
		URLSession.shared.dataTask(with: listRequest) { [weak self] data, response, error in
			guard let self = self else { return }
			if let error = error {
				completion(false, tr("Network error: ", "Помилка мережі: ") + error.localizedDescription)
				return
			}
			guard let http = response as? HTTPURLResponse else {
				completion(false, tr("Unknown server response", "Невідома відповідь сервера"))
				return
			}
			guard http.statusCode == 200 else {
				let details = self.googleMessage(data)
				if http.statusCode == 400 || http.statusCode == 403 {
					completion(false, tr("Invalid Google key (code \(http.statusCode)): ", "Невірний ключ Google (код \(http.statusCode)): ") + details)
				} else {
					completion(false, tr("Google replied with code \(http.statusCode): ", "Google відповів кодом \(http.statusCode): ") + details)
				}
				return
			}

			var available: [String] = []
			if let data = data,
			   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			   let items = json["models"] as? [[String: Any]] {
				for item in items {
					let methods = item["supportedGenerationMethods"] as? [String] ?? []
					if methods.contains("generateContent"), let name = item["name"] as? String {
						available.append(name.replacingOccurrences(of: "models/", with: ""))
					}
				}
			}
			guard !available.isEmpty else {
				completion(false, tr("Key is valid but no models are available", "Ключ дійсний, але немає доступних моделей"))
				return
			}

			var candidates = self.preferred.filter { available.contains($0) }
			for name in available {
				let skip = name.contains("lite") || name.contains("tts") || name.contains("image") || name.contains("omni")
				if name.contains("flash") && !skip && !candidates.contains(name) {
					candidates.append(name)
				}
			}
			if candidates.isEmpty { candidates = available }
			self.probe(candidates, key: key, index: 0, failures: [], completion: completion)
		}.resume()
	}

	private func probe(_ list: [String], key: String, index: Int, failures: [String],
	                   completion: @escaping (Bool, String) -> Void) {
		guard index < list.count else {
			completion(false, tr("Key is valid but no model answered: ", "Ключ дійсний, але жодна модель не відповіла: ") + failures.prefix(4).joined(separator: "; "))
			return
		}
		let model = list[index]
		let body: [String: Any] = ["contents": [["parts": [["text": "Ping"]]]]]
		guard let request = makeRequest(path: "models/\(model):generateContent", key: key, body: body) else {
			completion(false, tr("Could not build the request", "Не вдалося сформувати запит"))
			return
		}
		URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
			guard let self = self else { return }
			var failed = failures
			if let error = error {
				failed.append("\(model): " + tr("network", "мережа") + " (\(error.localizedDescription))")
			} else if let http = response as? HTTPURLResponse {
				if http.statusCode == 200 {
					self.storeModels([model] + Array(list.suffix(from: index + 1)))
					let note = failures.isEmpty ? "" : tr(" (skipped: \(failures.count))", " (пропущено: \(failures.count))")
					completion(true, tr("Key works. Model: ", "Ключ працює. Модель: ") + "\(model)\(note)")
					return
				}
				let reason = http.statusCode == 429 ? tr("limit reached", "ліміт вичерпано") : (http.statusCode == 404 ? tr("unavailable", "недоступна") : tr("code \(http.statusCode)", "код \(http.statusCode)"))
				failed.append("\(model): \(reason)")
			} else {
				failed.append("\(model): " + tr("unknown response", "невідома відповідь"))
			}
			self.probe(list, key: key, index: index + 1, failures: failed, completion: completion)
		}.resume()
	}

	// MARK: - Переклад

	func translate(_ text: String, completion: @escaping (Result<String, TranslationFailure>) -> Void) {
		let snap = snapshot()
		guard !snap.key.isEmpty else {
			completion(.failure(TranslationFailure(message: tr("Gemini key is not set", "Ключ Gemini не задано"), isQuota: false)))
			return
		}
		attempt(text, key: snap.key, list: snap.models, index: 0, skipped: [], completion: completion)
	}

	private func attempt(_ text: String, key: String, list: [String], index: Int, skipped: [String],
	                     completion: @escaping (Result<String, TranslationFailure>) -> Void) {
		guard index < list.count else {
			completion(.failure(TranslationFailure(message: tr("All models unavailable: ", "Усі моделі недоступні: ") + skipped.joined(separator: ", "), isQuota: true)))
			return
		}
		let model = list[index]
		let started = CFAbsoluteTimeGetCurrent()
		let prompt = "Translate this video game subtitle into \(TargetLanguage.englishName), concisely and naturally, keeping the meaning. Do not include character names in the translation: if a person is addressed or mentioned by name, leave the name out in a natural way so the sentence still reads correctly. Return only the translation, no comments: \"\(text)\""
		let body: [String: Any] = ["contents": [["parts": [["text": prompt]]]]]
		guard let request = makeRequest(path: "models/\(model):generateContent", key: key, body: body) else {
			completion(.failure(TranslationFailure(message: tr("Could not build the request", "Не вдалося сформувати запит"), isQuota: false)))
			return
		}
		URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
			guard let self = self else { return }
			if let error = error {
				DubLog.add("Gemini translate \(model) network error after \(DubLog.ms(since: started)) ms: \(error.localizedDescription)")
				completion(.failure(TranslationFailure(message: tr("Network: ", "Мережа: ") + error.localizedDescription, isQuota: false)))
				return
			}
			guard let http = response as? HTTPURLResponse else {
				completion(.failure(TranslationFailure(message: tr("Unknown Google response", "Невідома відповідь Google"), isQuota: false)))
				return
			}
			DubLog.add("Gemini translate \(model) -> \(http.statusCode) in \(DubLog.ms(since: started)) ms")
			if http.statusCode == 429 || http.statusCode == 404 {
				var next = skipped
				next.append("\(model): \(http.statusCode)")
				self.attempt(text, key: key, list: list, index: index + 1, skipped: next, completion: completion)
				return
			}
			guard http.statusCode == 200 else {
				completion(.failure(TranslationFailure(message: tr("Google code \(http.statusCode): ", "Google код \(http.statusCode): ") + self.googleMessage(data), isQuota: false)))
				return
			}
			if let data = data,
			   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			   let candidates = json["candidates"] as? [[String: Any]],
			   let first = candidates.first,
			   let content = first["content"] as? [String: Any],
			   let parts = content["parts"] as? [[String: Any]],
			   let part = parts.first,
			   let translated = part["text"] as? String {
				let cleaned = translated.trimmingCharacters(in: .whitespacesAndNewlines)
				if !cleaned.isEmpty {
					if index > 0 { self.storeModels([model] + list.filter { $0 != model }) }
					completion(.success(cleaned))
					return
				}
			}
			completion(.failure(TranslationFailure(message: tr("Empty answer from \(model)", "Порожня відповідь моделі \(model)"), isQuota: false)))
		}.resume()
	}

	// MARK: - Voice (Gemini TTS)

	private let ttsModels = ["gemini-3.8-flash-lite-tts", "gemini-3.8-flash-tts"]
	private let blockKey = "Dub.voiceBlockedUntil"

	/// Called on the main queue when the voice limit starts or ends
	var onVoiceBlockChanged: ((Date?) -> Void)?

	/// Until when Gemini voice requests are paused because the quota is used up (nil = not paused)
	var voiceBlockedUntil: Date? {
		let t = defaults.double(forKey: blockKey)
		return t > Date().timeIntervalSince1970 ? Date(timeIntervalSince1970: t) : nil
	}

	func clearVoiceBlock() {
		defaults.removeObject(forKey: blockKey)
		DispatchQueue.main.async { self.onVoiceBlockChanged?(nil) }
	}

	private func blockVoice(for seconds: TimeInterval) {
		let until = Date().addingTimeInterval(max(seconds, 5))
		defaults.set(until.timeIntervalSince1970, forKey: blockKey)
		DubLog.add("Gemini voice paused until \(timeText(until)): the quota is used up")
		DispatchQueue.main.async { self.onVoiceBlockChanged?(until) }
	}

	/// Google tells in the 429 answer when to try again, e.g. "retryDelay": "42041s"
	private func retryDelay(_ data: Data?) -> TimeInterval? {
		guard let data,
		      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
		      let error = json["error"] as? [String: Any],
		      let details = error["details"] as? [[String: Any]] else { return nil }
		for detail in details {
			if let delay = detail["retryDelay"] as? String,
			   let value = Double(delay.trimmingCharacters(in: CharacterSet(charactersIn: "s"))) {
				return value
			}
		}
		return nil
	}

	/// Speech audio (WAV) for a text, in the chosen Gemini voice.
	func synthesize(_ text: String, voice: String, completion: @escaping (Result<Data, TranslationFailure>) -> Void) {
		let key = snapshot().key
		guard !key.isEmpty else {
			completion(.failure(TranslationFailure(message: tr("Gemini key is not set", "Ключ Gemini не задано"), isQuota: false)))
			return
		}
		if let until = voiceBlockedUntil {
			completion(.failure(TranslationFailure(message: tr("Voice limit reached until ", "Ліміт голосу вичерпано до ") + timeText(until), isQuota: true)))
			return
		}
		speak(text, voice: voice, key: key, index: 0, quotaDelays: [], skipped: [], completion: completion)
	}

	private func speak(_ text: String, voice: String, key: String, index: Int, quotaDelays: [TimeInterval], skipped: [String],
	                   completion: @escaping (Result<Data, TranslationFailure>) -> Void) {
		guard index < ttsModels.count else {
			// Every voice model answered "quota": pause until the earliest time Google allows
			if quotaDelays.count == ttsModels.count {
				blockVoice(for: quotaDelays.min() ?? 1800)
			}
			completion(.failure(TranslationFailure(message: tr("Voice models unavailable: ", "Моделі голосу недоступні: ") + skipped.joined(separator: ", "), isQuota: true)))
			return
		}
		let model = ttsModels[index]
		let started = CFAbsoluteTimeGetCurrent()
		let body: [String: Any] = [
			"contents": [["parts": [["text": text]]]],
			"generationConfig": [
				"responseModalities": ["AUDIO"],
				"speechConfig": ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voice]]]
			]
		]
		guard let request = makeRequest(path: "models/\(model):generateContent", key: key, body: body) else {
			completion(.failure(TranslationFailure(message: tr("Could not build the request", "Не вдалося сформувати запит"), isQuota: false)))
			return
		}
		URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
			guard let self = self else { return }
			if let error = error {
				DubLog.add("Gemini voice \(model) network error after \(DubLog.ms(since: started)) ms: \(error.localizedDescription)")
				completion(.failure(TranslationFailure(message: tr("Network: ", "Мережа: ") + error.localizedDescription, isQuota: false)))
				return
			}
			guard let http = response as? HTTPURLResponse else {
				completion(.failure(TranslationFailure(message: tr("Unknown Google response", "Невідома відповідь Google"), isQuota: false)))
				return
			}
			DubLog.add("Gemini voice \(model) -> \(http.statusCode) in \(DubLog.ms(since: started)) ms, \(data?.count ?? 0) bytes")
			if http.statusCode == 429 || http.statusCode == 404 || http.statusCode == 503 {
				var next = skipped
				next.append("\(model): \(http.statusCode)")
				var delays = quotaDelays
				if http.statusCode == 429 { delays.append(self.retryDelay(data) ?? 1800) }
				self.speak(text, voice: voice, key: key, index: index + 1, quotaDelays: delays, skipped: next, completion: completion)
				return
			}
			guard http.statusCode == 200 else {
				completion(.failure(TranslationFailure(message: tr("Google code \(http.statusCode): ", "Google код \(http.statusCode): ") + self.googleMessage(data), isQuota: false)))
				return
			}
			if let data = data,
			   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			   let candidates = json["candidates"] as? [[String: Any]],
			   let content = candidates.first?["content"] as? [String: Any],
			   let parts = content["parts"] as? [[String: Any]],
			   let inline = parts.first?["inlineData"] as? [String: Any],
			   let base64 = inline["data"] as? String,
			   let audio = Data(base64Encoded: base64) {
				let mime = inline["mimeType"] as? String ?? ""
				completion(.success(Self.asWAV(audio, mime: mime)))
				return
			}
			completion(.failure(TranslationFailure(message: tr("No audio in the answer from ", "Немає звуку у відповіді ") + model, isQuota: false)))
		}.resume()
	}

	/// The test answer was a ready WAV (24 kHz, mono, 16 bit). If a raw PCM ever comes back, wrap it so the player accepts it.
	private static func asWAV(_ audio: Data, mime: String) -> Data {
		if audio.starts(with: [0x52, 0x49, 0x46, 0x46]) { return audio }   // "RIFF"
		var rate: UInt32 = 24000
		if let range = mime.range(of: "rate="), let value = UInt32(mime[range.upperBound...].prefix { $0.isNumber }) { rate = value }
		var header = Data()
		func u32(_ v: UInt32) { var x = v.littleEndian; header.append(Data(bytes: &x, count: 4)) }
		func u16(_ v: UInt16) { var x = v.littleEndian; header.append(Data(bytes: &x, count: 2)) }
		header.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + audio.count))
		header.append(contentsOf: Array("WAVEfmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
		header.append(contentsOf: Array("data".utf8)); u32(UInt32(audio.count))
		return header + audio
	}
}
