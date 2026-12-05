import AppKit
import Foundation
import SwiftUI
import Testing
@testable import LectureCaption

@Test func aliyunRunTaskDeduplicatesAndDropsBlankGlossaryEntriesWithoutCrashing() throws {
    let configuration = SpeechConfiguration(
        provider: .aliyunRealtime,
        sourceLanguage: .english,
        sampleRate: 16_000,
        glossary: [
            GlossaryEntry(source: "   ", target: "空白"),
            GlossaryEntry(source: "", target: "空"),
            GlossaryEntry(source: "gradient descent", target: "梯度下降"),
            GlossaryEntry(source: "  gradient descent  ", target: "梯度下降（重复）"),
            GlossaryEntry(source: "backpropagation", target: "反向传播"),
            GlossaryEntry(source: "backpropagation", target: "反向传播（重复）")
        ]
    )

    let json = try AliyunRealtimeProtocol.runTask(
        taskID: "task-glossary",
        settings: AliyunRealtimeSettings(workspaceID: "workspace", region: .singapore),
        speech: configuration
    )
    let root = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    let payload = try #require(root["payload"] as? [String: Any])
    let parameters = try #require(payload["parameters"] as? [String: Any])
    let vocabulary = try #require(parameters["vocabulary"] as? [String: Int])

    #expect(vocabulary == ["gradient descent": 3, "backpropagation": 3])
}

@Test func aliyunRunTaskOmitsVocabularyWhenAllGlossarySourcesAreBlank() throws {
    let configuration = SpeechConfiguration(
        provider: .aliyunRealtime,
        sourceLanguage: .automatic,
        sampleRate: 16_000,
        glossary: [
            GlossaryEntry(source: "", target: "empty"),
            GlossaryEntry(source: " \n\t ", target: "whitespace")
        ]
    )

    let json = try AliyunRealtimeProtocol.runTask(
        taskID: "task-empty-vocab",
        settings: AliyunRealtimeSettings(workspaceID: "workspace", region: .beijing),
        speech: configuration
    )
    let root = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    let payload = try #require(root["payload"] as? [String: Any])
    let parameters = try #require(payload["parameters"] as? [String: Any])

    #expect(parameters["vocabulary"] == nil)
}

@Test func aliyunRunTaskConfiguresPunctuationByModelFamily() throws {
    let speech = SpeechConfiguration(
        provider: .aliyunRealtime,
        sourceLanguage: .english,
        sampleRate: 16_000,
        glossary: []
    )

    let qwenJSON = try AliyunRealtimeProtocol.runTask(
        taskID: "task-qwen",
        settings: AliyunRealtimeSettings(workspaceID: "workspace", region: .singapore),
        speech: speech
    )
    let qwenRoot = try #require(JSONSerialization.jsonObject(with: Data(qwenJSON.utf8)) as? [String: Any])
    let qwenParameters = try #require((qwenRoot["payload"] as? [String: Any])?["parameters"] as? [String: Any])
    #expect(qwenParameters["punctuation_prediction_enabled"] as? Bool == true)
    #expect(qwenParameters["semantic_punctuation_enabled"] == nil)
    #expect(qwenParameters["max_sentence_silence"] as? Int == 1_300)
    #expect(qwenParameters["heartbeat"] as? Bool == true)

    let legacyJSON = try AliyunRealtimeProtocol.runTask(
        taskID: "task-legacy",
        settings: AliyunRealtimeSettings(
            workspaceID: "workspace",
            region: .singapore,
            model: "paraformer-realtime-v2"
        ),
        speech: speech
    )
    let legacyRoot = try #require(JSONSerialization.jsonObject(with: Data(legacyJSON.utf8)) as? [String: Any])
    let legacyParameters = try #require((legacyRoot["payload"] as? [String: Any])?["parameters"] as? [String: Any])
    #expect(legacyParameters["punctuation_prediction_enabled"] as? Bool == true)
    #expect(legacyParameters["semantic_punctuation_enabled"] as? Bool == false)
}

