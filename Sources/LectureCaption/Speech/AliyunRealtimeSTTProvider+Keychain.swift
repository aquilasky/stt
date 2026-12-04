import Foundation

extension AliyunRealtimeSTTProvider {
    static func keychainBacked(settings: AliyunRealtimeSettings, usageStore: APIUsageStore? = nil,
                              sessionID: UUID? = nil) -> AliyunRealtimeSTTProvider {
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
            try LocalCredentialsStore.default.loadDashScopeAPIKey()
        }, usageStore: usageStore, sessionID: sessionID)
    }
}
