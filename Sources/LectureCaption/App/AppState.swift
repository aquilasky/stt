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
    @ObservationIgnored private var silenceStartedAt: TimeInterval?
    @ObservationIgnored private var sessionGeneration = 0
    @ObservationIgnored private var provider: AliyunRealtimeSTTProvider?
    @ObservationIgnored private var providerEventsTask: Task<Void, Never>?
    @ObservationIgnored private var transcriptStabilizer = TranscriptStabilizer()
    @ObservationIgnored private var providerIsReady = false
    @ObservationIgnored private var isFinishingProvider = false
    @ObservationIgnored private var pendingProviderAudio: [PCM16Frame] = []
    @ObservationIgnored private var isSendingProviderAudio = false
    @ObservationIgnored private var restartProviderAfterFinish = false
    @ObservationIgnored private var restartPreRollData: Data?
    @ObservationIgnored private var restartPreRollEndedAt: TimeInterval?
    @ObservationIgnored private var preRollEndedAt: TimeInterval?
    @ObservationIgnored private var providerTaskAudioStartedAt: TimeInterval?
    @ObservationIgnored private var sessionTimeline: SessionTimeline?
    @ObservationIgnored private var liveTranslationCoordinator: LiveTranslationCoordinator?
    @ObservationIgnored private var translatedSegmentIDs: Set<UUID> = []
    @ObservationIgnored private var inFlightTranslationIDs: Set<UUID> = []
    @ObservationIgnored private var providerFinishWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    @ObservationIgnored private let translationProviderOverride: (any TranslationProvider)?
    @ObservationIgnored private let partialTranslationDebounce: Duration
    @ObservationIgnored private let stopASRDrainTimeout: Duration
    @ObservationIgnored private let stopTranslationDrainTimeout: Duration
    @ObservationIgnored private let sessionHistoryStore: LocalSessionHistoryStore
    @ObservationIgnored private let sessionHistoryWriter: LocalSessionHistoryWriter
    @ObservationIgnored private var sessionHistoryEventsTask: Task<Void, Never>?
    @ObservationIgnored private var sessionHistoryRevision = 0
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
            partialTranslationDebounce: .milliseconds(220),
            stopASRDrainTimeout: .milliseconds(2_500),
            stopTranslationDrainTimeout: .seconds(4)
        )
    }

    init(
        sessionHistoryStore: LocalSessionHistoryStore = .default,
        apiUsageStore: APIUsageStore = APIUsageStore(),
        listeningPreferences: UserDefaults = AppState.defaultListeningPreferences,
        credentialsStore: LocalCredentialsStore = .default,
        translationProvider: (any TranslationProvider)? = nil,
        partialTranslationDebounce: Duration = .milliseconds(220),
        stopASRDrainTimeout: Duration = .milliseconds(2_500),
        stopTranslationDrainTimeout: Duration = .seconds(4)
    ) {
        self.listeningPreferences = listeningPreferences
        self.credentialsStore = credentialsStore
        self.translationProviderOverride = translationProvider
        self.partialTranslationDebounce = partialTranslationDebounce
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
        if isContinuationPrepared {
            activeSession?.context = context
            activeSession?.provider = speechProvider
            for index in captionSegments.indices
            where captionSegments[index].state == .translating && captionSegments[index].translatedText == nil {
                captionSegments[index].state = .translationFailed
            }
            sessionTimeline = SessionTimeline(
                audioSessionStartedAt: ProcessInfo.processInfo.systemUptime,
                initialMappedTime: continuedSessionMinimumTimestamp
            )
            isContinuationPrepared = false
        } else {
            activeSession = LectureSession(context: context, provider: speechProvider)
            sessionTimeline = SessionTimeline(audioSessionStartedAt: ProcessInfo.processInfo.systemUptime)
            captionSegments = []
            transcriptStabilizer = TranscriptStabilizer()
            translatedSegmentIDs = []
            continuedSourceSessionIDs = []
        }
        await liveTranslationCoordinator?.cancelAll()
        inFlightTranslationIDs.removeAll()
        liveTranslationDrafts.removeAll()
        self.liveTranslationCoordinator = makeLiveTranslationCoordinator(generation: generation)
        clearPendingProviderAudio()
        isInputActive = false
        inputLevelDBFS = -96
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
        isInputActive = false
        phase = .manuallyPaused
        requestProviderFinish()
    }

    func resumeSession() {
        guard phase == .manuallyPaused, !isStoppingSession else { return }
        phase = .monitoringLocal
        if isInputActive {
            startProviderIfNeeded(preRollData: nil, preRollEndedAt: nil)
        }
    }

    func stopSession() async {
        guard phase != .idle && phase != .completed && !isStoppingSession else { return }
        isStoppingSession = true
        defer { isStoppingSession = false }

        discardPendingProviderRestart()
        audioCaptureController.stop()
        isInputActive = false
        silenceStartedAt = nil

        if let activeProvider = provider {
            requestProviderFinish()
            let asrFinished = await waitForProviderFinish(timeout: stopASRDrainTimeout)
            if !asrFinished, let remainingProvider = provider, remainingProvider === activeProvider {
                providerEventsTask?.cancel()
                await clearProvider(remainingProvider)
            }
        }

        _ = finalizeProviderTranscriptSynchronously()
        await syncLiveTranslationCoordinator()

        let activeCoordinator = liveTranslationCoordinator
        let drained: Bool
        if let activeCoordinator {
            await activeCoordinator.cancelUnconfirmedPartials()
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

        isInputActive = false
        phase = .autoPaused
        requestProviderFinish()
    }

    private func receiveAudioPipelineOutput(_ output: AudioCaptureUpdate) {
        guard !isStoppingSession else { return }
        inputLevelDBFS = output.levelDBFS
        receiveInputActivity(output.isInputActive)

        if output.isInputActive,
           phase == .recognizing || phase == .monitoringLocal || phase == .autoPaused {
            startProviderIfNeeded(preRollData: output.preRollData, preRollEndedAt: output.endedAt)
        }

        if (phase == .activatingProvider || phase == .recognizing),
           !output.chunks.isEmpty,
           provider != nil,
           !isFinishingProvider {
            enqueueProviderAudio(output.chunks)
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

    private func startProviderIfNeeded(preRollData: Data?, preRollEndedAt: TimeInterval?) {
        if provider != nil {
            if isFinishingProvider {
                restartProviderAfterFinish = true
                restartPreRollData = preRollData
                restartPreRollEndedAt = preRollEndedAt
            }
            return
        }
        let workspaceID = aliyunWorkspaceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !workspaceID.isEmpty else {
            captureError = "请先填写阿里云 Workspace ID。"
            phase = .monitoringLocal
            return
        }
        listeningPreferences.set(workspaceID, forKey: Self.aliyunWorkspaceIDKey)
        listeningPreferences.set(aliyunRegion.rawValue, forKey: Self.aliyunRegionKey)

        let provider = AliyunRealtimeSTTProvider.localCredentialsBacked(
            settings: AliyunRealtimeSettings(workspaceID: workspaceID, region: aliyunRegion),
            usageStore: apiUsageStore, sessionID: activeSession?.id, store: credentialsStore
        )
        self.provider = provider
        transcriptStabilizer.beginProviderTask()
        providerIsReady = false
        isFinishingProvider = false
        self.preRollEndedAt = preRollEndedAt
        providerTaskAudioStartedAt = nil
        phase = .activatingProvider
        let configuration = SpeechConfiguration(
            provider: .aliyunRealtime,
            sourceLanguage: sourceLanguage,
            sampleRate: 16_000,
            glossary: glossary
        )
        let events = provider.events()
        providerEventsTask = Task { [weak self] in
            do {
                try await provider.start(configuration: configuration)
                for try await event in events {
                    await self?.receiveTranscriptEvent(event, from: provider, preRollData: preRollData)
                }
                await self?.clearProvider(provider)
            } catch {
                await self?.handleProviderError(error, from: provider)
            }
        }
    }

    private func receiveTranscriptEvent(
        _ event: TranscriptEvent,
        from provider: AliyunRealtimeSTTProvider,
        preRollData: Data?
    ) async {
        guard self.provider === provider else { return }
        switch event {
        case .ready:
            if !isStoppingSession {
                phase = .recognizing
            }
            if let preRollData, !preRollData.isEmpty {
                discardBufferedAudio(through: preRollEndedAt)
                let preRollStartedAt = (preRollEndedAt ?? 0) - pcm16Duration(preRollData)
                beginProviderTimelineIfNeeded(audioStartedAt: preRollStartedAt)
                pendingProviderAudio.insert(
                    PCM16Frame(
                        sequence: -1,
                        data: preRollData,
                        sampleRate: 16_000,
                        startedAt: preRollStartedAt
                    ),
                    at: 0
                )
            }
            providerIsReady = true
            drainProviderAudio()
        case .partial, .final:
            guard phase != .completed, activeSession?.endedAt == nil else { return }
            guard let timelineEvent = mapToSessionTimeline(event) else { return }
            let applyStarted = RecognitionDiagnostics.now
            applyTranscriptUpdate(transcriptStabilizer.apply(timelineEvent))
            RecognitionDiagnostics.shared.record(.transcriptApplyMS, (RecognitionDiagnostics.now - applyStarted) * 1000)
            await syncLiveTranslationCoordinator()
            if case .final = timelineEvent {
                saveCurrentSession()
            }
        case let .failed(code, message):
            captureError = AliyunServerError(code: code, message: message).localizedDescription
            discardPendingProviderRestart()
            let promoted = finalizeProviderTranscriptSynchronously()
            await clearProvider(provider)
            if promoted && !isStoppingSession {
                await persistPromotedTranscriptIfActive()
            }
            if phase != .completed && phase != .manuallyPaused && !isStoppingSession {
                phase = .monitoringLocal
            }
        case .finished:
            let promoted = finalizeProviderTranscriptSynchronously()
            await clearProvider(provider)
            if promoted && !isStoppingSession {
                await persistPromotedTranscriptIfActive()
            }
            if phase != .completed && phase != .manuallyPaused && !isStoppingSession {
                phase = .monitoringLocal
            }
            if !isStoppingSession && restartProviderAfterFinish {
                restartProviderAfterFinish = false
                let preRollData = restartPreRollData
                restartPreRollData = nil
                startProviderIfNeeded(preRollData: preRollData, preRollEndedAt: restartPreRollEndedAt)
            }
        }
    }

    private func handleProviderError(_ error: Error, from provider: AliyunRealtimeSTTProvider) async {
        guard self.provider === provider else { return }
        captureError = error.localizedDescription
        discardPendingProviderRestart()
        let promoted = finalizeProviderTranscriptSynchronously()
        await clearProvider(provider)
        if promoted && !isStoppingSession {
            await persistPromotedTranscriptIfActive()
        }
        if phase != .completed && phase != .manuallyPaused && !isStoppingSession {
            phase = .monitoringLocal
        }
    }

    @discardableResult
    private func finalizeProviderTranscriptSynchronously() -> Bool {
        let hadProvisional = transcriptStabilizer.segments.contains { $0.state == .provisional }
        let updated = transcriptStabilizer.finalizeProviderTask()
        guard hadProvisional else { return false }
        applyTranscriptUpdate(updated)
        return true
    }

    private func persistPromotedTranscriptIfActive() async {
        guard phase != .completed, activeSession?.endedAt == nil else { return }
        await syncLiveTranslationCoordinator()
        guard phase != .completed, activeSession?.endedAt == nil else { return }
        saveCurrentSession()
    }

    private func requestProviderFinish() {
        guard provider != nil else { return }
        guard !isFinishingProvider else { return }
        isFinishingProvider = true
        if let tailChunk = audioCaptureController.flushPendingChunk(), !tailChunk.data.isEmpty {
            enqueueProviderAudio([tailChunk])
        } else {
            drainProviderAudio()
        }
    }

    private func clearProvider(_ provider: AliyunRealtimeSTTProvider) async {
        guard self.provider === provider else { return }
        self.provider = nil
        providerEventsTask = nil
        clearPendingProviderAudio()
        providerIsReady = false
        isFinishingProvider = false
        preRollEndedAt = nil
        providerTaskAudioStartedAt = nil
        await provider.stop()
        resumeAllProviderFinishWaiters(finished: true)
    }

    private func waitForProviderFinish(timeout: Duration) async -> Bool {
        if provider == nil {
            return true
        }
        guard timeout > .zero else {
            return false
        }
        let waiterID = UUID()
        let timeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            self?.finishProviderWaiter(id: waiterID, finished: false)
        }
        let finished = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if provider == nil {
                    continuation.resume(returning: true)
                } else if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    providerFinishWaiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finishProviderWaiter(id: waiterID, finished: false)
            }
        }
        timeoutTask.cancel()
        return finished
    }

    private func finishProviderWaiter(id: UUID, finished: Bool) {
        guard let continuation = providerFinishWaiters.removeValue(forKey: id) else { return }
        continuation.resume(returning: finished)
    }

    private func resumeAllProviderFinishWaiters(finished: Bool) {
        let waiters = providerFinishWaiters
        providerFinishWaiters.removeAll(keepingCapacity: false)
        for continuation in waiters.values {
            continuation.resume(returning: finished)
        }
    }

    private func enqueueProviderAudio(_ audio: [PCM16Frame]) {
        pendingProviderAudio.append(contentsOf: audio.filter { !$0.data.isEmpty })
        RecognitionDiagnostics.shared.record(.queuedChunks, Double(pendingProviderAudio.count))
        let maximumQueuedChunks = 250
        if pendingProviderAudio.count > maximumQueuedChunks {
            RecognitionDiagnostics.shared.record(.droppedChunks, Double(pendingProviderAudio.count - maximumQueuedChunks))
            pendingProviderAudio.removeFirst(pendingProviderAudio.count - maximumQueuedChunks)
        }
        drainProviderAudio()
    }

    private func drainProviderAudio() {
        guard providerIsReady,
              !isSendingProviderAudio,
              let provider else {
            return
        }
        isSendingProviderAudio = true
        Task { [weak self] in
            while let self,
                  self.provider === provider,
                  self.providerIsReady,
                  !self.pendingProviderAudio.isEmpty {
                let audio = self.pendingProviderAudio.removeFirst()
                if audio.sequence >= 0 {
                    RecognitionDiagnostics.shared.record(.queuedAudioAgeMS, max(0, RecognitionDiagnostics.now - audio.startedAt) * 1000)
                }
                self.beginProviderTimelineIfNeeded(audioStartedAt: audio.startedAt)
                do {
                    try await provider.send(audio: audio.data)
                } catch {
                    await self.handleProviderError(error, from: provider)
                    break
                }
            }
            self?.isSendingProviderAudio = false
            guard let self,
                  self.provider === provider,
                  self.isFinishingProvider,
                  self.pendingProviderAudio.isEmpty else {
                return
            }
            do {
                try await provider.flush()
            } catch {
                await self.handleProviderError(error, from: provider)
            }
        }
    }

    private func clearPendingProviderAudio() {
        pendingProviderAudio.removeAll(keepingCapacity: false)
        isSendingProviderAudio = false
    }

    private func discardPendingProviderRestart() {
        restartProviderAfterFinish = false
        restartPreRollData = nil
        restartPreRollEndedAt = nil
    }

    private func beginProviderTimelineIfNeeded(audioStartedAt: TimeInterval) {
        guard providerTaskAudioStartedAt == nil else { return }
        providerTaskAudioStartedAt = audioStartedAt
        sessionTimeline?.beginProviderTask(audioStartedAt: audioStartedAt)
    }

    private func mapToSessionTimeline(_ event: TranscriptEvent) -> TranscriptEvent? {
        sessionTimeline?.map(event)
    }

    private func pcm16Duration(_ data: Data, sampleRate: Double = 16_000) -> TimeInterval {
        Double(data.count) / (sampleRate * 2)
    }

    private func discardBufferedAudio(through endTime: TimeInterval?) {
        guard let endTime else { return }
        while let first = pendingProviderAudio.first {
            let firstEnd = first.startedAt + first.duration
            if firstEnd <= endTime {
                pendingProviderAudio.removeFirst()
                continue
            }
            if first.startedAt < endTime {
                let overlapDuration = endTime - first.startedAt
                let overlapBytes = Int((overlapDuration * first.sampleRate).rounded(.down)) * 2
                let trimmedData = Data(first.data.dropFirst(min(overlapBytes, first.data.count)))
                pendingProviderAudio[0] = PCM16Frame(
                    sequence: first.sequence,
                    data: trimmedData,
                    sampleRate: first.sampleRate,
                    startedAt: endTime
                )
            }
            break
        }
    }

    func removeGlossaryEntry(id: UUID) {
        glossary.removeAll { $0.id == id }
    }

    func saveCurrentSession() {
        guard let pendingSave = makeCurrentSessionSave() else { return }
        Task { [sessionHistoryWriter] in
            await sessionHistoryWriter.submit(
                pendingSave.record,
                revision: pendingSave.revision,
                markingMergedSourceIDs: pendingSave.mergedSourceIDs
            )
        }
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
                state: normalizedState
            )
        }

        courseName = latestRecord.session.context.courseName
        topic = latestRecord.session.context.topic
        sourceLanguage = latestRecord.session.context.sourceLanguage
        targetLanguage = latestRecord.session.context.targetLanguage
        glossary = latestRecord.session.context.glossary
        speechProvider = latestRecord.session.provider
        activeSession = LectureSession(context: latestRecord.session.context, provider: latestRecord.session.provider)
        captionSegments = normalizedSegments
        transcriptStabilizer = TranscriptStabilizer(segments: normalizedSegments)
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
        guard segment.translatedText == nil else { return }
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
            let event = await coordinator.enqueueFinalRetry(request)
            self.receiveLiveTranslationEvent(event, generation: generation)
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
            partialDebounceInterval: partialTranslationDebounce,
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

    private func applyTranscriptUpdate(_ updatedSegments: [CaptionSegment]) {
        let translations = Dictionary(
            uniqueKeysWithValues: captionSegments.map { ($0.id, ($0.translatedText, $0.state)) }
        )
        captionSegments = updatedSegments.map { segment in
            guard let (translation, state) = translations[segment.id] else { return segment }
            var merged = segment
            merged.translatedText = translation
            if state == .translating || state == .completed || state == .translationFailed {
                merged.state = state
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

    private func applyLiveTranslationEvent(_ event: LiveTranslationEvent) {
        switch event {
        case let .draftUpdated(segmentID, draft):
            guard let segment = captionSegments.first(where: { $0.id == segmentID }),
                  segment.translatedText == nil else {
                return
            }
            liveTranslationDrafts[segmentID] = draft

        case let .draftCleared(segmentID):
            liveTranslationDrafts.removeValue(forKey: segmentID)

        case let .finalStarted(segmentID):
            translatedSegmentIDs.insert(segmentID)
            inFlightTranslationIDs.insert(segmentID)
            guard let index = captionSegments.firstIndex(where: { $0.id == segmentID }),
                  captionSegments[index].state != .provisional,
                  captionSegments[index].translatedText == nil else {
                return
            }
            captionSegments[index].state = .translating

        case let .finalTranslated(segmentID, text):
            inFlightTranslationIDs.remove(segmentID)
            translatedSegmentIDs.insert(segmentID)
            liveTranslationDrafts.removeValue(forKey: segmentID)
            guard let index = captionSegments.firstIndex(where: { $0.id == segmentID }) else { return }
            captionSegments[index].translatedText = text
            captionSegments[index].state = .completed
            saveCurrentSession()

        case let .finalFailed(segmentID):
            inFlightTranslationIDs.remove(segmentID)
            liveTranslationDrafts.removeValue(forKey: segmentID)
            guard let index = captionSegments.firstIndex(where: { $0.id == segmentID }) else { return }
            captionSegments[index].state = .translationFailed
            saveCurrentSession()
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