@Test @MainActor func courseConfigurationPreventsAddingEmptyOrDuplicateGlossarySources() {
    var glossary = [GlossaryEntry(source: "  gradient  ", target: "梯度")]

    #expect(CourseConfigurationView.containsDuplicateSource("gradient", in: glossary))
    #expect(CourseConfigurationView.containsDuplicateSource("  gradient\n", in: glossary))
    #expect(!CourseConfigurationView.containsDuplicateSource("   ", in: glossary))
    #expect(!CourseConfigurationView.containsDuplicateSource("Gradient", in: glossary))
    #expect(!CourseConfigurationView.containsDuplicateSource("tensor", in: glossary))

    #expect(!CourseConfigurationView.appendGlossaryEntry(source: "   ", target: "空", to: &glossary))
    #expect(!CourseConfigurationView.appendGlossaryEntry(source: "tensor", target: "   ", to: &glossary))
    #expect(!CourseConfigurationView.appendGlossaryEntry(source: "gradient", target: "重复", to: &glossary))
    #expect(!CourseConfigurationView.appendGlossaryEntry(source: "  gradient\n", target: "重复", to: &glossary))
    #expect(glossary.count == 1)

    #expect(CourseConfigurationView.appendGlossaryEntry(source: "  tensor  ", target: " 张量 ", to: &glossary))
    #expect(glossary.count == 2)
    #expect(glossary[1].source == "tensor")
    #expect(glossary[1].target == "张量")
}

@Test @MainActor func courseConfigurationViewHostsDuplicateTermInputWithoutMutatingGlossary() async throws {
    let domain = "qwen31-course-config-test-\(UUID())"
    let preferences = try #require(UserDefaults(suiteName: domain))
    defer { preferences.removePersistentDomain(forName: domain) }
    let tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent(domain, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let state = AppState(
        sessionHistoryStore: LocalSessionHistoryStore(fileURL: tempDir.appendingPathComponent("Sessions.json")),
        apiUsageStore: APIUsageStore(fileURL: tempDir.appendingPathComponent("APIUsage.json")),
        listeningPreferences: preferences
    )
    state.courseName = "Machine Learning"
    state.topic = "Optimization"
    state.glossary = [GlossaryEntry(source: "gradient", target: "梯度")]

    let host = NSHostingView(rootView: CourseConfigurationView(appState: state))
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 500, height: 680),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    window.contentView = host
    window.isReleasedWhenClosed = false
    defer { window.close() }
    host.frame = NSRect(x: 0, y: 0, width: 500, height: 680)
    host.layoutSubtreeIfNeeded()
    await Task.yield()

    let emptyEditableFields = descendantViews(ofType: NSTextField.self, in: host).filter {
        $0.isEditable && $0.stringValue.isEmpty
    }
    #expect(emptyEditableFields.count == 2)
    let addSourceField = try #require(emptyEditableFields.first)
    let addTargetField = try #require(emptyEditableFields.last)

    editField(addSourceField, text: " gradient ")
    editField(addTargetField, text: "新梯度")
    host.layoutSubtreeIfNeeded()
    await Task.yield()

    #expect(state.glossary.count == 1)
    #expect(state.glossary.first?.source == "gradient")
    #expect(state.glossary.first?.target == "梯度")
}

@Test func aliyunParserIgnoresHeartbeatFramesEvenWithNonZeroSentenceID() throws {
    let heartbeatZero = """
    {"header":{"task_id":"task-1","event":"result-generated"},"payload":{"output":{"sentence":{"text":"","heartbeat":true,"sentence_end":false,"sentence_id":0}}}}
    """
    let heartbeatNonZero = """
    {"header":{"task_id":"task-1","event":"result-generated"},"payload":{"output":{"sentence":{"text":"keepalive","heartbeat":true,"sentence_end":false,"sentence_id":3}}}}
    """

    #expect(try AliyunRealtimeProtocol.parseServerEvents(heartbeatZero, expectedTaskID: "task-1").isEmpty)
    #expect(try AliyunRealtimeProtocol.parseServerEvents(heartbeatNonZero, expectedTaskID: "task-1").isEmpty)
    #expect(try AliyunRealtimeProtocol.parseServerEvent(heartbeatNonZero, expectedTaskID: "task-1") == nil)
}

