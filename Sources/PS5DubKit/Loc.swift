import Foundation

/// UI language follows the phone: Ukrainian when the phone is Ukrainian, English otherwise.
func tr(_ en: String, _ uk: String) -> String {
	let code = Locale.preferredLanguages.first ?? "en"
	return code.hasPrefix("uk") ? uk : en
}

/// Language everything is translated into: the phone's language.
enum TargetLanguage {
	static var code: String { Locale.current.language.languageCode?.identifier ?? "en" }
	static var language: Locale.Language { Locale.Language(identifier: code) }
	/// English name of the language, for the Gemini prompt
	static var englishName: String { Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code }
	/// Locale for the voice (e.g. uk-UA)
	static var voiceLocale: String { Locale.current.identifier.replacingOccurrences(of: "_", with: "-") }
}
