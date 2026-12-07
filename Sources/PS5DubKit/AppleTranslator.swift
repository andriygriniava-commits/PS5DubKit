import Foundation
import Translation

/// Translation ON THE DEVICE through Apple Translation (no internet, no key).
/// A session without a screen exists from iOS 26 and only for language packs that are already installed.
@available(iOS 26.0, *)
actor AppleTranslator {

	private var sessions: [String: TranslationSession] = [:]

	func translate(_ text: String, fromCode source: String) async -> Result<String, TranslationFailure> {
		do {
			let session: TranslationSession
			let key = source + ">" + TargetLanguage.code
			if let cached = sessions[key] {
				session = cached
			} else {
				session = TranslationSession(installedSource: Locale.Language(identifier: source), target: TargetLanguage.language)
				sessions[key] = session
			}
			let response = try await session.translate(text)
			let cleaned = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
			if cleaned.isEmpty {
				return .failure(TranslationFailure(message: tr("Empty on-device translation", "Порожній переклад на пристрої"), isQuota: false))
			}
			return .success(cleaned)
		} catch {
			sessions[source + ">" + TargetLanguage.code] = nil
			return .failure(TranslationFailure(message: tr("On-device: ", "На пристрої: ") + error.localizedDescription, isQuota: false))
		}
	}
}