@Test func aliyunParserCombinesPartialTextAndStashWithoutDroppingInternalSpace() throws {
    let englishStringStash = """
    {"header":{"task_id":"task-1","event":"result-generated"},"payload":{"output":{"sentence":{"text":"Welcome to ","stash":"QwenAudio","begin_time":200,"end_time":700,"sentence_end":false,"sentence_id":1}}}}
    """
    let outputObjectStash = """
    {"header":{"task_id":"task-1","event":"result-generated"},"payload":{"output":{"sentence":{"text":"Hello","begin_time":200,"sentence_end":false,"sentence_id":1},"stash":{"text":" world","begin_time":500}}}}
    """
    let stashOnlyEarlyPartial = """
    {"header":{"task_id":"task-1","event":"result-generated"},"payload":{"output":{"sentence":{"text":"","stash":"你好","begin_time":150,"sentence_end":false,"sentence_id":2}}}}
    """
    let stashTextField = """
    {"header":{"task_id":"task-1","event":"result-generated"},"payload":{"output":{"sentence":{"text":"梯度","stash_text":"下降","begin_time":300,"sentence_end":false,"sentence_id":3}}}}
    """

    #expect(try AliyunRealtimeProtocol.parseServerEvents(englishStringStash, expectedTaskID: "task-1") == [
        .partial(providerSentenceID: "1", text: "Welcome to QwenAudio", startedAt: 0.2, stablePrefixText: "Welcome to")
    ])
    #expect(try AliyunRealtimeProtocol.parseServerEvents(outputObjectStash, expectedTaskID: "task-1") == [
        .partial(providerSentenceID: "1", text: "Hello world", startedAt: 0.2, stablePrefixText: "Hello")
    ])
    #expect(try AliyunRealtimeProtocol.parseServerEvents(stashOnlyEarlyPartial, expectedTaskID: "task-1") == [
        .partial(providerSentenceID: "2", text: "你好", startedAt: 0.15, stablePrefixText: "")
    ])
    #expect(try AliyunRealtimeProtocol.parseServerEvents(stashTextField, expectedTaskID: "task-1") == [
        .partial(providerSentenceID: "3", text: "梯度下降", startedAt: 0.3, stablePrefixText: "梯度")
    ])

    let noStashPartial = """
    {"header":{"task_id":"task-1","event":"result-generated"},"payload":{"output":{"sentence":{"text":"Fully stabilized sentence.","begin_time":400,"sentence_end":false,"sentence_id":4}}}}
    """
    #expect(try AliyunRealtimeProtocol.parseServerEvents(noStashPartial, expectedTaskID: "task-1") == [
        .partial(providerSentenceID: "4", text: "Fully stabilized sentence.", startedAt: 0.4, stablePrefixText: nil)
    ])
}

@Test func aliyunParserCommitsOnlySentenceTextAndDispatchesNextSentenceStashObject() throws {
    let finalWithStringStash = """
    {"header":{"task_id":"task-1","event":"result-generated"},"payload":{"output":{"sentence":{"text":"First sentence.","stash":"should not append","begin_time":100,"end_time":1000,"sentence_end":true,"sentence_id":1}}}}
    """
    let finalWithExplicitStashID = """
    {"header":{"task_id":"task-1","event":"result-generated"},"payload":{"output":{"sentence":{"text":"First sentence.","begin_time":100,"end_time":1000,"sentence_end":true,"sentence_id":1,"stash":{"sentence_id":2,"text":"Second start","begin_time":1100,"end_time":1300}}}}}
    """
    let finalWithImplicitStashID = """
    {"header":{"task_id":"task-1","event":"result-generated"},"payload":{"output":{"sentence":{"text":"Second sentence.","begin_time":1100,"end_time":2000,"sentence_end":true,"sentence_id":2},"stash":{"text":"Third start","begin_time":2100}}}}
    """

    #expect(try AliyunRealtimeProtocol.parseServerEvents(finalWithStringStash, expectedTaskID: "task-1") == [
        .final(providerSentenceID: "1", text: "First sentence.", startedAt: 0.1, endedAt: 1.0)
    ])
    #expect(try AliyunRealtimeProtocol.parseServerEvents(finalWithExplicitStashID, expectedTaskID: "task-1") == [
        .final(providerSentenceID: "1", text: "First sentence.", startedAt: 0.1, endedAt: 1.0),
        .partial(providerSentenceID: "2", text: "Second start", startedAt: 1.1, stablePrefixText: "")
    ])
    #expect(try AliyunRealtimeProtocol.parseServerEvents(finalWithImplicitStashID, expectedTaskID: "task-1") == [
        .final(providerSentenceID: "2", text: "Second sentence.", startedAt: 1.1, endedAt: 2.0),
        .partial(providerSentenceID: "3", text: "Third start", startedAt: 2.1, stablePrefixText: "")
    ])
}

