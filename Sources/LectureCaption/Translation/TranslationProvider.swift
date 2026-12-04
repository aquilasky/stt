import Foundation

struct TranslationRequest: Sendable {
    let segmentID: UUID
    let sourceText: String
    let recentContext: [TranslationContextSegment]
    let courseName: String
    let topic: String
    let glossary: [GlossaryEntry]
    let sourceLanguage: RecognitionLanguage
    let targetLanguage: TargetLanguage

    func replacingRecentContext(_ recentContext: [TranslationContextSegment]) -> TranslationRequest {
        TranslationRequest(
            segmentID: segmentID,
            sourceText: sourceText,
            recentContext: recentContext,
            courseName: courseName,
            topic: topic,
            glossary: glossary,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage
        )
    }
}

struct TranslationContextSegment: Sendable, Equatable {
    let sourceText: String
    let translatedText: String?
}

struct LiveTranslationDraft: Equatable, Sendable {
    let text: String
    let sourceText: String
    let isAwaitingFirstToken: Bool
    let revision: Int
}

protocol TranslationProvider: Sendable {
    func translate(_ request: TranslationRequest) async throws -> TranslationResult
    func streamTranslate(
        _ request: TranslationRequest,
        onPartialText: @escaping @Sendable (String) async -> Void
    ) async throws -> TranslationResult
}

extension TranslationProvider {
    func streamTranslate(
        _ request: TranslationRequest,
        onPartialText: @escaping @Sendable (String) async -> Void
    ) async throws -> TranslationResult {
        try await translate(request)
    }
}

struct TranslationResult: Sendable {
    let text: String
    var usage: TranslationUsage? = nil
    var usageError: String? = nil
}
