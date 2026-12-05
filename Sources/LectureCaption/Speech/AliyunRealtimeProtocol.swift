import Foundation

struct AliyunRealtimeEndpoint: Sendable, Equatable {
    let url: URL
    let workspaceID: String
}

struct AliyunRealtimeSettings: Sendable, Equatable {
    enum Region: String, Codable, Sendable, CaseIterable {
        case singapore
        case beijing

        var hostSuffix: String {
            switch self {
            case .singapore: "ap-southeast-1.maas.aliyuncs.com"
            case .beijing: "cn-beijing.maas.aliyuncs.com"
            }
        }

        var displayName: String {
            switch self {
            case .singapore: "新加坡"
            case .beijing: "北京"
            }
        }
    }

    let workspaceID: String
    let region: Region
    let model: String

    init(
        workspaceID: String,
        region: Region = .singapore,
        model: String = "qwen-audio-3.1-asr-flash-streaming"
    ) {
        self.workspaceID = workspaceID
        self.region = region
        self.model = model
    }

    var endpoint: AliyunRealtimeEndpoint? {
        guard let validatedWorkspaceID = validatedWorkspaceID else {
            return nil
        }

        let expectedHost = "\(validatedWorkspaceID).\(region.hostSuffix)"
        var components = URLComponents()
        components.scheme = "wss"
        components.host = expectedHost
        components.path = "/api-ws/v1/inference"

        guard let url = components.url,
              components.scheme == "wss",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.query == nil,
              components.fragment == nil,
              components.path == "/api-ws/v1/inference",
              components.host?.lowercased() == expectedHost.lowercased() else {
            return nil
        }

        return AliyunRealtimeEndpoint(url: url, workspaceID: validatedWorkspaceID)
    }

    private var validatedWorkspaceID: String? {
        let trimmed = workspaceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let scalars = trimmed.unicodeScalars
        guard (1...63).contains(scalars.count),
              let first = scalars.first,
              let last = scalars.last,
              isASCIIAlphaNumeric(first),
              isASCIIAlphaNumeric(last),
              scalars.allSatisfy({ isASCIIAlphaNumeric($0) || $0.value == 45 }) else {
            return nil
        }
        return trimmed.lowercased()
    }

    private func isASCIIAlphaNumeric(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 48...57, 65...90, 97...122:
            true
        default:
            false
        }
    }
}

enum AliyunRealtimeProtocol {
    static func runTask(
        taskID: String,
        settings: AliyunRealtimeSettings,
        speech: SpeechConfiguration
    ) throws -> String {
        let vocabulary = speech.glossary.reduce(into: [String: Int]()) { result, entry in
            let source = entry.source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !source.isEmpty else { return }
            result[source] = 3
        }
        let isQwenAudioModel = settings.model.lowercased().hasPrefix("qwen-audio-")
        let parameters = RunTaskParameters(
            format: "pcm",
            sampleRate: Int(speech.sampleRate.rounded()),
            punctuationPredictionEnabled: true,
            semanticPunctuationEnabled: isQwenAudioModel ? nil : false,
            maxSentenceSilence: 1_300,
            heartbeat: true,
            languageHints: languageHints(for: speech.sourceLanguage),
            vocabulary: vocabulary.isEmpty ? nil : vocabulary
        )
        let request = RunTaskRequest(
            header: TaskHeader(action: "run-task", taskID: taskID, streaming: "duplex"),
            payload: RunTaskPayload(model: settings.model, parameters: parameters)
        )
        return try encode(request)
    }

    static func finishTask(taskID: String) throws -> String {
        try encode(FinishTaskRequest(
            header: TaskHeader(action: "finish-task", taskID: taskID, streaming: "duplex"),
            payload: FinishTaskPayload()
        ))
    }

    static func parseServerEvent(_ text: String, expectedTaskID: String) throws -> TranscriptEvent? {
        try parseServerEvents(text, expectedTaskID: expectedTaskID).first
    }

