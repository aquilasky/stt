#if DEBUG
@preconcurrency import AVFoundation
import Foundation

enum DebugFixtureError: LocalizedError, Sendable {
    case audioFileNotFound(String)
    case audioFileOpenFailed(path: String, reason: String)
    case emptyAudioFile(String)
    case invalidAudioSpeed(String)
    case invalidTrailingSilence(String)
    case fixtureScriptNotFound(String)
    case invalidFixtureScript(path: String, reason: String)
    case invalidRunTask(String)
    case unexpectedWebSocketAction(String)

    var errorDescription: String? {
        switch self {
        case let .audioFileNotFound(path):
            "调试音频文件不存在：\(path)"
        case let .audioFileOpenFailed(path, reason):
            "无法读取调试音频文件：\(path)（\(reason)）"
        case let .emptyAudioFile(path):
            "调试音频文件不包含可读取的音频帧：\(path)"
        case let .invalidAudioSpeed(value):
            "无效的调试音频倍速（LECTURE_CAPTION_DEBUG_AUDIO_SPEED）：\(value)"
        case let .invalidTrailingSilence(value):
            "无效的调试尾部静音时长（LECTURE_CAPTION_DEBUG_TRAILING_SILENCE_SEC）：\(value)"
        case let .fixtureScriptNotFound(path):
            "调试回放脚本不存在：\(path)"
        case let .invalidFixtureScript(path, reason):
            "调试回放脚本格式无效：\(path)（\(reason)）"
        case let .invalidRunTask(reason):
            "run-task 协议校验失败：\(reason)"
        case let .unexpectedWebSocketAction(action):
            "收到未预期的 WebSocket 动作：\(action)"
        }
    }
}

struct DebugFixtureScript: Codable, Sendable {
    var workspaceID: String?
    var asr: ASRScript?
    var translation: TranslationScript?

    struct ASRScript: Codable, Sendable {
        var events: [ASREvent]?
        var reconnectEvents: [ASREvent]?
        var finishEvents: [ASREvent]?
        var finishDelayMS: Int?
        var failure: ASRFailure?
        var dropAfterAudioBytes: Int?
        var stallHandshakeAttempts: Int?
        var sendDelayMS: Int?
        var failPingOnAttempt: Int?
        var handshakeTimeoutMS: Int?
        var sendTimeoutMS: Int?
        var pingIntervalMS: Int?
        var pingTimeoutMS: Int?
    }

    struct ASREvent: Codable, Sendable {
        var afterAudioBytes: Int?
        var delayMS: Int?
        var rawJSON: String?
        var sentenceID: Int?
        var text: String?
        var stashText: String?
        var beginTimeMS: Int?
        var endTimeMS: Int?
        var sentenceEnd: Bool?
        var heartbeat: Bool?
    }

    struct ASRFailure: Codable, Sendable {
        var afterAudioBytes: Int?
        var delayMS: Int?
        var onFinish: Bool?
        var code: String
        var message: String
    }

    struct TranslationScript: Codable, Sendable {
        var enabled: Bool?
        var rules: [TranslationRule]?
        var fallbackPrefix: String?
        var defaultDelayMS: Int?
        var defaultChunkDelayMS: Int?
        var defaultStatusCode: Int?
        var defaultUsage: DeepSeekTokenUsage?
    }

    struct TranslationRule: Codable, Sendable {
        var matchContains: String
        var translatedText: String?
        var streamChunks: [String]?
        var chunkDelayMS: Int?
        var statusCode: Int?
        var delayMS: Int?
        var usage: DeepSeekTokenUsage?
    }
}

enum DebugFixtureHarness {
    static let storageDirKey = "LECTURE_CAPTION_DEBUG_STORAGE_DIR"
    static let defaultsSuiteKey = "LECTURE_CAPTION_DEBUG_DEFAULTS_SUITE"
    static let audioFileKey = "LECTURE_CAPTION_DEBUG_AUDIO_FILE"
    static let audioSpeedKey = "LECTURE_CAPTION_DEBUG_AUDIO_SPEED"
    static let trailingSilenceKey = "LECTURE_CAPTION_DEBUG_TRAILING_SILENCE_SEC"
    static let fixtureScriptKey = "LECTURE_CAPTION_DEBUG_FIXTURE_SCRIPT"

