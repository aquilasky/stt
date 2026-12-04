import Foundation

extension AliyunRealtimeSTTProvider {
    static func localCredentialsBacked(
        settings: AliyunRealtimeSettings,
        usageStore: APIUsageStore? = nil,
        sessionID: UUID? = nil,
        store: LocalCredentialsStore = .default
    ) -> AliyunRealtimeSTTProvider {
        #if DEBUG
        if let fixture = DebugFixtureHarness.makeAliyunProvider(
            settings: settings,
            usageStore: usageStore,
            sessionID: sessionID
        ) {
            return fixture
        }
        #endif
        return AliyunRealtimeSTTProvider(settings: settings, apiKeyLoader: {
            try store.loadDashScopeAPIKey()
        }, usageStore: usageStore, sessionID: sessionID)
    }
}
