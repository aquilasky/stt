import Foundation

enum DeepSeekTranslationError: LocalizedError, Equatable {
    case missingAPIKey
    case invalidResponse
    case requestFailed(statusCode: Int)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey: "未配置 DeepSeek API Key。"
        case .invalidResponse: "DeepSeek 返回了无法读取的译文。"
        case let .requestFailed(statusCode): "DeepSeek 翻译请求失败（HTTP \(statusCode)）。"
        }
    }
}

protocol DeepSeekHTTPTransport: Sendable {
    func perform(_ request: URLRequest) async throws -> (Data, URLResponse)
    func stream(_ request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse)
}

extension DeepSeekHTTPTransport {
    func stream(_ request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        let (data, response) = try await perform(request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw DeepSeekTranslationError.invalidResponse
        }
        let text = String(decoding: data, as: UTF8.self)
        let lineStream = AsyncThrowingStream<String, Error> { continuation in
            for line in text.split(whereSeparator: \.isNewline) {
                continuation.yield(String(line))
            }
            continuation.finish()
        }
        return (lineStream, httpResponse)
    }
}

struct URLSessionDeepSeekHTTPTransport: DeepSeekHTTPTransport {
    func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await URLSession.shared.data(for: request)
    }

    func stream(_ request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw DeepSeekTranslationError.invalidResponse
        }
        let lineStream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines {
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
        return (lineStream, httpResponse)
    }
}

struct DeepSeekTranslationSettings: Sendable, Equatable {
    let endpoint: URL
    let model: String
    let timeout: TimeInterval
    let transientRetryDelay: Duration
    let streamUIThrottleInterval: Duration

    init(
        endpoint: URL = URL(string: "https://api.deepseek.com/chat/completions")!,
        model: String = "deepseek-v4-flash",
        timeout: TimeInterval = 20,
        transientRetryDelay: Duration = .milliseconds(300),
        streamUIThrottleInterval: Duration = .milliseconds(100)
    ) {
        self.endpoint = endpoint
        self.model = model
        self.timeout = timeout
        self.transientRetryDelay = transientRetryDelay
        self.streamUIThrottleInterval = streamUIThrottleInterval
    }
}

struct DeepSeekTranslationProvider: TranslationProvider {
    private let settings: DeepSeekTranslationSettings
    private let apiKeyLoader: @Sendable () throws -> String?
    private let transport: DeepSeekHTTPTransport

    init(
        settings: DeepSeekTranslationSettings = .init(),
        apiKeyLoader: @escaping @Sendable () throws -> String?,
        transport: DeepSeekHTTPTransport = URLSessionDeepSeekHTTPTransport()
    ) {
        self.settings = settings
        self.apiKeyLoader = apiKeyLoader
        self.transport = transport
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        guard let apiKey = try apiKeyLoader(), !apiKey.isEmpty else {
            throw DeepSeekTranslationError.missingAPIKey
        }

        do {
            return try await translateWithTransientRetry(request, apiKey: apiKey, includeContext: true)
        } catch let error as DeepSeekTranslationError {
            // Course metadata is optional enrichment. A malformed or oversized value
            // must not prevent the confirmed transcript from receiving a translation.
            guard request.hasTranslationContext,
                  error.isContextRetryable else {
                throw error
            }
            return try await translate(request, apiKey: apiKey, includeContext: false)
        }
    }

    func streamTranslate(
        _ request: TranslationRequest,
        onPartialText: @escaping @Sendable (String) async -> Void
    ) async throws -> TranslationResult {
        guard let apiKey = try apiKeyLoader(), !apiKey.isEmpty else {
            throw DeepSeekTranslationError.missingAPIKey
        }

        do {
            return try await streamTranslateWithTransientRetry(
                request,
                apiKey: apiKey,
                includeContext: true,
                onPartialText: onPartialText
            )
        } catch let error as DeepSeekTranslationError {
            guard request.hasTranslationContext,
                  error.isContextRetryable else {
                throw error
            }
            return try await streamTranslate(
                request,
                apiKey: apiKey,
                includeContext: false,
                onPartialText: onPartialText
            )
        }
    }

    private func streamTranslateWithTransientRetry(
        _ request: TranslationRequest,
        apiKey: String,
        includeContext: Bool,
        onPartialText: @escaping @Sendable (String) async -> Void
    ) async throws -> TranslationResult {
        do {
            return try await streamTranslate(
                request,
                apiKey: apiKey,
                includeContext: includeContext,
                onPartialText: onPartialText
            )
        } catch {
            guard !Task.isCancelled, Self.isTransientRetryable(error) else {
                throw error
            }
            if settings.transientRetryDelay > .zero {
                try await Task.sleep(for: settings.transientRetryDelay)
            }
            try Task.checkCancellation()
            return try await streamTranslate(
                request,
                apiKey: apiKey,
                includeContext: includeContext,
                onPartialText: onPartialText
            )
        }
    }

