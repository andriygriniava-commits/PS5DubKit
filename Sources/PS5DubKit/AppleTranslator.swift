import Foundation
import Translation

/// Переклад НА ПРИСТРОЇ через Apple Translation (без інтернету й без ключа).
/// Сесія без інтерфейсу доступна з iOS 26 і лише для вже завантажених мов.
@available(iOS 26.0, *)
actor AppleTranslator {

	private var sessions: [String: TranslationSession] = [:]
	private let target = Locale.Language(identifier: "uk")

	func translate(_ text: String, from sourceCode: String) async -> Result<String, TranslationFailure> {
		do {
			let session: TranslationSession
			if let cached = sessions[sourceCode] {
				session = cached
			} else {
				session = TranslationSession(installedSource: Locale.Language(identifier: sourceCode), target: target)
				sessions[sourceCode] = session
			}
			let response = try await session.translate(text)
			let cleaned = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
			if cleaned.isEmpty {
				return .failure(TranslationFailure(message: "Порожній переклад на пристрої", isQuota: false))
			}
			return .success(cleaned)
		} catch {
			sessions[sourceCode] = nil
			return .failure(TranslationFailure(message: "На пристрої: \(error.localizedDescription). Завантажте мову в Settings > Dubbing", isQuota: false))
		}
	}
}