    static func parseServerEvents(_ text: String, expectedTaskID: String) throws -> [TranscriptEvent] {
        let response = try JSONDecoder().decode(ServerEvent.self, from: Data(text.utf8))
        guard response.header.taskID == nil || response.header.taskID == expectedTaskID else {
            return []
        }

        switch response.header.event {
        case "task-started":
            return [.ready]
        case "task-finished":
            return [.finished]
        case "task-failed":
            return [.failed(
                code: response.header.errorCode ?? "UNKNOWN",
                message: response.header.errorMessage ?? "The recognition task failed."
            )]
        case "result-generated":
            guard let output = response.payload?.output,
                  let sentence = output.sentence,
                  sentence.heartbeat != true,
                  let sentenceID = sentence.sentenceID,
                  sentenceID != 0 else {
                return []
            }
            let startedAt = Double(sentence.beginTime ?? 0) / 1_000
            let endedAt = Double(sentence.endTime ?? sentence.beginTime ?? 0) / 1_000
            let id = String(sentenceID)
            let rawStash = sentence.stash ?? output.stash

            if sentence.sentenceEnd == true {
                let finalText = (sentence.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                var events: [TranscriptEvent] = [
                    .final(providerSentenceID: id, text: finalText, startedAt: startedAt, endedAt: endedAt)
                ]
                if let stashSentence = rawStash?.sentence,
                   let stashText = stashSentence.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !stashText.isEmpty {
                    let stashSentenceID: Int
                    if let explicitID = stashSentence.sentenceID, explicitID != 0 {
                        guard explicitID != sentenceID else { return events }
                        stashSentenceID = explicitID
                    } else {
                        stashSentenceID = sentenceID + 1
                    }
                    let stashStartedAt = Double(
                        stashSentence.beginTime ?? sentence.endTime ?? sentence.beginTime ?? 0
                    ) / 1_000
                    events.append(.partial(
                        providerSentenceID: String(stashSentenceID),
                        text: stashText,
                        startedAt: stashStartedAt,
                        stablePrefixText: ""
                    ))
                }
                return events
            }

            let stashText = rawStash?.text ?? sentence.stashText ?? output.stashText
            let rawSentenceText = sentence.text ?? ""
            let combinedText = (rawSentenceText + (stashText ?? ""))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !combinedText.isEmpty else {
                return []
            }
            let hasNonEmptyStash = !(stashText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let stablePrefixText: String? = hasNonEmptyStash
                ? rawSentenceText.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            return [.partial(
                providerSentenceID: id,
                text: combinedText,
                startedAt: startedAt,
                stablePrefixText: stablePrefixText
            )]
        default:
            return []
        }
    }

    private static func languageHints(for language: RecognitionLanguage) -> [String]? {
        switch language {
        case .automatic: nil
        case .english: ["en"]
        case .chinese: ["zh"]
        }
    }

    private static func encode<T: Encodable>(_ value: T) throws -> String {
        let data = try JSONEncoder().encode(value)
        guard let text = String(data: data, encoding: .utf8) else {
            throw AliyunProtocolError.invalidMessage
        }
        return text
    }
}

enum AliyunProtocolError: Error {
    case invalidMessage
}

private struct TaskHeader: Encodable {
    let action: String
    let taskID: String
    let streaming: String

    enum CodingKeys: String, CodingKey {
        case action
        case taskID = "task_id"
        case streaming
    }
}

private struct RunTaskRequest: Encodable {
    let header: TaskHeader
    let payload: RunTaskPayload
}

private struct RunTaskPayload: Encodable {
    let taskGroup = "audio"
    let task = "asr"
    let function = "recognition"
    let model: String
    let parameters: RunTaskParameters
    let input: [String: String] = [:]

    enum CodingKeys: String, CodingKey {
        case taskGroup = "task_group"
        case task
        case function
        case model
        case parameters
        case input
    }
}

private struct RunTaskParameters: Encodable {
    let format: String
    let sampleRate: Int
    let punctuationPredictionEnabled: Bool
    let semanticPunctuationEnabled: Bool?
    let maxSentenceSilence: Int
    let heartbeat: Bool
    let languageHints: [String]?
    let vocabulary: [String: Int]?

    enum CodingKeys: String, CodingKey {
        case format
        case sampleRate = "sample_rate"
        case punctuationPredictionEnabled = "punctuation_prediction_enabled"
        case semanticPunctuationEnabled = "semantic_punctuation_enabled"
        case maxSentenceSilence = "max_sentence_silence"
        case heartbeat
        case languageHints = "language_hints"
        case vocabulary
    }
}

private struct FinishTaskRequest: Encodable {
    let header: TaskHeader
    let payload: FinishTaskPayload
}

private struct FinishTaskPayload: Encodable {
    let input: [String: String] = [:]
}

private struct ServerEvent: Decodable {
    let header: ServerHeader
    let payload: ServerPayload?
}

private struct ServerHeader: Decodable {
    let taskID: String?
    let event: String
    let errorCode: String?
    let errorMessage: String?

    enum CodingKeys: String, CodingKey {
        case taskID = "task_id"
        case event
        case errorCode = "error_code"
        case errorMessage = "error_message"
    }
}

private struct ServerPayload: Decodable {
    let output: ServerOutput?
}

private struct ServerOutput: Decodable {
    let sentence: ServerSentence?
    let stash: ServerStash?
    let stashText: String?

    enum CodingKeys: String, CodingKey {
        case sentence
        case stash
        case stashText = "stash_text"
    }
}

private struct ServerSentence: Decodable {
    let text: String?
    let beginTime: Int?
    let endTime: Int?
    let sentenceEnd: Bool?
    let sentenceID: Int?
    let heartbeat: Bool?
    let stash: ServerStash?
    let stashText: String?

    enum CodingKeys: String, CodingKey {
        case text
        case beginTime = "begin_time"
        case endTime = "end_time"
        case sentenceEnd = "sentence_end"
        case sentenceID = "sentence_id"
        case heartbeat
        case stash
        case stashText = "stash_text"
    }
}

private enum ServerStash: Decodable {
    case text(String)
    case sentence(ServerStashSentence)

    init(from decoder: Decoder) throws {
        if let container = try? decoder.singleValueContainer(),
           let text = try? container.decode(String.self) {
            self = .text(text)
            return
        }
        self = .sentence(try ServerStashSentence(from: decoder))
    }

    var text: String? {
        switch self {
        case let .text(value): value
        case let .sentence(sentence): sentence.text
        }
    }

    var sentence: ServerStashSentence? {
        switch self {
        case .text: nil
        case let .sentence(sentence): sentence
        }
    }
}

private struct ServerStashSentence: Decodable {
    let text: String?
    let beginTime: Int?
    let endTime: Int?
    let sentenceID: Int?

    enum CodingKeys: String, CodingKey {
        case text
        case beginTime = "begin_time"
        case endTime = "end_time"
        case sentenceID = "sentence_id"
    }
}
