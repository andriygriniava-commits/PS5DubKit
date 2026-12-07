import Foundation

/// UI language follows the phone: Ukrainian when the phone is Ukrainian, English otherwise.
func tr(_ en: String, _ uk: String) -> String {
	let code = Locale.preferredLanguages.first ?? "en"
	return code.hasPrefix("uk") ? uk : en
}

/// Time for the user: only the time if it is today, otherwise date and time.
func timeText(_ date: Date) -> String {
	let f = DateFormatter()
	f.locale = Locale.current
	f.timeStyle = .short
	f.dateStyle = Calendar.current.isDateInToday(date) ? .none : .short
	return f.string(from: date)
}

/// Text about the Gemini voice limit: seconds for a short pause (per-minute limit), a time for a long one (daily limit)
func limitText(_ until: Date) -> String {
	let seconds = Int(until.timeIntervalSinceNow.rounded(.up))
	if seconds <= 90 {
		let n = max(seconds, 1)
		return tr("Gemini voice limit, retry in \(n) s", "Ліміт голосу Gemini, спробую за \(n) с")
	}
	return tr("Gemini voice limit reached until ", "Ліміт голосу Gemini вичерпано до ") + timeText(until)
}

/// Removes ellipses (the voice must not read them): a short pause stays in the middle, nothing at the end
func speechClean(_ text: String) -> String {
	var t = text.replacingOccurrences(of: "\u{2026}", with: "...")
	t = t.replacingOccurrences(of: "\\.{2,}", with: ",", options: .regularExpression)
	t = t.replacingOccurrences(of: "\\s*,(\\s*,)+", with: ",", options: .regularExpression)
	t = t.replacingOccurrences(of: "([.!?]),", with: "$1", options: .regularExpression)
	t = t.trimmingCharacters(in: CharacterSet(charactersIn: ", ").union(.whitespacesAndNewlines))
	return t
}

/// A language the user can choose for the translation and the voice.
struct DubbingLanguage: Identifiable {
	let id: String
	/// Name in the language of the phone's interface
	var name: String { Locale.current.localizedString(forIdentifier: id) ?? id }
}

let dubbingTargetLanguages: [DubbingLanguage] = [
	"uk", "en", "ru", "de", "fr", "es", "it", "pl", "pt-BR", "tr", "ja", "ko", "zh-Hans", "nl", "ar", "hi", "id", "th", "vi"
].map { DubbingLanguage(id: $0) }

/// Language everything is translated into and spoken in: the user's choice, by default the phone's language.
enum TargetLanguage {
	static let storageKey = "Dub.targetLanguage"
	static let systemChoice = "system"

	static var choice: String { UserDefaults.standard.string(forKey: storageKey) ?? systemChoice }
	static var isSystem: Bool { choice == systemChoice }
	static var systemCode: String { Locale.current.language.languageCode?.identifier ?? "en" }
	static var code: String { isSystem ? systemCode : choice }
	static var language: Locale.Language { Locale.Language(identifier: code) }

	/// "pt-BR" -> "pt"
	static func base(of code: String) -> String {
		String(code.split(separator: "-").first ?? Substring(code))
	}
	static var baseCode: String { base(of: code) }

	/// English name of the language, for the Gemini prompt
	static var englishName: String { Locale(identifier: "en").localizedString(forIdentifier: code) ?? code }

	private static let regions: [String: String] = [
		"en": "en-US", "uk": "uk-UA", "ru": "ru-RU", "de": "de-DE", "fr": "fr-FR", "es": "es-ES", "it": "it-IT",
		"pl": "pl-PL", "pt": "pt-BR", "tr": "tr-TR", "ja": "ja-JP", "ko": "ko-KR", "zh": "zh-CN", "nl": "nl-NL",
		"ar": "ar-SA", "hi": "hi-IN", "id": "id-ID", "th": "th-TH", "vi": "vi-VN"
	]

	/// Locale for the voice (e.g. uk-UA)
	static var voiceLocale: String {
		if isSystem {
			if let region = Locale.current.region?.identifier { return "\(systemCode)-\(region)" }
			return systemCode
		}
		return regions[baseCode] ?? code
	}
}