    @TaskLocal private static var taskEnvironmentOverride: [String: String]?

    @MainActor
    static func withEnvironment<T: Sendable>(
        _ values: [String: String],
        operation: @MainActor () async throws -> T
    ) async rethrows -> T {
        try await $taskEnvironmentOverride.withValue(values) {
            try await operation()
        }
    }

    static func withEnvironment<T>(
        _ values: [String: String],
        operation: () throws -> T
    ) rethrows -> T {
        try $taskEnvironmentOverride.withValue(values, operation: operation)
    }

    static func environmentValue(for key: String) -> String? {
        let environment = taskEnvironmentOverride ?? ProcessInfo.processInfo.environment
        guard let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    static var storageDirectoryOverride: URL? {
        guard let path = environmentValue(for: storageDirKey) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static var isolatedDefaults: UserDefaults? {
        guard let suite = environmentValue(for: defaultsSuiteKey) else { return nil }
        return UserDefaults(suiteName: suite)
    }

    static var defaultUserDefaults: UserDefaults {
        isolatedDefaults ?? .standard
    }

    static var defaultWorkspaceID: String {
        guard let path = environmentValue(for: fixtureScriptKey) else { return "" }
        if case let .success(script) = loadFixtureScript(from: path),
           let configured = script.workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty {
            return configured
        }
        return "fixture-workspace"
    }

    static var isFixtureTranslationEnabled: Bool? {
        guard let path = environmentValue(for: fixtureScriptKey) else { return nil }
        if case let .success(script) = loadFixtureScript(from: path),
           script.translation?.enabled == false {
            return false
        }
        return true
    }

    static func makeFileAudioCapture() throws -> FileAudioCapture? {
        guard let audioPath = environmentValue(for: audioFileKey) else { return nil }

        let speed: Double
        if let rawSpeed = environmentValue(for: audioSpeedKey) {
            guard let parsed = Double(rawSpeed), parsed.isFinite, parsed > 0 else {
                throw DebugFixtureError.invalidAudioSpeed(rawSpeed)
            }
            speed = parsed
        } else {
            speed = 1.0
        }

        let trailingSilence: Double
        if let rawSilence = environmentValue(for: trailingSilenceKey) {
            guard let parsed = Double(rawSilence), parsed.isFinite, parsed >= 0 else {
                throw DebugFixtureError.invalidTrailingSilence(rawSilence)
            }
            trailingSilence = parsed
        } else {
            trailingSilence = 0.0
        }

        return FileAudioCapture(
            fileURL: URL(fileURLWithPath: audioPath),
            speed: speed,
            trailingSilenceSeconds: trailingSilence
        )
    }

    private static let fixtureAttemptLock = NSLock()
    private nonisolated(unsafe) static var fixtureAttemptsBySession: [UUID: Int] = [:]

    private static func nextFixtureAttempt(for sessionID: UUID?) -> Int {
        guard let sessionID else { return 1 }
        return fixtureAttemptLock.withLock {
            let next = (fixtureAttemptsBySession[sessionID] ?? 0) + 1
            fixtureAttemptsBySession[sessionID] = next
            return next
        }
    }

    static func makeAliyunProvider(
        settings: AliyunRealtimeSettings,
        usageStore: APIUsageStore?,
        sessionID: UUID?
    ) -> AliyunRealtimeSTTProvider? {
        guard let scriptPath = environmentValue(for: fixtureScriptKey) else { return nil }
        let scriptResult = loadFixtureScript(from: scriptPath)
        let attempt = nextFixtureAttempt(for: sessionID)
        let transport = FixtureAliyunWebSocketTransport(scriptResult: scriptResult, connectionAttempt: attempt)
        var timeouts = AliyunRealtimeTimeouts()
        if case let .success(script) = scriptResult, let asr = script.asr {
            if let ms = asr.handshakeTimeoutMS, ms > 0 { timeouts.handshake = .milliseconds(ms) }
            if let ms = asr.sendTimeoutMS, ms > 0 { timeouts.send = .milliseconds(ms) }
            if let ms = asr.pingIntervalMS, ms > 0 { timeouts.pingInterval = .milliseconds(ms) }
            if let ms = asr.pingTimeoutMS, ms > 0 { timeouts.pingTimeout = .milliseconds(ms) }
        }
        return AliyunRealtimeSTTProvider(
            settings: settings,
            apiKeyLoader: { "fixture-dashscope-key" },
            transport: transport,
            usageStore: usageStore,
            sessionID: sessionID,
            timeouts: timeouts
        )
    }

    static func makeDeepSeekProvider(
        settings: DeepSeekTranslationSettings
    ) -> DeepSeekTranslationProvider? {
        guard let scriptPath = environmentValue(for: fixtureScriptKey) else { return nil }
        let scriptResult = loadFixtureScript(from: scriptPath)
        let transport = FixtureDeepSeekHTTPTransport(scriptResult: scriptResult)
        return DeepSeekTranslationProvider(
            settings: settings,
            apiKeyLoader: { "fixture-deepseek-key" },
            transport: transport
        )
    }

    static func loadFixtureScript(from path: String) -> Result<DebugFixtureScript, Error> {
        guard FileManager.default.fileExists(atPath: path) else {
            return .failure(DebugFixtureError.fixtureScriptNotFound(path))
        }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let script = try JSONDecoder().decode(DebugFixtureScript.self, from: data)
            return .success(script)
        } catch {
            return .failure(DebugFixtureError.invalidFixtureScript(path: path, reason: error.localizedDescription))
        }
    }
}

final class FileAudioCapture: AudioCaptureService, @unchecked Sendable {
    private let fileURL: URL
    private let speed: Double
    private let trailingSilenceSeconds: Double
    private let lock = NSLock()
    private var playbackTask: Task<Void, Never>?
    private var running = false