@Test func aliyunParserAndStabilizerUpdateNextSentenceStashInPlaceWithoutDuplication() throws {
    var stabilizer = TranscriptStabilizer()

    let firstPartial = try AliyunRealtimeProtocol.parseServerEvents(
        """
        {"header":{"task_id":"t","event":"result-generated"},"payload":{"output":{"sentence":{"text":"First ","stash":"sent","begin_time":0,"sentence_end":false,"sentence_id":1}}}}
        """,
        expectedTaskID: "t"
    )
    let firstFinalWithStash = try AliyunRealtimeProtocol.parseServerEvents(
        """
        {"header":{"task_id":"t","event":"result-generated"},"payload":{"output":{"sentence":{"text":"First sentence.","begin_time":0,"end_time":1200,"sentence_end":true,"sentence_id":1,"stash":{"text":"Second","begin_time":1300}}}}}
        """,
        expectedTaskID: "t"
    )
    let secondPartial = try AliyunRealtimeProtocol.parseServerEvents(
        """
        {"header":{"task_id":"t","event":"result-generated"},"payload":{"output":{"sentence":{"text":"Second ","stash":"sentence","begin_time":1300,"sentence_end":false,"sentence_id":2}}}}
        """,
        expectedTaskID: "t"
    )
    let secondFinal = try AliyunRealtimeProtocol.parseServerEvents(
        """
        {"header":{"task_id":"t","event":"result-generated"},"payload":{"output":{"sentence":{"text":"Second sentence.","begin_time":1300,"end_time":2400,"sentence_end":true,"sentence_id":2}}}}
        """,
        expectedTaskID: "t"
    )

    for event in firstPartial + firstFinalWithStash + secondPartial + secondFinal {
        _ = stabilizer.apply(event)
    }

    #expect(stabilizer.segments.count == 2)
    #expect(stabilizer.segments.map(\.sourceText) == ["First sentence.", "Second sentence."])
    #expect(stabilizer.segments.allSatisfy { $0.state == .committed })
}

@Test func aliyunProviderStreamsBothFinalAndNextSentenceStashPartialFromOneFrame() async throws {
    let transport = StashMockWebSocketTransport()
    let provider = AliyunRealtimeSTTProvider(
        settings: AliyunRealtimeSettings(workspaceID: "workspace"),
        apiKeyLoader: { "synthetic-test-key" },
        transport: transport
    )
    let configuration = SpeechConfiguration(
        provider: .aliyunRealtime,
        sourceLanguage: .english,
        sampleRate: 16_000,
        glossary: []
    )
    let stream = provider.events()
    try await provider.start(configuration: configuration)

    await transport.enqueue("""
    {"header":{"event":"task-started"},"payload":{}}
    """)
    await transport.enqueue("""
    {"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"text":"ignored","heartbeat":true,"sentence_end":false,"sentence_id":1}}}}
    """)
    await transport.enqueue("""
    {"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"text":"Sentence one.","begin_time":100,"end_time":1000,"sentence_end":true,"sentence_id":1,"stash":{"sentence_id":2,"text":"Sentence two","begin_time":1100}}}}}
    """)
    await transport.enqueue("""
    {"header":{"event":"task-finished"},"payload":{}}
    """)

    var received: [TranscriptEvent] = []
    for try await event in stream {
        received.append(event)
    }

    #expect(received == [
        .ready,
        .final(providerSentenceID: "1", text: "Sentence one.", startedAt: 0.1, endedAt: 1.0),
        .partial(providerSentenceID: "2", text: "Sentence two", startedAt: 1.1, stablePrefixText: ""),
        .finished
    ])
}

