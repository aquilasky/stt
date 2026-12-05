import Foundation
import Observation

@MainActor
@Observable
final class AppState {
    var speechProvider: SpeechProviderKind = .aliyunRealtime
    var sourceLanguage: RecognitionLanguage = .english
    var targetLanguage: TargetLanguage = .simplifiedChinese
    var courseName = ""
    var topic = ""
    var glossary: [GlossaryEntry] = []
    var aliyunWorkspaceID: String {
        didSet {
            listeningPreferences.set(
                aliyunWorkspaceID.trimmingCharacters(in: .whitespacesAndNewlines),
                forKey: Self.aliyunWorkspaceIDKey
            )
        }
    }
    var aliyunRegion: AliyunRealtimeSettings.Region {
        didSet {
            listeningPreferences.set(aliyunRegion.rawValue, forKey: Self.aliyunRegionKey)
        }
    }
    var aliyunAPIKey = ""
    var deepSeekAPIKey = ""
    var hasSavedDashScopeAPIKey = false
    var hasSavedDeepSeekAPIKey = false
    var autoPauseInterval: TimeInterval? {
        didSet {
            let stored = autoPauseInterval.flatMap { $0 > 0 ? $0 : nil } ?? 0
            listeningPreferences.set(stored, forKey: Self.autoPauseIntervalKey)
        }
    }
    var usesManualListeningThreshold: Bool {
        didSet { updateListeningThreshold() }
    }
    var listeningThresholdDBFS: Double {
        didSet { updateListeningThreshold() }
    }
    @ObservationIgnored private let listeningPreferences: UserDefaults
    @ObservationIgnored private let credentialsStore: LocalCredentialsStore
    var phase: SessionPhase = .idle
    private(set) var speechSessionState: SpeechSessionState = .idle
    private(set) var isStoppingSession = false
    var isInputActive = false
    var inputLevelDBFS: Float = -96
    var captureError: String?
    var activeSession: LectureSession?
    var captionSegments: [CaptionSegment] = []
    var liveTranslationDrafts: [UUID: LiveTranslationDraft] = [:]
    var captionFontSize: CGFloat = 18
    var isCaptionTimestampVisible = true
    var isDisplaySleepPreventionEnabled = false
    var isFloatingCaptionVisible = false {
        didSet {
            guard oldValue != isFloatingCaptionVisible else { return }
            floatingCaptionController.setVisible(isFloatingCaptionVisible, appState: self)
        }
    }
    var floatingCaptionDisplayMode: FloatingCaptionDisplayMode = .bilingual
    var floatingCaptionFontSize: CGFloat = 20
    var floatingCaptionBackgroundOpacity = 0.78
    var savedSessions: [SavedLectureSession] = []
    var apiUsageRecords: [APIUsageRecord] = []
    var apiUsageError: String?
    @ObservationIgnored let apiUsageStore: APIUsageStore
    @ObservationIgnored private var apiUsageEventsTask: Task<Void, Never>?

