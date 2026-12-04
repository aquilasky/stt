import Foundation

struct AliyunRealtimeTimeouts: Sendable, Equatable {
    var handshake: Duration = .seconds(6)
    var send: Duration = .seconds(8)
    var pingInterval: Duration = .seconds(12)
    var pingTimeout: Duration = .seconds(5)
}

enum AliyunRealtimeProviderError: LocalizedError, Equatable {
    case missingAPIKey
    case invalidEndpoint
    case taskNotReady
    case taskAlreadyRunning
    case handshakeFailed(region: AliyunRealtimeSettings.Region, underlying: Error)
    case authenticationFailed(statusCode: Int)
    case handshakeTimeout
    case sendTimeout
    case pingTimeout

    var errorDescription: String? {
        switch self {
        case .missingAPIKey: "未配置阿里云 API Key。"
        case .invalidEndpoint: "阿里云 Workspace ID 或区域无效。"
        case .taskNotReady: "语音识别任务尚未准备好接收音频。"
        case .taskAlreadyRunning: "语音识别任务已在运行。"
        case let .handshakeFailed(region, _):
            "阿里云 WebSocket 连接失败（\(region.displayName)）。请检查 API Key、Workspace ID 和地域是否匹配。"
        case let .authenticationFailed(statusCode):
            "阿里云语音识别鉴权失败（HTTP \(statusCode)）。请检查 API Key、Workspace ID 和地域配置。"
        case .handshakeTimeout:
            "阿里云语音识别任务握手超时。"
        case .sendTimeout:
            "阿里云语音识别音频发送超时。"
        case .pingTimeout:
            "阿里云语音识别心跳探测超时，连接已断开。"
        }
    }

    var failureReason: String? {
        guard case let .handshakeFailed(_, underlying) = self else { return nil }
        return (underlying as? URLError)?.localizedDescription
    }

    var isFatalForReconnect: Bool {
        switch self {
        case .missingAPIKey, .invalidEndpoint, .authenticationFailed:
            return true
        case let .handshakeFailed(_, underlying):
            if let urlError = underlying as? URLError,
               urlError.code == .userAuthenticationRequired || urlError.code == .userCancelledAuthentication {
                return true
            }
            return false
        case .taskNotReady, .taskAlreadyRunning, .handshakeTimeout, .sendTimeout, .pingTimeout:
            return false
        }
    }

    static func == (lhs: AliyunRealtimeProviderError, rhs: AliyunRealtimeProviderError) -> Bool {
        switch (lhs, rhs) {
        case (.missingAPIKey, .missingAPIKey),
             (.invalidEndpoint, .invalidEndpoint),
             (.taskNotReady, .taskNotReady),
             (.taskAlreadyRunning, .taskAlreadyRunning),
             (.handshakeTimeout, .handshakeTimeout),
             (.sendTimeout, .sendTimeout),
             (.pingTimeout, .pingTimeout):
            true
        case let (.authenticationFailed(leftCode), .authenticationFailed(rightCode)):
            leftCode == rightCode
        case let (.handshakeFailed(leftRegion, _), .handshakeFailed(rightRegion, _)):
            leftRegion == rightRegion
        default:
            false
        }
    }
}

protocol AliyunWebSocketTransport: Sendable {
    func connect(request: URLRequest) async throws
    func send(text: String) async throws
    func send(data: Data) async throws
    func receive() async throws -> String
    func ping() async throws
    func close() async
}

extension AliyunWebSocketTransport {
    func ping() async throws {}
}