    private func streamTranslate(
        _ request: TranslationRequest,
        apiKey: String,
        includeContext: Bool,
        onPartialText: @escaping @Sendable (String) async -> Void
    ) async throws -> TranslationResult {
        var urlRequest = URLRequest(url: settings.endpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = settings.timeout
        urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        urlRequest.httpBody = try JSONEncoder().encode(DeepSeekRequest(
            model: settings.model,
            messages: messages(for: request, includeContext: includeContext),
            stream: true,
            streamOptions: .init(includeUsage: true)
        ))

        let (lines, httpResponse) = try await transport.stream(urlRequest)
        try Task.checkCancellation()
        guard (200...299).contains(httpResponse.statusCode) else {
            throw DeepSeekTranslationError.requestFailed(statusCode: httpResponse.statusCode)
        }

        let decoder = JSONDecoder()
        var accumulated = ""
        var lastEmitted = ""
        var lastEmitAt: ContinuousClock.Instant?
        var capturedUsage: DeepSeekTokenUsage?
        var sawSSEPayload = false
        var nonSSEBuffer = ""

        for try await rawLine in lines {
            try Task.checkCancellation()
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix(":") else { continue }

            if line.hasPrefix("data:") {
                sawSSEPayload = true
                let payload = String(line.dropFirst("data:".count))
                    .trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" {
                    break
                }
                guard let chunkData = payload.data(using: .utf8),
                      let chunk = try? decoder.decode(DeepSeekStreamChunk.self, from: chunkData) else {
                    continue
                }
                if let usage = chunk.usage {
                    capturedUsage = usage
                }
                if let delta = chunk.choices?.first?.delta?.content, !delta.isEmpty {
                    accumulated.append(delta)
                    let trimmed = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, trimmed != lastEmitted {
                        let now = ContinuousClock.now
                        let shouldEmit: Bool
                        if settings.streamUIThrottleInterval <= .zero {
                            shouldEmit = true
                        } else if let lastEmitAt {
                            shouldEmit = (now - lastEmitAt) >= settings.streamUIThrottleInterval
                        } else {
                            shouldEmit = true
                        }
                        if shouldEmit {
                            lastEmitted = trimmed
                            lastEmitAt = now
                            await onPartialText(trimmed)
                        }
                    }
                }
            } else if !sawSSEPayload {
                nonSSEBuffer.append(line)
            }
        }

        try Task.checkCancellation()

        // Fallback for non-SSE JSON responses (e.g. default transport wrapper over perform(_:)).
        if !sawSSEPayload, !nonSSEBuffer.isEmpty, let data = nonSSEBuffer.data(using: .utf8) {
            let translation = try DeepSeekResponse.translation(from: data)
            guard !translation.isEmpty else { throw DeepSeekTranslationError.invalidResponse }
            await onPartialText(translation)
            do {
                let usage = try decoder.decode(DeepSeekUsageEnvelope.self, from: data).usage
                guard usage.isValid else { throw APIUsageStoreError.invalidRecord }
                return TranslationResult(
                    text: translation,
                    usage: TranslationUsage(tokens: usage, model: settings.model, completedAt: .now)
                )
            } catch {
                return TranslationResult(
                    text: translation,
                    usageError: "DeepSeek 响应缺少有效 usage，该请求未计入用量；译文正常显示。"
                )
            }
        }

        let translation = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !translation.isEmpty else { throw DeepSeekTranslationError.invalidResponse }
        if translation != lastEmitted {
            await onPartialText(translation)
        }
        if let usage = capturedUsage, usage.isValid {
            return TranslationResult(
                text: translation,
                usage: TranslationUsage(tokens: usage, model: settings.model, completedAt: .now)
            )
        }
        return TranslationResult(
            text: translation,
            usageError: "DeepSeek 响应缺少有效 usage，该请求未计入用量；译文正常显示。"
        )
    }

    private func translateWithTransientRetry(
        _ request: TranslationRequest,
        apiKey: String,
        includeContext: Bool
    ) async throws -> TranslationResult {
        do {
            return try await translate(request, apiKey: apiKey, includeContext: includeContext)
        } catch {
            guard !Task.isCancelled, Self.isTransientRetryable(error) else {
                throw error
            }
            if settings.transientRetryDelay > .zero {
                try await Task.sleep(for: settings.transientRetryDelay)
            }
            try Task.checkCancellation()
            return try await translate(request, apiKey: apiKey, includeContext: includeContext)
        }
    }

    private static func isTransientRetryable(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let urlError = error as? URLError {
            return urlError.code == .timedOut || urlError.code == .networkConnectionLost
        }
        if case let .requestFailed(statusCode) = error as? DeepSeekTranslationError {
            return statusCode == 429 || (500...599).contains(statusCode)
        }
        return false
    }