    @ObservationIgnored private let floatingCaptionController = FloatingCaptionWindowController()
    @ObservationIgnored private let audioCaptureController = AudioCaptureController()
    @ObservationIgnored private var lastMeterUpdateAt: TimeInterval = 0
    @ObservationIgnored private var silenceStartedAt: TimeInterval?
    @ObservationIgnored private var sessionGeneration = 0
    @ObservationIgnored private var speechCoordinator: SpeechSessionCoordinator?
    @ObservationIgnored private var hasFatalSpeechError = false
    @ObservationIgnored private var transcriptStabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)
    @ObservationIgnored private var pendingMicroIntroTask: Task<Void, Never>?
    @ObservationIgnored var microIntroPromotionDelay: Duration = .milliseconds(1_500)
    @ObservationIgnored private var pendingPunctuatedCommitTask: Task<Void, Never>?
    @ObservationIgnored private var pendingPunctuatedCommitSignature: String?
    @ObservationIgnored var punctuatedCommitInterval: Duration
    @ObservationIgnored private var sessionAudioStartUptime: TimeInterval?
    @ObservationIgnored private var liveTranslationCoordinator: LiveTranslationCoordinator?
    @ObservationIgnored private var translatedSegmentIDs: Set<UUID> = []
    @ObservationIgnored private var inFlightTranslationIDs: Set<UUID> = []
    @ObservationIgnored private let translationProviderOverride: (any TranslationProvider)?
    @ObservationIgnored private let speechProviderFactoryOverride: SpeechSessionCoordinator.ProviderFactory?
    @ObservationIgnored private let speechSessionPolicy: SpeechSessionPolicy
    @ObservationIgnored private let networkMonitorFactory: @Sendable () -> any NetworkPathMonitoring
    @ObservationIgnored private let stopASRDrainTimeout: Duration
    @ObservationIgnored private let stopTranslationDrainTimeout: Duration
    @ObservationIgnored private let sessionHistoryStore: LocalSessionHistoryStore
    @ObservationIgnored private let sessionHistoryWriter: LocalSessionHistoryWriter
    @ObservationIgnored private var sessionHistoryEventsTask: Task<Void, Never>?
    @ObservationIgnored private var sessionHistoryRevision = 0
    @ObservationIgnored private var persistedActiveSessionIDs: Set<UUID> = []
    @ObservationIgnored private let idleDisplaySleepActivity = IdleDisplaySleepActivity()
    @ObservationIgnored private var isContinuationPrepared = false
    @ObservationIgnored private var continuedSessionMinimumTimestamp: TimeInterval = 0
    @ObservationIgnored private var continuedSourceSessionIDs: Set<UUID> = []

    private static var defaultListeningPreferences: UserDefaults {
        #if DEBUG
        DebugFixtureHarness.defaultUserDefaults
        #else
        .standard
        #endif
    }

    convenience init() {
        self.init(
            sessionHistoryStore: .default,
            apiUsageStore: APIUsageStore(),
            listeningPreferences: AppState.defaultListeningPreferences,
            credentialsStore: .default,
            translationProvider: nil,
            punctuatedCommitInterval: .milliseconds(320),
            stopASRDrainTimeout: .milliseconds(2_500),
            stopTranslationDrainTimeout: .seconds(4),
            speechSessionPolicy: .init(),
            speechProviderFactory: nil,
            networkMonitorFactory: { SystemNetworkPathMonitor() }
        )
    }

    init(
        sessionHistoryStore: LocalSessionHistoryStore = .default,
        apiUsageStore: APIUsageStore = APIUsageStore(),
        listeningPreferences: UserDefaults = AppState.defaultListeningPreferences,
        credentialsStore: LocalCredentialsStore = .default,
        translationProvider: (any TranslationProvider)? = nil,
        punctuatedCommitInterval: Duration = .milliseconds(320),
        stopASRDrainTimeout: Duration = .milliseconds(2_500),
        stopTranslationDrainTimeout: Duration = .seconds(4),
        speechSessionPolicy: SpeechSessionPolicy = .init(),
        speechProviderFactory: SpeechSessionCoordinator.ProviderFactory? = nil,
        networkMonitorFactory: @escaping @Sendable () -> any NetworkPathMonitoring = { SystemNetworkPathMonitor() }
    ) {
        self.listeningPreferences = listeningPreferences
        self.credentialsStore = credentialsStore
        self.translationProviderOverride = translationProvider
        self.speechSessionPolicy = speechSessionPolicy
        self.speechProviderFactoryOverride = speechProviderFactory
        self.networkMonitorFactory = networkMonitorFactory
        self.punctuatedCommitInterval = punctuatedCommitInterval
        self.stopASRDrainTimeout = stopASRDrainTimeout
        self.stopTranslationDrainTimeout = stopTranslationDrainTimeout
        #if DEBUG
        aliyunWorkspaceID = listeningPreferences.string(forKey: Self.aliyunWorkspaceIDKey) ?? DebugFixtureHarness.defaultWorkspaceID
        #else
        aliyunWorkspaceID = listeningPreferences.string(forKey: Self.aliyunWorkspaceIDKey) ?? ""
        #endif
        if let rawRegion = listeningPreferences.string(forKey: Self.aliyunRegionKey),
           let region = AliyunRealtimeSettings.Region(rawValue: rawRegion) {
            aliyunRegion = region
        } else {
            aliyunRegion = .singapore
        }
        if let storedAutoPause = listeningPreferences.object(forKey: Self.autoPauseIntervalKey) as? Double {
            autoPauseInterval = storedAutoPause > 0 ? storedAutoPause : nil
        } else {
            autoPauseInterval = 30
        }
        usesManualListeningThreshold = listeningPreferences.bool(forKey: "manual-listening-threshold-enabled")
        listeningThresholdDBFS = listeningPreferences.object(forKey: "listening-threshold-dbfs") as? Double ?? -45
        self.apiUsageStore = apiUsageStore
        self.sessionHistoryStore = sessionHistoryStore
        sessionHistoryWriter = LocalSessionHistoryWriter(store: sessionHistoryStore)
        do {
            savedSessions = try sessionHistoryStore.load()
        } catch {
            captureError = "无法读取本地课堂记录。\n\(error.localizedDescription)"
        }
        refreshSavedCredentialsStatus()
        startSessionHistoryEventHandling()
        let events = apiUsageStore.events
        apiUsageEventsTask = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                switch event {
                case let .updated(records): self.apiUsageRecords = records
                case let .failed(message): self.apiUsageError = message
                }
            }
        }
        Task { await apiUsageStore.loadAndPublish() }
    }

    var canStart: Bool {
        phase == .idle || phase == .completed
    }

    private func updateListeningThreshold() {
        listeningPreferences.set(usesManualListeningThreshold, forKey: "manual-listening-threshold-enabled")
        listeningPreferences.set(listeningThresholdDBFS, forKey: "listening-threshold-dbfs")
        audioCaptureController.setManualThreshold(usesManualListeningThreshold ? Float(listeningThresholdDBFS) : nil)
    }

    var canClearDeepSeekAPIKey: Bool {
        hasSavedDeepSeekAPIKey || !deepSeekAPIKey.isEmpty
    }

    func clearSavedDeepSeekAPIKey() {
        deepSeekAPIKey = ""
        do {
            try credentialsStore.clearDeepSeekAPIKey()
            hasSavedDeepSeekAPIKey = false
        } catch {
            captureError = "无法清除 DeepSeek API Key。\n\(error.localizedDescription)"
        }
    }

    private func refreshSavedCredentialsStatus() {
        do {
            hasSavedDashScopeAPIKey = try credentialsStore.loadDashScopeAPIKey()?.isEmpty == false
            hasSavedDeepSeekAPIKey = try credentialsStore.loadDeepSeekAPIKey()?.isEmpty == false
        } catch {
            hasSavedDashScopeAPIKey = false
            hasSavedDeepSeekAPIKey = false
            if captureError == nil {
                captureError = "无法读取本机 API 配置文件。\n\(error.localizedDescription)"
            }
        }
    }

    var canPause: Bool {
        !isStoppingSession && (
            phase == .monitoringLocal || phase == .activatingProvider || phase == .recognizing || phase == .autoPaused
        )
    }

    var canDecreaseCaptionFontSize: Bool {
        captionFontSize > Self.minimumCaptionFontSize
    }

    var canIncreaseCaptionFontSize: Bool {
        captionFontSize < Self.maximumCaptionFontSize
    }

    var canDecreaseFloatingCaptionBackgroundOpacity: Bool {
        floatingCaptionBackgroundOpacity > Self.minimumFloatingCaptionBackgroundOpacity
    }

    var canIncreaseFloatingCaptionBackgroundOpacity: Bool {
        floatingCaptionBackgroundOpacity < Self.maximumFloatingCaptionBackgroundOpacity
    }

    func decreaseCaptionFontSize() {
        captionFontSize = max(Self.minimumCaptionFontSize, captionFontSize - Self.captionFontSizeStep)
    }

    func increaseCaptionFontSize() {
        captionFontSize = min(Self.maximumCaptionFontSize, captionFontSize + Self.captionFontSizeStep)
    }

    func setDisplaySleepPreventionEnabled(_ enabled: Bool) {
        guard isDisplaySleepPreventionEnabled != enabled else { return }
        isDisplaySleepPreventionEnabled = enabled

        if enabled {
            idleDisplaySleepActivity.begin()
        } else {
            idleDisplaySleepActivity.end()
        }
    }

    func decreaseFloatingCaptionFontSize() {
        floatingCaptionFontSize = max(
            Self.minimumFloatingCaptionFontSize,
            floatingCaptionFontSize - Self.floatingCaptionFontSizeStep
        )
    }

    func increaseFloatingCaptionFontSize() {
        floatingCaptionFontSize = min(
            Self.maximumFloatingCaptionFontSize,
            floatingCaptionFontSize + Self.floatingCaptionFontSizeStep
        )
    }

    func decreaseFloatingCaptionBackgroundOpacity() {
        floatingCaptionBackgroundOpacity = max(
            Self.minimumFloatingCaptionBackgroundOpacity,
            floatingCaptionBackgroundOpacity - Self.floatingCaptionBackgroundOpacityStep
        )
    }

    func increaseFloatingCaptionBackgroundOpacity() {
        floatingCaptionBackgroundOpacity = min(
            Self.maximumFloatingCaptionBackgroundOpacity,
            floatingCaptionBackgroundOpacity + Self.floatingCaptionBackgroundOpacityStep
        )
    }

    func startSession() async {
        guard canStart else { return }

        let trimmedAliyunKey = aliyunAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAliyunKey.isEmpty {
            do {
                try credentialsStore.saveDashScopeAPIKey(trimmedAliyunKey)
                aliyunAPIKey = ""
                hasSavedDashScopeAPIKey = true
            } catch {
                captureError = "无法保存阿里云 API Key。\n\(error.localizedDescription)"
                return
            }
        }
        let trimmedDeepSeekKey = deepSeekAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDeepSeekKey.isEmpty {
            do {
                try credentialsStore.saveDeepSeekAPIKey(trimmedDeepSeekKey)
                deepSeekAPIKey = ""
                hasSavedDeepSeekAPIKey = true
            } catch {
                captureError = "无法保存 DeepSeek API Key。\n\(error.localizedDescription)"
                return
            }
        }

        sessionGeneration += 1
        let generation = sessionGeneration
        let wasContinuationPrepared = isContinuationPrepared

        let context = LectureContext(
            courseName: courseName,
            topic: topic,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            glossary: glossary
        )
        let startUptime = ProcessInfo.processInfo.systemUptime
        sessionAudioStartUptime = startUptime
        pendingMicroIntroTask?.cancel()
        pendingMicroIntroTask = nil
        cancelPendingPunctuatedCommitTimer()
        let timeline: SessionTimeline
        if isContinuationPrepared {
            activeSession?.context = context
            activeSession?.provider = speechProvider
            for index in captionSegments.indices
            where captionSegments[index].state == .translating && captionSegments[index].translatedText == nil {
                captionSegments[index].state = .translationFailed
            }
            timeline = SessionTimeline(
                audioSessionStartedAt: startUptime,
                initialMappedTime: continuedSessionMinimumTimestamp
            )
            isContinuationPrepared = false
        } else {
            activeSession = LectureSession(context: context, provider: speechProvider)
            timeline = SessionTimeline(audioSessionStartedAt: startUptime)
            captionSegments = []
            transcriptStabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)
            translatedSegmentIDs = []
            continuedSourceSessionIDs = []
        }
        await liveTranslationCoordinator?.cancelAll()
        inFlightTranslationIDs.removeAll()
        liveTranslationDrafts.removeAll()
        self.liveTranslationCoordinator = makeLiveTranslationCoordinator(generation: generation)

        await speechCoordinator?.stopImmediately()
        let coordinator = makeSpeechSessionCoordinator(timeline: timeline, generation: generation)
        await coordinator.startCommandProcessing()
        self.speechCoordinator = coordinator
        speechSessionState = .idle
        hasFatalSpeechError = false

        isInputActive = false
        inputLevelDBFS = -96
        lastMeterUpdateAt = 0
        captureError = nil
        silenceStartedAt = nil
        phase = .monitoringLocal

        do {
            let outputHandler: AudioCaptureController.OutputHandler = { [weak self] output in
                guard let self, self.sessionGeneration == generation else { return }
                self.receiveAudioPipelineOutput(output)
            }
            try await audioCaptureController.startMicrophone(
                manualThresholdDBFS: usesManualListeningThreshold ? Float(listeningThresholdDBFS) : nil,
                onOutput: outputHandler)

            guard generation == sessionGeneration, phase != .completed else {
                audioCaptureController.stop()
                return
            }
        } catch {
            guard generation == sessionGeneration else { return }
            await speechCoordinator?.stopImmediately()
            speechCoordinator = nil
            speechSessionState = .idle
            captureError = error.localizedDescription
            phase = .idle
            if wasContinuationPrepared {
                isContinuationPrepared = true
            } else {
                activeSession = nil
            }
        }
    }

    func pauseSession() {
        guard canPause else { return }
        cancelPendingPunctuatedCommitTimer()
        isInputActive = false
        phase = .manuallyPaused
        requestProviderFinish()
    }

    func resumeSession() {
        guard phase == .manuallyPaused, !isStoppingSession else { return }
        hasFatalSpeechError = false
        captureError = nil
        phase = .monitoringLocal
        if isInputActive {
            startProviderIfNeeded(preRollData: nil, preRollEndedAt: nil)
        }
    }

    func stopSession() async {
        guard phase != .idle && phase != .completed && !isStoppingSession else { return }
        isStoppingSession = true
        defer { isStoppingSession = false }

        pendingMicroIntroTask?.cancel()
        pendingMicroIntroTask = nil
        cancelPendingPunctuatedCommitTimer()
        audioCaptureController.stop()
        isInputActive = false
        inputLevelDBFS = -96
        lastMeterUpdateAt = 0
        silenceStartedAt = nil

        if let activeSpeechCoordinator = speechCoordinator {
            let tailChunk = audioCaptureController.flushPendingChunk()
            _ = await activeSpeechCoordinator.finishAndWait(
                tailFrame: tailChunk,
                timeout: stopASRDrainTimeout
            )
            await activeSpeechCoordinator.stopImmediately()
            speechCoordinator = nil
            speechSessionState = .idle
        }

        _ = finalizeProviderTranscriptSynchronously()
        await syncLiveTranslationCoordinator()

        let activeCoordinator = liveTranslationCoordinator
        let drained: Bool
        if let activeCoordinator {
            drained = await activeCoordinator.drain(timeout: stopTranslationDrainTimeout)
        } else {
            drained = true
        }

        sessionGeneration += 1
        self.liveTranslationCoordinator = nil
        inFlightTranslationIDs.removeAll()
        liveTranslationDrafts.removeAll()
        if let activeCoordinator, !drained {
            await activeCoordinator.cancelAll()
        }

        for index in captionSegments.indices where captionSegments[index].state == .translating {
            if captionSegments[index].translatedText == nil {
                captionSegments[index].state = .translationFailed
            } else {
                captionSegments[index].state = .completed
            }
        }

        activeSession?.endedAt = .now
        if let pendingSave = makeCurrentSessionSave() {
            do {
                await sessionHistoryWriter.submit(
                    pendingSave.record,
                    revision: pendingSave.revision,
                    markingMergedSourceIDs: pendingSave.mergedSourceIDs
                )
                try await sessionHistoryWriter.flush()
            } catch {
                captureError = "无法保存本地课堂记录。\n\(error.localizedDescription)"
            }
        }
        phase = .completed
    }

    // The audio pipeline calls this after local activity detection, before cloud audio is sent.
    func receiveInputActivity(_ active: Bool) {
        isInputActive = active

        switch phase {
        case .monitoringLocal, .autoPaused:
            if active {
                phase = .recognizing
            }
        case .manuallyPaused:
            break
        default:
            break
        }
    }

    func receiveSilence(elapsed: TimeInterval) {
        guard phase == .recognizing,
              let autoPauseInterval,
              elapsed >= autoPauseInterval else {
            return
        }

        cancelPendingPunctuatedCommitTimer()
        isInputActive = false
        phase = .autoPaused
        requestProviderFinish()
    }

    private func receiveAudioPipelineOutput(_ output: AudioCaptureUpdate) {
        guard !isStoppingSession else { return }
        let now = RecognitionDiagnostics.now
        let activityChanged = (isInputActive != output.isInputActive)
        if activityChanged || lastMeterUpdateAt == 0 || (now - lastMeterUpdateAt) >= Self.meterUpdateInterval {
            inputLevelDBFS = output.levelDBFS
            lastMeterUpdateAt = now
        }
        receiveInputActivity(output.isInputActive)

        if output.isInputActive,
           phase == .recognizing || phase == .monitoringLocal || phase == .autoPaused {
            startProviderIfNeeded(preRollData: output.preRollData, preRollEndedAt: output.endedAt)
        }

        if let speechCoordinator,
           phase == .monitoringLocal || phase == .activatingProvider || phase == .recognizing || phase == .autoPaused {
            speechCoordinator.enqueueAudio(chunks: output.chunks, isInputActive: output.isInputActive)
        }

        guard phase == .recognizing else {
            silenceStartedAt = nil
            return
        }

        if output.isInputActive {
            silenceStartedAt = nil
            return
        }

        if silenceStartedAt == nil {
            silenceStartedAt = output.endedAt
        }
        if let silenceStartedAt {
            receiveSilence(elapsed: output.endedAt - silenceStartedAt)
        }
    }

    private func makeSpeechSessionCoordinator(
        timeline: SessionTimeline,
        generation: Int
    ) -> SpeechSessionCoordinator {
        let store = credentialsStore
        let factory: SpeechSessionCoordinator.ProviderFactory = speechProviderFactoryOverride ?? { settings, usageStore, sessionID in
            AliyunRealtimeSTTProvider.localCredentialsBacked(
                settings: settings,
                usageStore: usageStore,
                sessionID: sessionID,
                store: store
            )
        }
        return SpeechSessionCoordinator(
            timeline: timeline,
            policy: speechSessionPolicy,
            usageStore: apiUsageStore,
            sessionID: activeSession?.id,
            networkMonitor: networkMonitorFactory(),
            providerFactory: factory,
            onEvent: { [weak self] event in
                await self?.receiveSpeechCoordinatorEvent(event, generation: generation)
            }
        )
    }

    private func startProviderIfNeeded(preRollData: Data?, preRollEndedAt: TimeInterval?) {
        guard let speechCoordinator, !hasFatalSpeechError else { return }
        switch speechSessionState {
        case .connecting, .streaming, .reconnecting:
            return
        case .idle, .draining:
            break
        }

        let workspaceID = aliyunWorkspaceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !workspaceID.isEmpty else {
            captureError = "请先填写阿里云 Workspace ID。"
            phase = .monitoringLocal
            return
        }
        listeningPreferences.set(workspaceID, forKey: Self.aliyunWorkspaceIDKey)
        listeningPreferences.set(aliyunRegion.rawValue, forKey: Self.aliyunRegionKey)

        let settings = AliyunRealtimeSettings(workspaceID: workspaceID, region: aliyunRegion)
        let configuration = SpeechConfiguration(
            provider: .aliyunRealtime,
            sourceLanguage: sourceLanguage,
            sampleRate: 16_000,
            glossary: glossary
        )
        if speechSessionState == .idle {
            phase = .activatingProvider
        }
        speechCoordinator.enqueueActivate(
            settings: settings,
            configuration: configuration,
            preRollData: preRollData,
            preRollEndedAt: preRollEndedAt
        )
    }

    private func receiveSpeechCoordinatorEvent(
        _ event: SpeechSessionCoordinatorEvent,
        generation: Int
    ) async {
        guard sessionGeneration == generation else { return }
        switch event {
        case let .stateChanged(newState):
            speechSessionState = newState
            switch newState {
            case .connecting, .reconnecting:
                if !isStoppingSession && phase != .completed && phase != .manuallyPaused {
                    phase = .activatingProvider
                }
            case .streaming:
                if !isStoppingSession && phase != .completed && phase != .manuallyPaused {
                    phase = .recognizing
                }
            case .idle, .draining:
                break
            }

        case .beginProviderTask:
            let promoted = finalizeProviderTranscriptSynchronously()
            if promoted && !isStoppingSession {
                await persistPromotedTranscriptIfActive()
            }

        case let .transcript(timelineEvent):
            guard phase != .completed, activeSession?.endedAt == nil else { return }
            let applyStarted = RecognitionDiagnostics.now
            let previousCommittedCount = captionSegments.reduce(into: 0) { count, segment in
                if segment.state != .provisional { count += 1 }
            }
            applyTranscriptUpdate(transcriptStabilizer.apply(timelineEvent, at: currentSessionElapsedTime()))
            RecognitionDiagnostics.shared.record(.transcriptApplyMS, (RecognitionDiagnostics.now - applyStarted) * 1000)
            updatePendingMicroIntroTimer()
            updatePendingPunctuatedCommitTimer()
            await syncLiveTranslationCoordinator()
            let updatedCommittedCount = captionSegments.reduce(into: 0) { count, segment in
                if segment.state != .provisional { count += 1 }
            }
            let committedDelta = updatedCommittedCount - previousCommittedCount
            if case .final = timelineEvent {
                if committedDelta <= 1,
                   let latestFinal = captionSegments.last(where: { $0.state != .provisional }) {
                    saveUpdatedSegment(latestFinal)
                } else {
                    saveCurrentSession()
                }
            } else if committedDelta > 0 {
                if committedDelta == 1,
                   let latestCommitted = captionSegments.last(where: { $0.state != .provisional }) {
                    saveUpdatedSegment(latestCommitted)
                } else {
                    saveCurrentSession()
                }
            }

        case let .finalizeProvisionals(persistIfActive):
            let promoted = finalizeProviderTranscriptSynchronously()
            if promoted && persistIfActive && !isStoppingSession {
                await persistPromotedTranscriptIfActive()
            }

        case .taskFinishedCleanly:
            if phase != .completed && phase != .manuallyPaused && !isStoppingSession {
                phase = .monitoringLocal
            }

        case let .fatalError(message):
            hasFatalSpeechError = true
            captureError = message
            isInputActive = false
            silenceStartedAt = nil
            if phase != .completed && !isStoppingSession {
                phase = .manuallyPaused
            }
        }
    }

    @discardableResult
    private func finalizeProviderTranscriptSynchronously() -> Bool {
        pendingMicroIntroTask?.cancel()
        pendingMicroIntroTask = nil
        cancelPendingPunctuatedCommitTimer()
        let hadProvisional = transcriptStabilizer.segments.contains { $0.state == .provisional }
        let updated = transcriptStabilizer.finalizeProviderTask()
        guard hadProvisional else { return false }
        applyTranscriptUpdate(updated)
        return true
    }

    private func currentSessionElapsedTime() -> TimeInterval? {
        guard let sessionAudioStartUptime else { return nil }
        return max(0, ProcessInfo.processInfo.systemUptime - sessionAudioStartUptime)
            + continuedSessionMinimumTimestamp
    }

    private func updatePendingMicroIntroTimer() {
        pendingMicroIntroTask?.cancel()
        pendingMicroIntroTask = nil
        guard transcriptStabilizer.hasPendingMicroIntro,
              !isStoppingSession,
              phase != .completed,
              activeSession?.endedAt == nil else {
            return
        }
        let generation = sessionGeneration
        let delay = microIntroPromotionDelay
        pendingMicroIntroTask = Task { @MainActor [weak self] in
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            await self?.promoteExpiredPendingMicroIntro(generation: generation)
        }
    }

    private func promoteExpiredPendingMicroIntro(generation: Int) async {
        pendingMicroIntroTask = nil
        guard sessionGeneration == generation,
              !isStoppingSession,
              phase != .completed,
              activeSession?.endedAt == nil else {
            return
        }
        guard transcriptStabilizer.promotePendingMicroIntro() else { return }
        applyTranscriptUpdate(transcriptStabilizer.segments)
        await syncLiveTranslationCoordinator()
        guard sessionGeneration == generation,
              phase != .completed,
              activeSession?.endedAt == nil else {
            return
        }
        saveCurrentSession()
    }

    private func cancelPendingPunctuatedCommitTimer() {
        pendingPunctuatedCommitTask?.cancel()
        pendingPunctuatedCommitTask = nil
        pendingPunctuatedCommitSignature = nil
    }

    private func updatePendingPunctuatedCommitTimer() {
        guard let signature = transcriptStabilizer.pendingPunctuatedCommitSignature,
              !isStoppingSession,
              phase != .completed,
              phase != .manuallyPaused,
              phase != .autoPaused,
              activeSession?.endedAt == nil else {
            cancelPendingPunctuatedCommitTimer()
            return
        }
        if signature == pendingPunctuatedCommitSignature, pendingPunctuatedCommitTask != nil {
            return
        }
        pendingPunctuatedCommitTask?.cancel()
        pendingPunctuatedCommitSignature = signature
        let generation = sessionGeneration
        let delay = punctuatedCommitInterval
        pendingPunctuatedCommitTask = Task { @MainActor [weak self] in
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            await self?.promotePunctuatedUtterancesIfDue(generation: generation)
        }
    }

    private func promotePunctuatedUtterancesIfDue(generation: Int) async {
        pendingPunctuatedCommitTask = nil
        pendingPunctuatedCommitSignature = nil
        guard sessionGeneration == generation,
              !isStoppingSession,
              phase != .completed,
              phase != .manuallyPaused,
              phase != .autoPaused,
              activeSession?.endedAt == nil else {
            return
        }
        let previousCommittedIDs = Set(
            captionSegments
                .filter { $0.state != .provisional }
                .map(\.id)
        )
        guard transcriptStabilizer.promotePunctuatedUtterances(at: currentSessionElapsedTime() ?? 0) else {
            return
        }
        applyTranscriptUpdate(transcriptStabilizer.segments)
        await syncLiveTranslationCoordinator()
        guard sessionGeneration == generation,
              phase != .completed,
              activeSession?.endedAt == nil else {
            return
        }
        let newlyCommitted = captionSegments.filter {
            $0.state != .provisional && !previousCommittedIDs.contains($0.id)
        }
        if newlyCommitted.count == 1 {
            saveUpdatedSegment(newlyCommitted[0])
        } else if !newlyCommitted.isEmpty {
            saveCurrentSession()
        }
        updatePendingPunctuatedCommitTimer()
    }

    private func persistPromotedTranscriptIfActive() async {
        guard phase != .completed, activeSession?.endedAt == nil else { return }
        await syncLiveTranslationCoordinator()
        guard phase != .completed, activeSession?.endedAt == nil else { return }
        saveCurrentSession()
    }

    private func requestProviderFinish() {
        guard let speechCoordinator else { return }
        let tailChunk = audioCaptureController.flushPendingChunk()
        speechCoordinator.enqueueFinish(tailFrame: tailChunk)
    }

    func removeGlossaryEntry(id: UUID) {
        glossary.removeAll { $0.id == id }
    }

    func saveCurrentSession() {
        guard let pendingSave = makeCurrentSessionSave() else { return }
        persistedActiveSessionIDs.insert(pendingSave.record.id)
        Task { [sessionHistoryWriter] in
            await sessionHistoryWriter.submit(
                pendingSave.record,
                revision: pendingSave.revision,
                markingMergedSourceIDs: pendingSave.mergedSourceIDs
            )
        }
    }

    private func saveUpdatedSegment(_ segment: CaptionSegment) {
        guard segment.state != .provisional,
              let session = activeSession else { return }
        guard persistedActiveSessionIDs.contains(session.id) else {
            saveCurrentSession()
            return
        }
        let savedSegments = captionSegments
            .filter { $0.state != .provisional }
            .sorted { $0.sequence < $1.sequence }
        guard !savedSegments.isEmpty else { return }

        let record = SavedLectureSession(session: session, segments: savedSegments)
        savedSessions.removeAll { $0.id == record.id }
        savedSessions.append(record)
        savedSessions.sort { $0.startedAt > $1.startedAt }

        let mergedIDs = continuedSourceSessionIDs
        Task { [sessionHistoryWriter] in
            await sessionHistoryWriter.submitSegment(
                segment,
                in: session,
                markingMergedSourceIDs: mergedIDs
            )
        }
    }

    func searchSavedSessions(query: String, limit: Int = 100) -> [SessionSearchHit] {
        do {
            return try sessionHistoryStore.search(query: query, limit: limit)
        } catch {
            captureError = "无法搜索本地课堂记录。\n\(error.localizedDescription)"
            return []
        }
    }

    @discardableResult
    func editSegment(
        sessionID: UUID,
        segmentID: UUID,
        sourceText: String,
        translatedText: String?
    ) -> Bool {
        let cleanSource = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSource.isEmpty else { return false }
        let cleanTranslation = translatedText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTranslation = (cleanTranslation?.isEmpty == false) ? cleanTranslation : nil

        let liveIndex = (activeSession?.id == sessionID)
            ? captionSegments.firstIndex(where: { $0.id == segmentID })
            : nil
        let savedSessionIndex = savedSessions.firstIndex(where: { $0.id == sessionID })
        let savedSegmentIndex = savedSessionIndex.flatMap { sIdx in
            savedSessions[sIdx].segments.firstIndex(where: { $0.id == segmentID })
        }

        let existingSegment: CaptionSegment
        let targetSession: LectureSession
        if let liveIndex, let activeSession {
            existingSegment = captionSegments[liveIndex]
            targetSession = activeSession
        } else if let savedSessionIndex, let savedSegmentIndex {
            existingSegment = savedSessions[savedSessionIndex].segments[savedSegmentIndex]
            targetSession = savedSessions[savedSessionIndex].session
        } else {
            return false
        }

        guard existingSegment.isEditableByUser else { return false }

        var updated = existingSegment
        updated.sourceText = cleanSource
        updated.translatedText = normalizedTranslation
        updated.userEdited = true
        updated.revision += 1
        if normalizedTranslation != nil {
            updated.state = .completed
        } else if updated.state == .completed {
            updated.state = .committed
        }

        do {
            try sessionHistoryStore.upsertSegment(updated, in: targetSession)
        } catch {
            captureError = "无法保存校对结果。\n\(error.localizedDescription)"
            return false
        }

        if let liveIndex {
            captionSegments[liveIndex] = updated
            translatedSegmentIDs.insert(segmentID)
            inFlightTranslationIDs.remove(segmentID)
            liveTranslationDrafts.removeValue(forKey: segmentID)
        }
        if let savedSessionIndex, let savedSegmentIndex {
            var segments = savedSessions[savedSessionIndex].segments
            segments[savedSegmentIndex] = updated
            savedSessions[savedSessionIndex] = SavedLectureSession(
                session: savedSessions[savedSessionIndex].session,
                segments: segments,
                mergedIntoStartedAt: savedSessions[savedSessionIndex].mergedIntoStartedAt
            )
        }
        return true
    }

    private func makeCurrentSessionSave() -> (
        record: SavedLectureSession,
        revision: Int,
        mergedSourceIDs: Set<UUID>
    )? {
        guard let session = activeSession else { return nil }

        let savedSegments = captionSegments
            .filter { $0.state != .provisional }
            .sorted { $0.sequence < $1.sequence }
        guard !savedSegments.isEmpty else { return nil }

        let record = SavedLectureSession(session: session, segments: savedSegments)
        savedSessions.removeAll { $0.id == record.id }
        savedSessions.append(record)
        savedSessions.sort { $0.startedAt > $1.startedAt }
        sessionHistoryRevision += 1
        return (record, sessionHistoryRevision, continuedSourceSessionIDs)
    }

    func removeSavedSession(id: UUID) {
        savedSessions.removeAll { $0.id == id }
        Task { [weak self, sessionHistoryWriter] in
            do {
                try await sessionHistoryWriter.remove(id: id)
            } catch {
                self?.showSessionHistoryWriteError(error)
            }
        }
    }

    func prepareContinuation(from selectedIDs: Set<UUID>) {
        guard canStart else { return }
        guard !selectedIDs.isEmpty else { return }

        let records = savedSessions
            .filter { selectedIDs.contains($0.id) }
            .sorted { $0.startedAt < $1.startedAt }
        guard records.count == selectedIDs.count else {
            captureError = "无法续录课堂记录。所选记录已不可用。"
            return
        }
        guard let latestRecord = records.last else { return }

        let normalizedSegments = records.flatMap { record in
            record.segments
                .sorted { $0.sequence < $1.sequence }
        }.enumerated().map { index, segment in
            let normalizedState: CaptionState =
                segment.state == .translating && segment.translatedText == nil
                    ? .translationFailed
                    : segment.state
            return CaptionSegment(
                sequence: index,
                sourceText: segment.sourceText,
                translatedText: segment.translatedText,
                startedAt: segment.startedAt,
                endedAt: segment.endedAt,
                state: normalizedState,
                userEdited: segment.userEdited,
                revision: segment.revision
            )
        }

        courseName = latestRecord.session.context.courseName
        topic = latestRecord.session.context.topic
        sourceLanguage = latestRecord.session.context.sourceLanguage
        targetLanguage = latestRecord.session.context.targetLanguage
        glossary = latestRecord.session.context.glossary
        speechProvider = latestRecord.session.provider
        activeSession = LectureSession(context: latestRecord.session.context, provider: latestRecord.session.provider)
        pendingMicroIntroTask?.cancel()
        pendingMicroIntroTask = nil
        cancelPendingPunctuatedCommitTimer()
        captionSegments = normalizedSegments
        transcriptStabilizer = TranscriptStabilizer(segments: normalizedSegments, enablesMicroIntroMerge: true)
        translatedSegmentIDs = Set(
            normalizedSegments
                .filter { $0.translatedText != nil }
                .map(\.id)
        )
        inFlightTranslationIDs.removeAll()
        liveTranslationDrafts.removeAll()
        continuedSessionMinimumTimestamp = normalizedSegments
            .flatMap { [$0.startedAt, $0.endedAt ?? $0.startedAt] }
            .max() ?? 0
        isContinuationPrepared = true
        continuedSourceSessionIDs = selectedIDs
        captureError = nil
    }

    private func startSessionHistoryEventHandling() {
        let events = sessionHistoryWriter.events()
        sessionHistoryEventsTask = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                switch event {
                case let .saved(records):
                    savedSessions = records
                case let .failed(message):
                    captureError = "无法保存本地课堂记录。\n\(message)"
                }
            }
        }
    }

    private func showSessionHistoryWriteError(_ error: Error) {
        captureError = "无法删除本地课堂记录。\n\(error.localizedDescription)"
    }

    private static let aliyunWorkspaceIDKey = "aliyun-workspace-id"
    private static let aliyunRegionKey = "aliyun-region"
    private static let autoPauseIntervalKey = "auto-pause-interval"
    private static let meterUpdateInterval: TimeInterval = 0.055
    private static let minimumCaptionFontSize: CGFloat = 14
    private static let maximumCaptionFontSize: CGFloat = 30
    private static let captionFontSizeStep: CGFloat = 2
    private static let minimumFloatingCaptionFontSize: CGFloat = 14
    private static let maximumFloatingCaptionFontSize: CGFloat = 30
    private static let floatingCaptionFontSizeStep: CGFloat = 2
    private static let minimumFloatingCaptionBackgroundOpacity = 0.35
    private static let maximumFloatingCaptionBackgroundOpacity = 0.95
    private static let floatingCaptionBackgroundOpacityStep = 0.1

    func retryTranslation(for segmentID: UUID) {
        guard !isStoppingSession else { return }
        guard !isDeepSeekTranslationDisabled else { return }
        guard let index = captionSegments.firstIndex(where: { $0.id == segmentID }) else { return }
        let segment = captionSegments[index]
        guard !segment.userEdited, segment.translatedText == nil else { return }
        let isRetryable = segment.state == .translationFailed
            || (segment.state == .translating && !inFlightTranslationIDs.contains(segmentID))
        guard isRetryable, !inFlightTranslationIDs.contains(segmentID) else { return }

        let coordinator = ensureLiveTranslationCoordinator()
        let generation = sessionGeneration
        captionSegments[index].state = .translating
        translatedSegmentIDs.insert(segmentID)
        inFlightTranslationIDs.insert(segmentID)
        let request = makeTranslationRequest(for: segment)
        Task { [weak self] in
            guard let self,
                  self.sessionGeneration == generation,
                  self.liveTranslationCoordinator === coordinator else {
                return
            }
            if let event = await coordinator.enqueueFinalRetry(request) {
                self.receiveLiveTranslationEvent(event, generation: generation)
            }
        }
    }

    private func ensureLiveTranslationCoordinator() -> LiveTranslationCoordinator {
        if let liveTranslationCoordinator {
            return liveTranslationCoordinator
        }
        let coordinator = makeLiveTranslationCoordinator(generation: sessionGeneration)
        self.liveTranslationCoordinator = coordinator
        return coordinator
    }

    private func makeLiveTranslationCoordinator(generation: Int) -> LiveTranslationCoordinator {
        let provider = translationProviderOverride ?? DeepSeekTranslationProvider.localCredentialsBacked(store: credentialsStore)
        return LiveTranslationCoordinator(
            provider: provider,
            usageStore: apiUsageStore,
            sessionID: activeSession?.id,
            contextResolver: { [weak self] segmentID in
                await self?.recentTranslationContext(for: segmentID) ?? []
            },
            onEvent: { [weak self] event in
                await self?.receiveLiveTranslationEvent(event, generation: generation)
            }
        )
    }

    private func makeTranslationRequest(for segment: CaptionSegment) -> TranslationRequest {
        TranslationRequest(
            segmentID: segment.id,
            sourceText: segment.sourceText,
            recentContext: [],
            courseName: courseName,
            topic: topic,
            glossary: glossary,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage
        )
    }

    private func recentTranslationContext(for segmentID: UUID) -> [TranslationContextSegment] {
        guard let target = captionSegments.first(where: { $0.id == segmentID }) else {
            return []
        }
        return captionSegments
            .filter { $0.state != .provisional && $0.sequence < target.sequence }
            .sorted { $0.sequence < $1.sequence }
            .suffix(6)
            .map { TranslationContextSegment(sourceText: $0.sourceText, translatedText: $0.translatedText) }
    }

    private func syncLiveTranslationCoordinator() async {
        guard !isDeepSeekTranslationDisabled else { return }
        guard let coordinator = liveTranslationCoordinator else { return }
        let generation = sessionGeneration
        let snapshot = captionSegments
        let alreadyTranslated = translatedSegmentIDs
        let context = LiveTranslationContextSnapshot(
            courseName: courseName,
            topic: topic,
            glossary: glossary,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage
        )
        let immediateEvents = await coordinator.observe(
            segments: snapshot,
            context: context,
            alreadyTranslatedSegmentIDs: alreadyTranslated
        )
        guard sessionGeneration == generation, liveTranslationCoordinator === coordinator else { return }
        for event in immediateEvents {
            applyLiveTranslationEvent(event)
        }
    }

    private func receiveLiveTranslationEvent(_ event: LiveTranslationEvent, generation: Int) {
        guard sessionGeneration == generation, liveTranslationCoordinator != nil else { return }
        applyLiveTranslationEvent(event)
    }

    func applyTranscriptUpdate(_ updatedSegments: [CaptionSegment]) {
        let existingByID = Dictionary(
            uniqueKeysWithValues: captionSegments.map { ($0.id, $0) }
        )
        captionSegments = updatedSegments.map { segment in
            guard let existing = existingByID[segment.id] else { return segment }
            if existing.userEdited {
                return existing
            }
            var merged = segment
            merged.translatedText = existing.translatedText
            merged.userEdited = existing.userEdited
            merged.revision = existing.revision
            if existing.state == .translating || existing.state == .completed || existing.state == .translationFailed {
                merged.state = existing.state
            }
            return merged
        }
        let presentIDs = Set(captionSegments.map(\.id))
        liveTranslationDrafts = liveTranslationDrafts.filter { presentIDs.contains($0.key) }
    }

    private var isDeepSeekTranslationDisabled: Bool {
        if translationProviderOverride != nil {
            return false
        }
        #if DEBUG
        if let fixtureEnabled = DebugFixtureHarness.isFixtureTranslationEnabled {
            return !fixtureEnabled
        }
        #endif
        let enteredKey = deepSeekAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !enteredKey.isEmpty { return false }
        return (try? credentialsStore.loadDeepSeekAPIKey())?.isEmpty != false
    }

    func applyLiveTranslationEvent(_ event: LiveTranslationEvent) {
        switch event {
        case let .draftUpdated(segmentID, draft):
            guard let segment = captionSegments.first(where: { $0.id == segmentID }),
                  !segment.userEdited,
                  segment.translatedText == nil else {
                return
            }
            if draft.text.isEmpty,
               let existing = liveTranslationDrafts[segmentID],
               !existing.text.isEmpty {
                return
            }
            liveTranslationDrafts[segmentID] = draft

        case let .draftCleared(segmentID):
            liveTranslationDrafts.removeValue(forKey: segmentID)

        case let .finalStarted(segmentID):
            translatedSegmentIDs.insert(segmentID)
            inFlightTranslationIDs.insert(segmentID)
            guard let index = captionSegments.firstIndex(where: { $0.id == segmentID }),
                  !captionSegments[index].userEdited,
                  captionSegments[index].state != .provisional,
                  captionSegments[index].translatedText == nil else {
                return
            }
            captionSegments[index].state = .translating

        case let .finalTranslated(segmentID, text):
            inFlightTranslationIDs.remove(segmentID)
            translatedSegmentIDs.insert(segmentID)
            liveTranslationDrafts.removeValue(forKey: segmentID)
            guard let index = captionSegments.firstIndex(where: { $0.id == segmentID }),
                  !captionSegments[index].userEdited else { return }
            captionSegments[index].translatedText = text
            captionSegments[index].state = .completed
            saveUpdatedSegment(captionSegments[index])

        case let .finalFailed(segmentID):
            inFlightTranslationIDs.remove(segmentID)
            liveTranslationDrafts.removeValue(forKey: segmentID)
            guard let index = captionSegments.firstIndex(where: { $0.id == segmentID }),
                  !captionSegments[index].userEdited else { return }
            captionSegments[index].state = .translationFailed
            saveUpdatedSegment(captionSegments[index])
        }
    }
}

private final class IdleDisplaySleepActivity: @unchecked Sendable {
    private var token: NSObjectProtocol?

    func begin() {
        guard token == nil else { return }

        token = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled],
            reason: "LectureCaption is keeping the display awake during a lecture."
        )
    }

    func end() {
        guard let token else { return }

        ProcessInfo.processInfo.endActivity(token)
        self.token = nil
    }

    deinit {
        end()
    }
}