final class URLSessionAliyunWebSocketTransport: AliyunWebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let injectedSession: URLSession?
    private var ephemeralSession: URLSession?
    private var task: URLSessionWebSocketTask?

    init() {
        self.injectedSession = nil
    }

    init(session: URLSession) {
        self.injectedSession = session
    }

    var usesDedicatedEphemeralSession: Bool {
        injectedSession == nil
    }

    func connect(request: URLRequest) async throws {
        let oldSessionToInvalidate: URLSession? = lock.withLock {
            task?.cancel(with: .normalClosure, reason: nil)
            task = nil
            let previous = ephemeralSession
            let session: URLSession
            if let injectedSession {
                session = injectedSession
            } else {
                let config = URLSessionConfiguration.ephemeral
                config.waitsForConnectivity = false
                let created = URLSession(configuration: config)
                ephemeralSession = created
                session = created
            }
            let webSocketTask = session.webSocketTask(with: request)
            task = webSocketTask
            webSocketTask.resume()
            return injectedSession == nil ? previous : nil
        }
        oldSessionToInvalidate?.invalidateAndCancel()
    }

    func send(text: String) async throws {
        guard let currentTask = lock.withLock({ task }) else {
            throw URLError(.notConnectedToInternet)
        }
        do {
            try await currentTask.send(.string(text))
        } catch {
            throw classifyTaskError(error, task: currentTask)
        }
    }

    func send(data: Data) async throws {
        guard let currentTask = lock.withLock({ task }) else {
            throw URLError(.notConnectedToInternet)
        }
        do {
            try await currentTask.send(.data(data))
        } catch {
            throw classifyTaskError(error, task: currentTask)
        }
    }

    func receive() async throws -> String {
        guard let currentTask = lock.withLock({ task }) else {
            throw URLError(.notConnectedToInternet)
        }
        do {
            switch try await currentTask.receive() {
            case let .string(text): return text
            case let .data(data): return String(decoding: data, as: UTF8.self)
            @unknown default: throw URLError(.cannotParseResponse)
            }
        } catch {
            throw classifyTaskError(error, task: currentTask)
        }
    }

    func ping() async throws {
        guard let currentTask = lock.withLock({ task }) else {
            throw URLError(.notConnectedToInternet)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            currentTask.sendPing { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    func close() async {
        let (taskToCancel, sessionToInvalidate) = lock.withLock { () -> (URLSessionWebSocketTask?, URLSession?) in
            let currentTask = task
            let currentEphemeral = ephemeralSession
            task = nil
            ephemeralSession = nil
            return (currentTask, currentEphemeral)
        }
        taskToCancel?.cancel(with: .normalClosure, reason: nil)
        sessionToInvalidate?.invalidateAndCancel()
    }

    deinit {
        let (taskToCancel, sessionToInvalidate) = lock.withLock { () -> (URLSessionWebSocketTask?, URLSession?) in
            let currentTask = task
            let currentEphemeral = ephemeralSession
            task = nil
            ephemeralSession = nil
            return (currentTask, currentEphemeral)
        }
        taskToCancel?.cancel(with: .normalClosure, reason: nil)
        sessionToInvalidate?.invalidateAndCancel()
    }

    private func classifyTaskError(_ error: Error, task: URLSessionWebSocketTask) -> Error {
        if let httpResponse = task.response as? HTTPURLResponse,
           httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
            return AliyunRealtimeProviderError.authenticationFailed(statusCode: httpResponse.statusCode)
        }
        return error
    }
}

actor AliyunRealtimeSTTProvider: SpeechRecognitionProvider {
    nonisolated let capabilities = SpeechProviderCapabilities(
        supportsPartialResults: true,
        acceptsStreamingPCM: true,
        supportsVocabulary: true,
        supportedLanguages: [.automatic, .english, .chinese]
    )

    private let settings: AliyunRealtimeSettings
    private let apiKeyLoader: @Sendable () throws -> String?
    private let transport: AliyunWebSocketTransport
    private let timeouts: AliyunRealtimeTimeouts
    private var taskID: String?
    private var isReady = false
    private var hasSentFinish = false
    private let eventChannel = TranscriptEventChannel()
    private var receiveTask: Task<Void, Never>?
    private var handshakeTimerTask: Task<Void, Never>?
    private var pingWatchdogTask: Task<Void, Never>?
    private var startTime: TimeInterval?
    private var lastResultTime: TimeInterval?
    private let usageStore: APIUsageStore?
    private let usageSessionID: UUID?
    private let usageSnapshotInterval: Duration
    private var audioUsage: AudioUsageAccumulator?
    private var usageTimer: Task<Void, Never>?

    init(
        settings: AliyunRealtimeSettings,
        apiKeyLoader: @escaping @Sendable () throws -> String?,
        transport: AliyunWebSocketTransport = URLSessionAliyunWebSocketTransport(),
        usageStore: APIUsageStore? = nil,
        sessionID: UUID? = nil,
        usageSnapshotInterval: Duration = .seconds(30),
        timeouts: AliyunRealtimeTimeouts = .init()
    ) {
        self.settings = settings
        self.apiKeyLoader = apiKeyLoader
        self.transport = transport
        self.usageStore = usageStore
        self.usageSessionID = sessionID
        self.usageSnapshotInterval = usageSnapshotInterval
        self.timeouts = timeouts
    }

    func start(configuration: SpeechConfiguration) async throws {
        guard taskID == nil else { throw AliyunRealtimeProviderError.taskAlreadyRunning }
        guard let endpoint = settings.endpoint else {
            throw AliyunRealtimeProviderError.invalidEndpoint
        }
        guard let apiKey = try apiKeyLoader(), !apiKey.isEmpty else {
            throw AliyunRealtimeProviderError.missingAPIKey
        }

        let id = UUID().uuidString.lowercased()
        var request = URLRequest(url: endpoint.url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(endpoint.workspaceID, forHTTPHeaderField: "X-DashScope-WorkSpace")
        request.setValue("LectureCaption/1.0.0", forHTTPHeaderField: "User-Agent")

        taskID = id
        if usageStore != nil {
            audioUsage = AudioUsageAccumulator(taskID: id, sessionID: usageSessionID, settings: settings)
            let interval = usageSnapshotInterval
            usageTimer = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: interval) }
                    catch { return } // Cancellation ends this task's periodic snapshots.
                    await self?.submitUsageSnapshots()
                }
            }
        }
        startTime = RecognitionDiagnostics.now
        lastResultTime = nil
        hasSentFinish = false
        isReady = false
        do {
            try await transport.connect(request: request)
            receiveTask = Task { [weak self] in
                await self?.receiveEvents(taskID: id)
            }
            let runTaskJSON = try AliyunRealtimeProtocol.runTask(
                taskID: id,
                settings: settings,
                speech: configuration
            )
            try await sendTextWithTimeout(runTaskJSON)
            startHandshakeWatchdog(taskID: id)
        } catch {
            let reportedError = userFacingError(for: error)
            receiveTask?.cancel()
            receiveTask = nil
            await reset(closeTransport: true, finishStreamWith: reportedError)
            throw reportedError
        }
    }

    func send(audio: Data) async throws {
        guard isReady else { throw AliyunRealtimeProviderError.taskNotReady }
        guard !audio.isEmpty else { return }
        let started = RecognitionDiagnostics.now
        let usage = audioUsage
        defer { RecognitionDiagnostics.shared.record(.audioSendMS, (RecognitionDiagnostics.now - started) * 1000) }
        do {
            try await sendDataWithTimeout(audio)
        } catch let timeoutError as AliyunRealtimeProviderError where timeoutError == .sendTimeout {
            receiveTask?.cancel()
            receiveTask = nil
            await reset(closeTransport: true, finishStreamWith: timeoutError)
            throw timeoutError
        }
        usage?.add(bytes: audio.count, at: .now)
        if usage?.isFinished == true, let usage {
            usage.snapshots.forEach { usageStore?.submit($0) }
        }
    }

    func flush() async throws {
        guard let taskID, !hasSentFinish else { return }
        hasSentFinish = true
        let finishJSON = try AliyunRealtimeProtocol.finishTask(taskID: taskID)
        do {
            try await sendTextWithTimeout(finishJSON)
        } catch let timeoutError as AliyunRealtimeProviderError where timeoutError == .sendTimeout {
            receiveTask?.cancel()
            receiveTask = nil
            await reset(closeTransport: true, finishStreamWith: timeoutError)
            throw timeoutError
        }
    }

    func isReadyForAudio() -> Bool {
        isReady
    }

    nonisolated func events() -> AsyncThrowingStream<TranscriptEvent, Error> {
        eventChannel.stream
    }

    func stop() async {
        handshakeTimerTask?.cancel()
        handshakeTimerTask = nil
        pingWatchdogTask?.cancel()
        pingWatchdogTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        await reset(closeTransport: true, finishStreamWith: nil)
    }

    private func startHandshakeWatchdog(taskID: String) {
        handshakeTimerTask?.cancel()
        guard !isReady, timeouts.handshake > .zero else { return }
        let timeout = timeouts.handshake
        handshakeTimerTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            await self?.handleHandshakeTimeout(taskID: taskID)
        }
    }

    private func handleHandshakeTimeout(taskID: String) async {
        guard self.taskID == taskID, !isReady else { return }
        receiveTask?.cancel()
        receiveTask = nil
        await reset(closeTransport: true, finishStreamWith: AliyunRealtimeProviderError.handshakeTimeout)
    }

    private func startPingWatchdog(taskID: String) {
        pingWatchdogTask?.cancel()
        guard timeouts.pingInterval > .zero, timeouts.pingTimeout > .zero else { return }
        let interval = timeouts.pingInterval
        let pingTimeout = timeouts.pingTimeout
        let activeTransport = transport
        pingWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard let self else { return }
                let stillActive = await self.isActiveTask(taskID)
                guard stillActive else { return }

                let pingSucceeded: Bool = await withTaskGroup(of: Bool.self) { group in
                    group.addTask {
                        do {
                            try await activeTransport.ping()
                            return true
                        } catch {
                            return false
                        }
                    }
                    group.addTask {
                        do {
                            try await Task.sleep(for: pingTimeout)
                            return false
                        } catch {
                            return true
                        }
                    }
                    let first = await group.next() ?? false
                    if !first {
                        await activeTransport.close()
                    }
                    group.cancelAll()
                    return first
                }

                guard !Task.isCancelled else { return }
                if !pingSucceeded {
                    await self.handlePingTimeout(taskID: taskID)
                    return
                }
            }
        }
    }

    private func isActiveTask(_ id: String) -> Bool {
        taskID == id && isReady
    }

    private func handlePingTimeout(taskID: String) async {
        guard self.taskID == taskID else { return }
        receiveTask?.cancel()
        receiveTask = nil
        await reset(closeTransport: true, finishStreamWith: AliyunRealtimeProviderError.pingTimeout)
    }

    private func sendTextWithTimeout(_ text: String) async throws {
        let activeTransport = transport
        let timeout = timeouts.send
        guard timeout > .zero else {
            try await activeTransport.send(text: text)
            return
        }
        try await runWithTimeout(timeout: timeout, onTimeout: {
            await activeTransport.close()
        }, timeoutError: AliyunRealtimeProviderError.sendTimeout) {
            try await activeTransport.send(text: text)
        }
    }

    private func sendDataWithTimeout(_ data: Data) async throws {
        let activeTransport = transport
        let timeout = timeouts.send
        guard timeout > .zero else {
            try await activeTransport.send(data: data)
            return
        }
        try await runWithTimeout(timeout: timeout, onTimeout: {
            await activeTransport.close()
        }, timeoutError: AliyunRealtimeProviderError.sendTimeout) {
            try await activeTransport.send(data: data)
        }
    }

    private func runWithTimeout(
        timeout: Duration,
        onTimeout: @escaping @Sendable () async -> Void,
        timeoutError: Error,
        operation: @escaping @Sendable () async throws -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await operation()
                return true
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return false
            }
            guard let completedNormally = try await group.next() else {
                group.cancelAll()
                return
            }
            if !completedNormally {
                await onTimeout()
                group.cancelAll()
                throw timeoutError
            }
            group.cancelAll()
        }
    }

    private func receiveEvents(taskID: String) async {
        do {
            while !Task.isCancelled {
                let text = try await transport.receive()
                let received = RecognitionDiagnostics.now
                let events = try AliyunRealtimeProtocol.parseServerEvents(text, expectedTaskID: taskID)
                guard !events.isEmpty else {
                    continue
                }
                RecognitionDiagnostics.shared.record(.asrDecodeMS, (RecognitionDiagnostics.now - received) * 1000)
                let hasTranscriptEvent = events.contains { event in
                    switch event {
                    case .partial, .final: true
                    default: false
                    }
                }
                if hasTranscriptEvent {
                    if let previous = lastResultTime ?? startTime {
                        RecognitionDiagnostics.shared.record(.asrEventGapMS, (received - previous) * 1000)
                    }
                    lastResultTime = received
                }
                var terminalEvent: TranscriptEvent?
                for event in events {
                    if case .ready = event {
                        if let startTime { RecognitionDiagnostics.shared.record(.taskReadyMS, (received - startTime) * 1000) }
                        isReady = true
                        handshakeTimerTask?.cancel()
                        handshakeTimerTask = nil
                        startPingWatchdog(taskID: taskID)
                    }
                    eventChannel.yield(event)
                    switch event {
                    case .finished, .failed:
                        terminalEvent = event
                    default:
                        break
                    }
                }
                if RecognitionDiagnostics.shared.isEnabled {
                    Task { @MainActor in
                        RecognitionDiagnostics.shared.record(.mainActorSchedulingMS, (RecognitionDiagnostics.now - received) * 1000)
                    }
                }
                switch terminalEvent {
                case .finished:
                    await reset(closeTransport: true, finishStreamWith: nil)
                    return
                case let .failed(code, message):
                    await reset(
                        closeTransport: true,
                        finishStreamWith: AliyunServerError(code: code, message: message)
                    )
                    return
                default:
                    break
                }
            }
        } catch is CancellationError {
            return
        } catch {
            await reset(
                closeTransport: true,
                finishStreamWith: userFacingError(for: error)
            )
        }
    }

    private func userFacingError(for error: Error) -> Error {
        guard let urlError = error as? URLError,
              [
                  URLError.Code.badServerResponse,
                  .networkConnectionLost,
                  .notConnectedToInternet,
                  .cannotConnectToHost,
                  .cannotFindHost,
                  .dnsLookupFailed,
                  .timedOut
              ].contains(urlError.code) else {
            return error
        }
        return AliyunRealtimeProviderError.handshakeFailed(
            region: settings.region,
            underlying: urlError
        )
    }

    private func reset(closeTransport: Bool, finishStreamWith error: Error?) async {
        handshakeTimerTask?.cancel()
        handshakeTimerTask = nil
        pingWatchdogTask?.cancel()
        pingWatchdogTask = nil
        usageTimer?.cancel()
        usageTimer = nil
        audioUsage?.isFinished = true
        submitUsageSnapshots()
        audioUsage = nil
        isReady = false
        taskID = nil
        hasSentFinish = false
        if closeTransport {
            await transport.close()
        }
        if let error {
            eventChannel.finish(throwing: error)
        } else {
            eventChannel.finish()
        }
    }

    private func submitUsageSnapshots() {
        audioUsage?.snapshots.forEach { usageStore?.submit($0) }
    }
}