@Test func transcriptStabilizerRemovesProvisionalOnEmptyFinalAndKeepsRemainingIndexesValid() throws {
    var stabilizer = TranscriptStabilizer()

    _ = stabilizer.apply(.partial(providerSentenceID: "1", text: "false start", startedAt: 0.5))
    _ = stabilizer.apply(.partial(providerSentenceID: "2", text: "real second", startedAt: 1.0))
    _ = stabilizer.apply(.partial(providerSentenceID: "3", text: "real third", startedAt: 2.0))

    let emptyFinalEvents = try AliyunRealtimeProtocol.parseServerEvents(
        """
        {"header":{"task_id":"t","event":"result-generated"},"payload":{"output":{"sentence":{"text":"   ","begin_time":500,"end_time":800,"sentence_end":true,"sentence_id":1}}}}
        """,
        expectedTaskID: "t"
    )
    #expect(emptyFinalEvents == [.final(providerSentenceID: "1", text: "", startedAt: 0.5, endedAt: 0.8)])
    for event in emptyFinalEvents {
        _ = stabilizer.apply(event)
    }

    // Late partial for the cleared ID must not resurrect it.
    _ = stabilizer.apply(.partial(providerSentenceID: "1", text: "stale resurrection", startedAt: 0.5))
    // Subsequent IDs must still update and commit at their shifted indexes.
    _ = stabilizer.apply(.partial(providerSentenceID: "2", text: "real second updated", startedAt: 1.0))
    _ = stabilizer.apply(.final(providerSentenceID: "3", text: "real third final.", startedAt: 2.0, endedAt: 3.0))
    _ = stabilizer.apply(.final(providerSentenceID: "2", text: "real second final.", startedAt: 1.0, endedAt: 2.5))

    #expect(stabilizer.segments.count == 2)
    #expect(stabilizer.segments.map(\.sourceText) == ["real second final.", "real third final."])
    #expect(stabilizer.segments.allSatisfy { $0.state == .committed })
}

@Test func transcriptStabilizerFinalizeAndRestartNeverOrphanProvisionalSegments() {
    var stabilizer = TranscriptStabilizer(segments: [
        CaptionSegment(sequence: 0, sourceText: "   ", startedAt: 0.0, state: .provisional)
    ])

    _ = stabilizer.apply(.final(providerSentenceID: "1", text: "Confirmed first.", startedAt: 1.0, endedAt: 2.0))
    _ = stabilizer.apply(.partial(providerSentenceID: "2", text: "  Half spoken on disconnect  ", startedAt: 2.5))

    let finalized = stabilizer.finalizeProviderTask()
    #expect(finalized.count == 2)
    #expect(finalized.map(\.sourceText) == ["Confirmed first.", "Half spoken on disconnect"])
    #expect(finalized.allSatisfy { $0.state == .committed })
    #expect(finalized[1].startedAt == 2.5)
    #expect(finalized[1].endedAt == 2.5)

    // Idempotent second finalize call.
    let finalizedAgain = stabilizer.finalizeProviderTask()
    #expect(finalizedAgain.count == 2)

    // Starting a new provider task while a provisional segment is active promotes it instead of orphaning it.
    _ = stabilizer.apply(.partial(providerSentenceID: "1", text: "Before reconnect", startedAt: 4.0))
    let afterRestart = stabilizer.beginProviderTask()
    #expect(afterRestart.count == 3)
    #expect(afterRestart[2].sourceText == "Before reconnect")
    #expect(afterRestart[2].state == .committed)
    #expect(afterRestart[2].endedAt == 4.0)

    // Reusing sentence_id "1" in the new provider task appends cleanly without mutating earlier segments.
    _ = stabilizer.apply(.partial(providerSentenceID: "1", text: "After reconnect", startedAt: 6.0))
    _ = stabilizer.apply(.final(providerSentenceID: "1", text: "After reconnect.", startedAt: 6.0, endedAt: 7.0))

    #expect(stabilizer.segments.count == 4)
    #expect(stabilizer.segments.map(\.sourceText) == [
        "Confirmed first.",
        "Half spoken on disconnect",
        "Before reconnect",
        "After reconnect."
    ])
    #expect(stabilizer.segments.allSatisfy { $0.state == .committed })
    #expect(stabilizer.stabilizedTextBySegmentID.isEmpty)
}