    var isRunning: Bool {
        lock.withLock { running }
    }

    init(fileURL: URL, speed: Double = 1.0, trailingSilenceSeconds: Double = 0.0) {
        self.fileURL = fileURL
        self.speed = speed
        self.trailingSilenceSeconds = trailingSilenceSeconds
    }

    func start(
        shouldContinue: @escaping @Sendable () -> Bool,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) async throws {
        guard shouldContinue() else {
            throw AudioCaptureError.startCancelled
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw DebugFixtureError.audioFileNotFound(fileURL.path)
        }

        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: fileURL)
        } catch {
            throw DebugFixtureError.audioFileOpenFailed(path: fileURL.path, reason: error.localizedDescription)
        }

        let format = audioFile.processingFormat
        guard format.sampleRate > 0, format.channelCount > 0, audioFile.length > 0 else {
            throw DebugFixtureError.emptyAudioFile(fileURL.path)
        }

        let chunkFrames = AVAudioFrameCount(max(1, Int((format.sampleRate * 0.02).rounded())))
        guard AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) != nil else {
            throw DebugFixtureError.audioFileOpenFailed(path: fileURL.path, reason: "无法分配音频缓冲。")
        }

        stop()

        let fileBox = SendableAudioFileBox(audioFile)
        let formatBox = SendableAudioFormatBox(format)
        let totalFileFrames = audioFile.length
        let trailingFrames = Int64((trailingSilenceSeconds * format.sampleRate).rounded())
        let playbackSpeed = speed

        lock.withLock {
            running = true
            playbackTask = Task(priority: .userInitiated) { [weak self] in
                defer { self?.markStopped() }
                var emittedFrames: Int64 = 0
                let sampleRate = formatBox.format.sampleRate

                while !Task.isCancelled, shouldContinue(), self?.isRunning == true,
                      fileBox.file.framePosition < totalFileFrames {
                    let remaining = totalFileFrames - fileBox.file.framePosition
                    let framesToRead = AVAudioFrameCount(min(Int64(chunkFrames), remaining))
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: formatBox.format, frameCapacity: framesToRead) else {
                        break
                    }
                    do {
                        try fileBox.file.read(into: buffer, frameCount: framesToRead)
                    } catch {
                        break
                    }
                    guard buffer.frameLength > 0 else { break }

                    let audioTime = AVAudioTime(sampleTime: emittedFrames, atRate: sampleRate)
                    onBuffer(buffer, audioTime)
                    emittedFrames += Int64(buffer.frameLength)

                    let sleepSeconds = Double(buffer.frameLength) / sampleRate / playbackSpeed
                    if sleepSeconds > 0 {
                        do {
                            try await Task.sleep(for: .nanoseconds(Int64((sleepSeconds * 1_000_000_000).rounded())))
                        } catch {
                            return
                        }
                    }
                }

                var remainingSilence = trailingFrames
                while !Task.isCancelled, shouldContinue(), self?.isRunning == true, remainingSilence > 0 {
                    let framesToEmit = AVAudioFrameCount(min(Int64(chunkFrames), remainingSilence))
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: formatBox.format, frameCapacity: framesToEmit) else {
                        break
                    }
                    buffer.frameLength = framesToEmit
                    Self.zeroBuffer(buffer)

                    let audioTime = AVAudioTime(sampleTime: emittedFrames, atRate: sampleRate)
                    onBuffer(buffer, audioTime)
                    emittedFrames += Int64(framesToEmit)
                    remainingSilence -= Int64(framesToEmit)

                    let sleepSeconds = Double(framesToEmit) / sampleRate / playbackSpeed
                    if sleepSeconds > 0 {
                        do {
                            try await Task.sleep(for: .nanoseconds(Int64((sleepSeconds * 1_000_000_000).rounded())))
                        } catch {
                            return
                        }
                    }
                }
            }
        }

        guard shouldContinue() else {
            stop()
            throw AudioCaptureError.startCancelled
        }
    }

    func stop() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            running = false
            defer { playbackTask = nil }
            return playbackTask
        }
        task?.cancel()
    }

    private func markStopped() {
        lock.withLock {
            running = false
        }
    }

    private static func zeroBuffer(_ buffer: AVAudioPCMBuffer) {
        let bufferList = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        for audioBuffer in bufferList {
            guard let data = audioBuffer.mData, audioBuffer.mDataByteSize > 0 else { continue }
            memset(data, 0, Int(audioBuffer.mDataByteSize))
        }
    }

    deinit {
        stop()
    }
}

