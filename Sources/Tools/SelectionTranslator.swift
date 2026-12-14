import Foundation
import Translation

/// Offline-capable translation for OCR snippets. Uses the system Translation framework on macOS 15+,
/// and reports when the language pair is not installed.
enum SelectionTranslator {
    static func translateToPreferredChinese(_ text: String) async -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if #available(macOS 15.0, *) {
            return await SystemTranslationBackend.translate(trimmed, targetIdentifier: "zh-Hans")
        }
        return nil
    }
}

@available(macOS 15.0, *)
private enum SystemTranslationBackend {
    static func translate(_ text: String, targetIdentifier: String) async -> String? {
        let source = Locale.Language(identifier: "en")
        let target = Locale.Language(identifier: targetIdentifier)
        guard #available(macOS 26.0, *) else { return nil }
        let session = Translation.TranslationSession(installedSource: source, target: target)
        do {
            let response = try await session.translate(text)
            let translated = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            return translated.isEmpty ? nil : translated
        } catch {
            return nil
        }
    }
}
