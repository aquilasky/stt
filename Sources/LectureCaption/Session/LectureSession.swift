import Foundation

struct LectureSession: Identifiable, Codable, Sendable {
    let id: UUID
    let startedAt: Date
    var endedAt: Date?
    var context: LectureContext
    var provider: SpeechProviderKind

    init(
        id: UUID = UUID(),
        startedAt: Date = .now,
        endedAt: Date? = nil,
        context: LectureContext,
        provider: SpeechProviderKind
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.context = context
        self.provider = provider
    }
}

struct LectureContext: Codable, Sendable {
    var courseName: String
    var topic: String
    var sourceLanguage: RecognitionLanguage
    var targetLanguage: TargetLanguage
    var glossary: [GlossaryEntry]
}

struct GlossaryEntry: Identifiable, Codable, Sendable {
    let id: UUID
    var source: String
    var target: String

    init(id: UUID = UUID(), source: String, target: String) {
        self.id = id
        self.source = source
        self.target = target
    }
}

struct CaptionSegment: Identifiable, Codable, Sendable {
    let id: UUID
    let sequence: Int
    var sourceText: String
    var translatedText: String?
    var startedAt: TimeInterval
    var endedAt: TimeInterval?
    var state: CaptionState
    var userEdited: Bool
    var revision: Int

    var isEditableByUser: Bool {
        switch state {
        case .committed, .completed, .translationFailed: true
        case .provisional, .translating: false
        }
    }

    init(
        id: UUID = UUID(),
        sequence: Int,
        sourceText: String,
        translatedText: String? = nil,
        startedAt: TimeInterval,
        endedAt: TimeInterval? = nil,
        state: CaptionState,
        userEdited: Bool = false,
        revision: Int = 0
    ) {
        self.id = id
        self.sequence = sequence
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.state = state
        self.userEdited = userEdited
        self.revision = revision
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case sequence
        case sourceText
        case translatedText
        case startedAt
        case endedAt
        case state
        case userEdited
        case revision
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        sequence = try container.decode(Int.self, forKey: .sequence)
        sourceText = try container.decode(String.self, forKey: .sourceText)
        translatedText = try container.decodeIfPresent(String.self, forKey: .translatedText)
        startedAt = try container.decode(TimeInterval.self, forKey: .startedAt)
        endedAt = try container.decodeIfPresent(TimeInterval.self, forKey: .endedAt)
        state = try container.decode(CaptionState.self, forKey: .state)
        userEdited = try container.decodeIfPresent(Bool.self, forKey: .userEdited) ?? false
        revision = try container.decodeIfPresent(Int.self, forKey: .revision) ?? 0
    }
}

enum CaptionState: String, Codable, Sendable {
    case provisional
    case committed
    case translating
    case completed
    case translationFailed
}