struct AliyunServerError: LocalizedError, Equatable, Sendable {
    let code: String
    let message: String

    var errorDescription: String? {
        "阿里云语音识别任务失败。请检查网络、模型与凭据配置。"
    }

    var isFatalForReconnect: Bool {
        let combined = "\(code) \(message)".lowercased()
        let fatalMarkers = [
            "invalidapikey", "invalid_api_key", "authentication_error", "unauthorized",
            "accessdenied", "permission_denied", "forbidden", "workspacemismatch", "workspace_mismatch",
            "invalidparameter", "invalid_parameter", "invalid_value", "unknown_parameter",
            "missing_required_parameter", "unsupported_parameter", "invalid_request_error",
            "modelnotfound", "model_not_found", "invalidmodel", "modeloffline", "model_offline",
            "arrearage", "quotaexhausted", "quota_exhausted", "quotaexceeded", "quota_exceeded",
            "allocationquota", "insufficient_quota", "insufficientbalance", "billing_hard_limit"
        ]
        return fatalMarkers.contains { combined.contains($0) }
    }
}

private final class TranscriptEventChannel: @unchecked Sendable {
    let stream: AsyncThrowingStream<TranscriptEvent, Error>
    private let continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation

    init() {
        var capturedContinuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation?
        stream = AsyncThrowingStream { continuation in
            capturedContinuation = continuation
        }
        continuation = capturedContinuation!
    }

    func yield(_ event: TranscriptEvent) {
        continuation.yield(event)
    }

    func finish(throwing error: Error? = nil) {
        continuation.finish(throwing: error)
    }
}