actor FixtureAliyunWebSocketTransport: AliyunWebSocketTransport {
    private let scriptResult: Result<DebugFixtureScript, Error>
    private let connectionAttempt: Int
    private var script: DebugFixtureScript?
    private var isConnected = false
    private var isClosed = false
    private var activeTaskID: String?
    private var totalAudioBytes = 0
    private var nextEventIndex = 0
    private var finishRequested = false
    private var hasScheduledTermination = false
    private var queuedMessages: [String] = []
    private var receiveWaiter: CheckedContinuation<String, Error>?
    private var scheduledEmissionTasks: [Task<Void, Never>] = []

    init(scriptResult: Result<DebugFixtureScript, Error>, connectionAttempt: Int = 1) {
        self.scriptResult = scriptResult
        self.connectionAttempt = max(1, connectionAttempt)
    }

    func connect(request: URLRequest) async throws {
        let loadedScript = try scriptResult.get()
        guard let authorization = request.value(forHTTPHeaderField: "Authorization"),
              authorization.hasPrefix("Bearer "),
              authorization.count > "Bearer ".count else {
            throw AliyunRealtimeProviderError.missingAPIKey
        }
        script = loadedScript
        isConnected = true
        isClosed = false
    }

    func send(text: String) async throws {
        guard isConnected, !isClosed else { throw URLError(.notConnectedToInternet) }
        let message: ClientTaskMessage
        do {
            message = try JSONDecoder().decode(ClientTaskMessage.self, from: Data(text.utf8))
        } catch {
            throw DebugFixtureError.invalidRunTask("JSON 解析失败：\(error.localizedDescription)")
        }

        switch message.header.action {
        case "run-task":
            let taskID = message.header.taskID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !taskID.isEmpty else {
                throw DebugFixtureError.invalidRunTask("缺少 task_id。")
            }
            guard message.payload?.task == "asr",
                  message.payload?.parameters?.format == "pcm",
                  let sampleRate = message.payload?.parameters?.sampleRate,
                  sampleRate > 0 else {
                throw DebugFixtureError.invalidRunTask("缺少有效的 ASR PCM 参数。")
            }
            activeTaskID = taskID
            let stallAttempts = script?.asr?.stallHandshakeAttempts ?? 0
            if connectionAttempt > stallAttempts {
                enqueue(Self.lifecycleEventJSON(event: "task-started", taskID: taskID))
                scheduleEligibleEvents()
            }

        case "finish-task":
            guard let taskID = activeTaskID, message.header.taskID == taskID else {
                throw DebugFixtureError.invalidRunTask("finish-task 的 task_id 与当前任务不匹配。")
            }
            guard !finishRequested else { return }
            finishRequested = true
            scheduleFinishSequence(taskID: taskID)

        default:
            throw DebugFixtureError.unexpectedWebSocketAction(message.header.action)
        }
    }

    func send(data: Data) async throws {
        guard isConnected, !isClosed else { throw URLError(.notConnectedToInternet) }
        if let delayMS = script?.asr?.sendDelayMS, delayMS > 0 {
            try await Task.sleep(for: .milliseconds(delayMS))
        }
        guard isConnected, !isClosed else { throw URLError(.notConnectedToInternet) }
        totalAudioBytes += data.count
        if connectionAttempt == 1,
           let dropAfter = script?.asr?.dropAfterAudioBytes,
           totalAudioBytes >= dropAfter {
            simulateUnexpectedDrop()
            throw URLError(.networkConnectionLost)
        }
        scheduleEligibleEvents()
    }

    func ping() async throws {
        guard isConnected, !isClosed else { throw URLError(.notConnectedToInternet) }
        if script?.asr?.failPingOnAttempt == connectionAttempt {
            simulateUnexpectedDrop()
            throw URLError(.timedOut)
        }
    }

    func receive() async throws -> String {
        if !queuedMessages.isEmpty {
            return queuedMessages.removeFirst()
        }
        if isClosed {
            throw CancellationError()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if !queuedMessages.isEmpty {
                    continuation.resume(returning: queuedMessages.removeFirst())
                } else if isClosed || Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    receiveWaiter = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelReceiveWaiter() }
        }
    }

    func close() async {
        isClosed = true
        isConnected = false
        for task in scheduledEmissionTasks {
            task.cancel()
        }
        scheduledEmissionTasks.removeAll()
        cancelReceiveWaiter()
    }

    private var activeScriptEvents: [DebugFixtureScript.ASREvent] {
        if connectionAttempt >= 2, let reconnectEvents = script?.asr?.reconnectEvents {
            return reconnectEvents
        }
        return script?.asr?.events ?? []
    }

    private func simulateUnexpectedDrop() {
        isClosed = true
        isConnected = false
        for task in scheduledEmissionTasks {
            task.cancel()
        }
        scheduledEmissionTasks.removeAll()
        if let waiter = receiveWaiter {
            receiveWaiter = nil
            waiter.resume(throwing: URLError(.networkConnectionLost))
        }
    }

    private func scheduleEligibleEvents() {
        guard let taskID = activeTaskID,
              !hasScheduledTermination,
              !finishRequested else {
            return
        }

        let events = activeScriptEvents
        while nextEventIndex < events.count {
            let event = events[nextEventIndex]
            let threshold = event.afterAudioBytes ?? 1
            guard totalAudioBytes >= threshold else { break }
            nextEventIndex += 1
            let message = Self.eventJSON(for: event, taskID: taskID)
            scheduleEmission(message: message, delayMS: event.delayMS ?? 0)
        }

        if let failure = script?.asr?.failure,
           failure.onFinish != true {
            let threshold = failure.afterAudioBytes ?? 1
            if totalAudioBytes >= threshold {
                hasScheduledTermination = true
                let message = Self.failureEventJSON(
                    taskID: taskID,
                    code: failure.code,
                    message: failure.message
                )
                scheduleEmission(message: message, delayMS: failure.delayMS ?? 0)
            }
        }
    }

    private func scheduleFinishSequence(taskID: String) {
        guard !hasScheduledTermination else { return }
        hasScheduledTermination = true

        let events = activeScriptEvents
        let remainingEvents = nextEventIndex < events.count ? Array(events[nextEventIndex...]) : []
        nextEventIndex = events.count
        let finishEvents = script?.asr?.finishEvents ?? []
        let finishDelayMS = script?.asr?.finishDelayMS ?? 0
        let failure = script?.asr?.failure

        let previousTask = scheduledEmissionTasks.last
        let task = Task {
            await previousTask?.value
            guard !Task.isCancelled else { return }

            for event in remainingEvents + finishEvents {
                if let delayMS = event.delayMS, delayMS > 0 {
                    do { try await Task.sleep(for: .milliseconds(delayMS)) }
                    catch { return }
                }
                self.enqueueIfOpen(Self.eventJSON(for: event, taskID: taskID))
            }

            if let failure {
                if let delayMS = failure.delayMS, delayMS > 0 {
                    do { try await Task.sleep(for: .milliseconds(delayMS)) }
                    catch { return }
                }
                self.enqueueIfOpen(Self.failureEventJSON(
                    taskID: taskID,
                    code: failure.code,
                    message: failure.message
                ))
            } else {
                if finishDelayMS > 0 {
                    do { try await Task.sleep(for: .milliseconds(finishDelayMS)) }
                    catch { return }
                }
                self.enqueueIfOpen(Self.lifecycleEventJSON(event: "task-finished", taskID: taskID))
            }
        }
        scheduledEmissionTasks.append(task)
    }

    private func scheduleEmission(message: String, delayMS: Int) {
        if delayMS <= 0 && scheduledEmissionTasks.isEmpty {
            enqueue(message)
            return
        }
        let previousTask = scheduledEmissionTasks.last
        let task = Task {
            await previousTask?.value
            guard !Task.isCancelled else { return }
            if delayMS > 0 {
                do { try await Task.sleep(for: .milliseconds(delayMS)) }
                catch { return }
            }
            self.enqueueIfOpen(message)
        }
        scheduledEmissionTasks.append(task)
    }

    private func enqueueIfOpen(_ message: String) {
        guard !isClosed else { return }
        enqueue(message)
    }

    private func enqueue(_ message: String) {
        if let waiter = receiveWaiter {
            receiveWaiter = nil
            waiter.resume(returning: message)
        } else {
            queuedMessages.append(message)
        }
    }

    private func cancelReceiveWaiter() {
        if let waiter = receiveWaiter {
            receiveWaiter = nil
            waiter.resume(throwing: CancellationError())
        }
    }

    private static func eventJSON(for event: DebugFixtureScript.ASREvent, taskID: String) -> String {
        if let rawJSON = event.rawJSON {
            return rawJSON.replacingOccurrences(of: "{{TASK_ID}}", with: taskID)
        }
        let envelope = GeneratedResultEnvelope(
            header: .init(taskID: taskID),
            payload: .init(output: .init(sentence: .init(
                sentenceID: event.sentenceID,
                text: event.text,
                stash: event.stashText.map { .init(text: $0) },
                beginTime: event.beginTimeMS,
                endTime: event.endTimeMS,
                sentenceEnd: event.sentenceEnd,
                heartbeat: event.heartbeat
            )))
        )
        return encodeJSON(envelope)
    }

    private static func lifecycleEventJSON(event: String, taskID: String) -> String {
        encodeJSON(LifecycleEnvelope(header: .init(taskID: taskID, event: event, errorCode: nil, errorMessage: nil)))
    }

    private static func failureEventJSON(taskID: String, code: String, message: String) -> String {
        encodeJSON(LifecycleEnvelope(header: .init(taskID: taskID, event: "task-failed", errorCode: code, errorMessage: message)))
    }

    private static func encodeJSON<T: Encodable>(_ value: T) -> String {
        let data = (try? JSONEncoder().encode(value)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    private struct ClientTaskMessage: Decodable {
        let header: Header
        let payload: Payload?

        struct Header: Decodable {
            let action: String
            let taskID: String

            enum CodingKeys: String, CodingKey {
                case action
                case taskID = "task_id"
            }
        }

        struct Payload: Decodable {
            let task: String?
            let parameters: Parameters?
        }

        struct Parameters: Decodable {
            let format: String?
            let sampleRate: Int?

            enum CodingKeys: String, CodingKey {
                case format
                case sampleRate = "sample_rate"
            }
        }
    }

    private struct LifecycleEnvelope: Encodable {
        let header: Header

        struct Header: Encodable {
            let taskID: String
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
    }

    private struct GeneratedResultEnvelope: Encodable {
        let header: Header
        let payload: Payload

        struct Header: Encodable {
            let taskID: String
            let event = "result-generated"

            enum CodingKeys: String, CodingKey {
                case taskID = "task_id"
                case event
            }
        }

        struct Payload: Encodable {
            let output: Output
        }

        struct Output: Encodable {
            let sentence: Sentence
        }

        struct Sentence: Encodable {
            struct Stash: Encodable {
                let text: String
            }

            let sentenceID: Int?
            let text: String?
            let stash: Stash?
            let beginTime: Int?
            let endTime: Int?
            let sentenceEnd: Bool?
            let heartbeat: Bool?

            enum CodingKeys: String, CodingKey {
                case sentenceID = "sentence_id"
                case text
                case stash
                case beginTime = "begin_time"
                case endTime = "end_time"
                case sentenceEnd = "sentence_end"
                case heartbeat
            }
        }
    }
}

struct FixtureDeepSeekHTTPTransport: DeepSeekHTTPTransport {
    private let scriptResult: Result<DebugFixtureScript, Error>

    init(scriptResult: Result<DebugFixtureScript, Error>) {
        self.scriptResult = scriptResult
    }

    func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let script = try scriptResult.get()
        let sourceText = extractSourceText(from: request.httpBody)
        let config = script.translation
        let matchedRule = config?.rules?.first { rule in
            !rule.matchContains.isEmpty && sourceText.localizedCaseInsensitiveContains(rule.matchContains)
        }

        let delayMS = matchedRule?.delayMS ?? config?.defaultDelayMS ?? 0
        if delayMS > 0 {
            try await Task.sleep(for: .milliseconds(delayMS))
        }
        try Task.checkCancellation()

        let statusCode = matchedRule?.statusCode ?? config?.defaultStatusCode ?? 200
        let url = request.url ?? DeepSeekTranslationSettings().endpoint
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!

        guard (200...299).contains(statusCode) else {
            let errorPayload = Data("{\"error\":{\"message\":\"Fixture HTTP \(statusCode)\"}}".utf8)
            return (errorPayload, response)
        }

        let prefix = config?.fallbackPrefix ?? "[译]"
        let translatedText = matchedRule?.translatedText ?? "\(prefix) \(sourceText)"
        let usage = matchedRule?.usage ?? config?.defaultUsage ?? DeepSeekTokenUsage(
            promptTokens: 42,
            cacheHitTokens: 16,
            cacheMissTokens: 26,
            completionTokens: 18,
            totalTokens: 60
        )

        let payload = ChatCompletionResponse(
            choices: [.init(message: .init(content: translatedText))],
            usage: usage
        )
        let data = try JSONEncoder().encode(payload)
        return (data, response)
    }

    func stream(_ request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        let script = try scriptResult.get()
        let sourceText = extractSourceText(from: request.httpBody)
        let config = script.translation
        let matchedRule = config?.rules?.first { rule in
            !rule.matchContains.isEmpty && sourceText.localizedCaseInsensitiveContains(rule.matchContains)
        }

        let delayMS = matchedRule?.delayMS ?? config?.defaultDelayMS ?? 0
        if delayMS > 0 {
            try await Task.sleep(for: .milliseconds(delayMS))
        }
        try Task.checkCancellation()

        let statusCode = matchedRule?.statusCode ?? config?.defaultStatusCode ?? 200
        let url = request.url ?? DeepSeekTranslationSettings().endpoint
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!

        guard (200...299).contains(statusCode) else {
            let emptyStream = AsyncThrowingStream<String, Error> { continuation in
                continuation.finish()
            }
            return (emptyStream, response)
        }

        let prefix = config?.fallbackPrefix ?? "[译]"
        let translatedText = matchedRule?.translatedText ?? "\(prefix) \(sourceText)"
        let chunks: [String]
        if let configuredChunks = matchedRule?.streamChunks, !configuredChunks.isEmpty {
            chunks = configuredChunks
        } else {
            chunks = Self.defaultStreamChunks(for: translatedText)
        }
        let chunkDelayMS = matchedRule?.chunkDelayMS ?? config?.defaultChunkDelayMS ?? 0
        let usage = matchedRule?.usage ?? config?.defaultUsage ?? DeepSeekTokenUsage(
            promptTokens: 42,
            cacheHitTokens: 16,
            cacheMissTokens: 26,
            completionTokens: 18,
            totalTokens: 60
        )

        let stream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                let encoder = JSONEncoder()
                for (index, chunk) in chunks.enumerated() {
                    if chunkDelayMS > 0 && index > 0 {
                        do {
                            try await Task.sleep(for: .milliseconds(chunkDelayMS))
                        } catch {
                            continuation.finish(throwing: CancellationError())
                            return
                        }
                    }
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    let payload = StreamDeltaResponse(
                        choices: [.init(delta: .init(content: chunk))],
                        usage: nil
                    )
                    if let data = try? encoder.encode(payload) {
                        continuation.yield("data: \(String(decoding: data, as: UTF8.self))")
                    }
                }
                if Task.isCancelled {
                    continuation.finish(throwing: CancellationError())
                    return
                }
                let usagePayload = StreamDeltaResponse(choices: [], usage: usage)
                if let data = try? encoder.encode(usagePayload) {
                    continuation.yield("data: \(String(decoding: data, as: UTF8.self))")
                }
                continuation.yield("data: [DONE]")
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
        return (stream, response)
    }

    private static func defaultStreamChunks(for text: String) -> [String] {
        guard text.count > 4 else { return [text] }
        let chunkSize = max(2, (text.count + 2) / 3)
        var chunks: [String] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: chunkSize, limitedBy: text.endIndex) ?? text.endIndex
            chunks.append(String(text[index..<next]))
            index = next
        }
        return chunks
    }

    private struct StreamDeltaResponse: Encodable {
        let choices: [Choice]
        let usage: DeepSeekTokenUsage?

        struct Choice: Encodable {
            let delta: Delta
        }

        struct Delta: Encodable {
            let content: String
        }
    }

    private func extractSourceText(from body: Data?) -> String {
        guard let body,
              let decoded = try? JSONDecoder().decode(ChatCompletionRequest.self, from: body),
              let content = decoded.messages.last?.content else {
            return ""
        }
        let marker = "当前原文："
        if content.hasPrefix(marker) {
            return String(content.dropFirst(marker.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct ChatCompletionRequest: Decodable {
        let messages: [Message]

        struct Message: Decodable {
            let role: String
            let content: String
        }
    }

    private struct ChatCompletionResponse: Encodable {
        let choices: [Choice]
        let usage: DeepSeekTokenUsage

        struct Choice: Encodable {
            let message: Message
        }

        struct Message: Encodable {
            let content: String
        }
    }
}

private final class SendableAudioFileBox: @unchecked Sendable {
    let file: AVAudioFile

    init(_ file: AVAudioFile) {
        self.file = file
    }
}

private final class SendableAudioFormatBox: @unchecked Sendable {
    let format: AVAudioFormat

    init(_ format: AVAudioFormat) {
        self.format = format
    }
}
#endif
