import Foundation
import Testing
@testable import LectureCaption

private struct IsolatedPersistenceFixture {
    let domain: String
    let preferences: UserDefaults
    let directory: URL
    let credentialsFileURL: URL
    let credentialsStore: LocalCredentialsStore

    @MainActor func makeAppState() -> AppState {
        AppState(
            sessionHistoryStore: LocalSessionHistoryStore(fileURL: directory.appendingPathComponent("Sessions.json")),
            apiUsageStore: APIUsageStore(fileURL: directory.appendingPathComponent("APIUsage.json")),
            listeningPreferences: preferences,
            credentialsStore: credentialsStore
        )
    }

    func cleanup() {
        preferences.removePersistentDomain(forName: domain)
        try? FileManager.default.removeItem(at: directory)
    }
}

private func makePersistenceFixture() throws -> IsolatedPersistenceFixture {
    let domain = "usage-config-test-\(UUID())"
    let preferences = try #require(UserDefaults(suiteName: domain))
    let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent(domain)
    let credentialsFileURL = directory.appendingPathComponent("LocalCredentials.json")
    return IsolatedPersistenceFixture(
        domain: domain,
        preferences: preferences,
        directory: directory,
        credentialsFileURL: credentialsFileURL,
        credentialsStore: LocalCredentialsStore(fileURL: credentialsFileURL)
    )
}

@Test func localCredentialsStoreClearsDeepSeekKeyWhilePreservingDashScopeKey() throws {
    let fixture = try makePersistenceFixture()
    defer { fixture.cleanup() }

    // Clearing when no credentials file exists must be a no-op without creating an empty file.
    try fixture.credentialsStore.clearDeepSeekAPIKey()
    #expect(!FileManager.default.fileExists(atPath: fixture.credentialsFileURL.path))

    try fixture.credentialsStore.saveDashScopeAPIKey("dashscope-fixture-value")
    try fixture.credentialsStore.saveDeepSeekAPIKey("deepseek-fixture-value")
    try fixture.credentialsStore.clearDeepSeekAPIKey()

    #expect(try fixture.credentialsStore.loadDashScopeAPIKey() == "dashscope-fixture-value")
    #expect(try fixture.credentialsStore.loadDeepSeekAPIKey() == nil)
    let rawContents = try String(contentsOf: fixture.credentialsFileURL, encoding: .utf8)
    #expect(!rawContents.contains("deepseek-fixture-value"))
    #expect(rawContents.contains("dashscope-fixture-value"))
}

@Test func localCredentialsStorePreservesInvalidFileOnClearFailure() throws {
    let fixture = try makePersistenceFixture()
    defer { fixture.cleanup() }

    try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
    let corruptPayload = Data("{corrupt-credentials-evidence}".utf8)
    try corruptPayload.write(to: fixture.credentialsFileURL)

    #expect(throws: Error.self) {
        try fixture.credentialsStore.clearDeepSeekAPIKey()
    }
    #expect(try Data(contentsOf: fixture.credentialsFileURL) == corruptPayload)
}

