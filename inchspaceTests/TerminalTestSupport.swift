import XCTest
@testable import inchspace

@MainActor
enum TerminalTestSupport {
    static func makeManager(preferences: TerminalPreferences, testCase: XCTestCase) -> TerminalManager {
        let suiteName = "TerminalTestSupport.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        testCase.addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        return TerminalManager(preferences: preferences, aiSettings: makeSettings(defaults: defaults))
    }

    // Isolating UserDefaults alone still reads the system Keychain during initialization.
    static func makeSettings(defaults: UserDefaults) -> TerminalAISettings {
        TerminalAISettings(defaults: defaults, keyStore: EmptyKeyStore())
    }

    private struct EmptyKeyStore: TerminalAIKeyStore {
        func apiKey(account: String) throws -> String { "" }
        func saveAPIKey(_ key: String, account: String) throws {}
        func deleteAPIKey(account: String) throws {}
    }
}