    private func translate(
        _ request: TranslationRequest,
        apiKey: String,
        includeContext: Bool
    ) async throws -> TranslationResult {
        var urlRequest = URLRequest(url: settings.endpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = settings.timeout
        urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONEncoder().encode(DeepSeekRequest(
            model: settings.model,
            messages: messages(for: request, includeContext: includeContext),
            stream: false,
            streamOptions: nil
        ))

        let (data, response) = try await transport.perform(urlRequest)
        try Task.checkCancellation()
        guard let httpResponse = response as? HTTPURLResponse else {
            throw DeepSeekTranslationError.invalidResponse
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw DeepSeekTranslationError.requestFailed(statusCode: httpResponse.statusCode)
        }
        let translation = try DeepSeekResponse.translation(from: data)
        guard !translation.isEmpty else { throw DeepSeekTranslationError.invalidResponse }
        do {
            let usage = try JSONDecoder().decode(DeepSeekUsageEnvelope.self, from: data).usage
            guard usage.isValid else { throw APIUsageStoreError.invalidRecord }
            return TranslationResult(text: translation,
                usage: TranslationUsage(tokens: usage, model: settings.model, completedAt: .now))
        } catch {
            return TranslationResult(text: translation,
                usageError: "DeepSeek 响应缺少有效 usage，该请求未计入用量；译文正常显示。")
        }
    }

    private func systemPrompt(target: TargetLanguage) -> String {
        "你是课堂字幕翻译器。只输出当前句子的\(target.title)译文。可根据连续上下文调整语序、指代和省略，使译文自然连贯；必须保留原意和术语表，不补充事实，不解释，不总结。"
    }

    private func messages(for request: TranslationRequest, includeContext: Bool) -> [ChatMessage] {
        guard includeContext else {
            return [
                ChatMessage(role: "system", content: systemPrompt(target: request.targetLanguage)),
                ChatMessage(role: "user", content: "当前原文：\(bounded(request.sourceText, maximumLength: 2_000))")
            ]
        }

        let glossary = request.glossary.prefix(40)
            .filter { !$0.source.isEmpty && !$0.target.isEmpty }
            .map { "\(bounded($0.source, maximumLength: 120))=\(bounded($0.target, maximumLength: 120))" }
            .joined(separator: "；")
        var messages = [ChatMessage(
            role: "system",
            content: "\(systemPrompt(target: request.targetLanguage))\n课程：\(bounded(request.courseName, maximumLength: 160))\n主题：\(bounded(request.topic, maximumLength: 240))\n原文语言：\(request.sourceLanguage.title)\n术语：\(glossary)"
        )]
        for segment in request.recentContext.suffix(6) {
            messages.append(ChatMessage(role: "user", content: "上文原文：\(bounded(segment.sourceText, maximumLength: 600))"))
            if let translation = segment.translatedText, !translation.isEmpty {
                messages.append(ChatMessage(role: "assistant", content: bounded(translation, maximumLength: 800)))
            }
        }
        messages.append(ChatMessage(role: "user", content: "当前原文：\(bounded(request.sourceText, maximumLength: 2_000))"))
        return messages
    }

    private func bounded(_ value: String, maximumLength: Int) -> String {
        String(value.prefix(maximumLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private extension TranslationRequest {
    var hasTranslationContext: Bool {
        !courseName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !glossary.isEmpty
            || !recentContext.isEmpty
    }
}

private extension DeepSeekTranslationError {
    var isContextRetryable: Bool {
        guard case let .requestFailed(statusCode) = self else { return false }
        return statusCode == 400 || statusCode == 413 || statusCode == 422
    }
}

extension DeepSeekTranslationProvider {
    static func localCredentialsBacked(
        settings: DeepSeekTranslationSettings = .init(),
        store: LocalCredentialsStore = .default
    ) -> DeepSeekTranslationProvider {
        #if DEBUG
        if let fixture = DebugFixtureHarness.makeDeepSeekProvider(settings: settings) {
            return fixture
        }
        #endif
        return DeepSeekTranslationProvider(settings: settings, apiKeyLoader: {
            try store.loadDeepSeekAPIKey()
        })
    }
}

private struct DeepSeekRequest: Encodable {
    let model: String
    let messages: [ChatMessage]
    let stream: Bool
    let streamOptions: StreamOptions?
    let thinking = Thinking(type: "disabled")

    enum CodingKeys: String, CodingKey {
        case model
        case messages
        case stream
        case streamOptions = "stream_options"
        case thinking
    }

    struct StreamOptions: Encodable {
        let includeUsage: Bool

        enum CodingKeys: String, CodingKey {
            case includeUsage = "include_usage"
        }
    }
}

private struct DeepSeekStreamChunk: Decodable {
    let choices: [Choice]?
    let usage: DeepSeekTokenUsage?

    struct Choice: Decodable {
        let delta: Delta?
    }

    struct Delta: Decodable {
        let content: String?
    }
}

private struct ChatMessage: Encodable {
    let role: String
    let content: String
}

private struct Thinking: Encodable {
    let type: String
}

private struct DeepSeekResponse: Decodable {
    private let choices: [Choice]

    private struct Choice: Decodable {
        let message: Message
    }

    private struct Message: Decodable {
        let content: String?
    }

    static func translation(from data: Data) throws -> String {
        let response = try JSONDecoder().decode(Self.self, from: data)
        guard let content = response.choices.first?.message.content else {
            throw DeepSeekTranslationError.invalidResponse
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct DeepSeekUsageEnvelope: Decodable {
    let usage: DeepSeekTokenUsage
}