@MainActor @Test func apiAndSessionPreferencesPersistImmediatelyBeforeSpeaking() throws {
    let fixture = try makePersistenceFixture()
    defer { fixture.cleanup() }
    let otherDomain = "usage-config-other-\(UUID())"
    let otherPreferences = try #require(UserDefaults(suiteName: otherDomain))
    defer { otherPreferences.removePersistentDomain(forName: otherDomain) }

    let initial = fixture.makeAppState()
    #expect(initial.aliyunWorkspaceID.isEmpty)
    #expect(initial.aliyunRegion == .singapore)
    #expect(initial.autoPauseInterval == 30)

    initial.aliyunWorkspaceID = "  ws-lecture-2027  "
    initial.aliyunRegion = .beijing
    initial.autoPauseInterval = nil

    let reloadedDisabled = fixture.makeAppState()
    #expect(reloadedDisabled.aliyunWorkspaceID == "ws-lecture-2027")
    #expect(reloadedDisabled.aliyunRegion == .beijing)
    #expect(reloadedDisabled.autoPauseInterval == nil)

    reloadedDisabled.autoPauseInterval = 15
    #expect(fixture.makeAppState().autoPauseInterval == 15)

    reloadedDisabled.autoPauseInterval = 60
    #expect(fixture.makeAppState().autoPauseInterval == 60)

    // Verify isolation from other UserDefaults domains.
    let unrelated = AppState(
        sessionHistoryStore: LocalSessionHistoryStore(fileURL: fixture.directory.appendingPathComponent("OtherSessions.json")),
        apiUsageStore: APIUsageStore(fileURL: fixture.directory.appendingPathComponent("OtherAPIUsage.json")),
        listeningPreferences: otherPreferences,
        credentialsStore: LocalCredentialsStore(fileURL: fixture.directory.appendingPathComponent("OtherCredentials.json"))
    )
    #expect(unrelated.aliyunWorkspaceID.isEmpty)
    #expect(unrelated.aliyunRegion == .singapore)
    #expect(unrelated.autoPauseInterval == 30)
}

@MainActor @Test func appStateTracksSavedCredentialStatusAndClearsDeepSeekKey() throws {
    let fixture = try makePersistenceFixture()
    defer { fixture.cleanup() }

    let emptyState = fixture.makeAppState()
    #expect(!emptyState.hasSavedDashScopeAPIKey)
    #expect(!emptyState.hasSavedDeepSeekAPIKey)
    #expect(emptyState.captureError == nil)

    try fixture.credentialsStore.saveDashScopeAPIKey("dashscope-saved-fixture")
    try fixture.credentialsStore.saveDeepSeekAPIKey("deepseek-saved-fixture")

    let loadedState = fixture.makeAppState()
    #expect(loadedState.hasSavedDashScopeAPIKey)
    #expect(loadedState.hasSavedDeepSeekAPIKey)

    loadedState.deepSeekAPIKey = "pending-draft-key"
    loadedState.clearSavedDeepSeekAPIKey()

    #expect(loadedState.deepSeekAPIKey.isEmpty)
    #expect(!loadedState.hasSavedDeepSeekAPIKey)
    #expect(loadedState.hasSavedDashScopeAPIKey)
    #expect(try fixture.credentialsStore.loadDeepSeekAPIKey() == nil)
    #expect(try fixture.credentialsStore.loadDashScopeAPIKey() == "dashscope-saved-fixture")

    let reloadedAfterClear = fixture.makeAppState()
    #expect(reloadedAfterClear.hasSavedDashScopeAPIKey)
    #expect(!reloadedAfterClear.hasSavedDeepSeekAPIKey)
}

@MainActor @Test func appStateReportsCorruptCredentialsFileWithoutOverwritingIt() throws {
    let fixture = try makePersistenceFixture()
    defer { fixture.cleanup() }

    try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
    let corruptPayload = Data("{bad-json-credentials}".utf8)
    try corruptPayload.write(to: fixture.credentialsFileURL)

    let state = fixture.makeAppState()
    #expect(!state.hasSavedDashScopeAPIKey)
    #expect(!state.hasSavedDeepSeekAPIKey)
    #expect(state.captureError?.contains("无法读取本机 API 配置文件") == true)
    #expect(try Data(contentsOf: fixture.credentialsFileURL) == corruptPayload)
}

@Test func aliyunRealtimeProviderLocalCredentialsBackedFactoryExists() {
    let fixtureURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("aliyun-factory-\(UUID()).json")
    let store = LocalCredentialsStore(fileURL: fixtureURL)
    let provider = AliyunRealtimeSTTProvider.localCredentialsBacked(
        settings: AliyunRealtimeSettings(workspaceID: "ws-fixture", region: .singapore),
        store: store
    )
    let translationProvider = DeepSeekTranslationProvider.localCredentialsBacked(store: store)
    _ = (provider, translationProvider)
}