@Test func transcriptStabilizerEnforcesStrictOneToOneCloudSegmentationAndTracksStablePrefix() {
    var stabilizer = TranscriptStabilizer()

    // 1. Pure speculative stash (`stablePrefixText == ""`): sourceText shows immediately, stabilized prefix is absent.
    _ = stabilizer.apply(.partial(
        providerSentenceID: "1",
        text: "Today we study",
        startedAt: 0.0,
        stablePrefixText: ""
    ))
    #expect(stabilizer.segments.count == 1)
    let seg1ID = stabilizer.segments[0].id
    #expect(stabilizer.segments[0].state == .provisional)
    #expect(stabilizer.segments[0].sourceText == "Today we study")
    #expect(stabilizer.stabilizedTextBySegmentID[seg1ID] == nil)

    // 2. Multi-sentence + 60-word long partial on the SAME `sentence_id` MUST NOT split locally!
    let longMultiSentence = "Today we study gradient descent. Next we analyze convergence across "
        + (1...55).map { "word\($0)" }.joined(separator: " ")
    let stablePart = "Today we study gradient descent. Next we analyze convergence"
    _ = stabilizer.apply(.partial(
        providerSentenceID: "1",
        text: longMultiSentence,
        startedAt: 0.0,
        stablePrefixText: stablePart
    ))
    #expect(stabilizer.segments.count == 1)
    #expect(stabilizer.segments[0].id == seg1ID)
    #expect(stabilizer.segments[0].state == .provisional)
    #expect(stabilizer.segments[0].sourceText == longMultiSentence)
    #expect(stabilizer.stabilizedTextBySegmentID[seg1ID] == stablePart)

    // 3. When `stablePrefixText == nil` (no separate stash), entire normalizedText is stabilized.
    _ = stabilizer.apply(.partial(
        providerSentenceID: "1",
        text: "Today we study gradient descent. Next we analyze convergence.",
        startedAt: 0.0,
        stablePrefixText: nil
    ))
    #expect(stabilizer.segments.count == 1)
    #expect(stabilizer.segments[0].state == .provisional)
    #expect(stabilizer.stabilizedTextBySegmentID[seg1ID] == "Today we study gradient descent. Next we analyze convergence.")

    // 4. Only cloud `.final` commits the segment in place (preserving UUID) and clears its stabilized prefix entry.
    _ = stabilizer.apply(.final(
        providerSentenceID: "1",
        text: "Today we study gradient descent. Next we analyze convergence.",
        startedAt: 0.0,
        endedAt: 14.5
    ))
    #expect(stabilizer.segments.count == 1)
    #expect(stabilizer.segments[0].id == seg1ID)
    #expect(stabilizer.segments[0].state == .committed)
    #expect(stabilizer.segments[0].endedAt == 14.5)
    #expect(stabilizer.stabilizedTextBySegmentID[seg1ID] == nil)

    // 5. Short cloud `.final` (e.g., "Well,") commits immediately with zero local micro-intro parking.
    _ = stabilizer.apply(.final(
        providerSentenceID: "2",
        text: "Well,",
        startedAt: 15.0,
        endedAt: 15.4
    ))
    #expect(stabilizer.segments.count == 2)
    #expect(stabilizer.segments[1].state == .committed)
    #expect(stabilizer.segments[1].sourceText == "Well,")
}

@Test func speechSessionCoordinatorClampsStablePrefixAfterDeduplicationTrim() {
    let clampedPartial = SpeechSessionCoordinator.clampStablePrefix(
        "old overlap. Hello world",
        rawText: "old overlap. Hello world tail",
        cleanedText: "Hello world tail",
        wasTrimmed: true
    )
    #expect(clampedPartial == "Hello world")

    let clampedEmpty = SpeechSessionCoordinator.clampStablePrefix(
        "old overlap.",
        rawText: "old overlap. speculative tail",
        cleanedText: "speculative tail",
        wasTrimmed: true
    )
    #expect(clampedEmpty == "")

    let untouchedNil = SpeechSessionCoordinator.clampStablePrefix(
        nil,
        rawText: "Fresh sentence.",
        cleanedText: "Fresh sentence.",
        wasTrimmed: false
    )
    #expect(untouchedNil == nil)
}

private actor StashMockWebSocketTransport: AliyunWebSocketTransport {
    private var queued: [String] = []
    private var waiters: [CheckedContinuation<String, Error>] = []

    func connect(request: URLRequest) async throws {}
    func send(text: String) async throws {}
    func send(data: Data) async throws {}

    func enqueue(_ message: String) {
        if !waiters.isEmpty {
            let continuation = waiters.removeFirst()
            continuation.resume(returning: message)
        } else {
            queued.append(message)
        }
    }

    func receive() async throws -> String {
        if !queued.isEmpty {
            return queued.removeFirst()
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func close() async {
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume(throwing: CancellationError())
        }
    }
}

@MainActor private func descendantViews<T: NSView>(ofType type: T.Type, in view: NSView) -> [T] {
    var result: [T] = []
    if let matched = view as? T {
        result.append(matched)
    }
    for subview in view.subviews {
        result.append(contentsOf: descendantViews(ofType: type, in: subview))
    }
    return result
}

@MainActor private func editField(_ field: NSTextField, text: String) {
    field.stringValue = text
    field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
}
