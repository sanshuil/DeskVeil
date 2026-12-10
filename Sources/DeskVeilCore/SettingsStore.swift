import Foundation

public final class SettingsStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let settingsKey = "com.deskveil.settings.v1"
    private let passwordKey = "com.deskveil.password.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func loadSettings() -> DeskVeilSettings {
        guard let data = defaults.data(forKey: settingsKey),
              let decoded = try? JSONDecoder().decode(DeskVeilSettings.self, from: data) else {
            return DeskVeilSettings()
        }
        return decoded
    }

    public func saveSettings(_ settings: DeskVeilSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: settingsKey)
        }
    }

    private let dismissedKey = "com.deskveil.dismissedSessions.v1"

    /// Sessions the user cleared from the lock screen. Persisted so a card does not reappear
    /// after an app restart (the watcher re-derives every session from disk on launch).
    public func loadDismissedSessions() -> [String: Date] {
        guard let data = defaults.data(forKey: dismissedKey),
              let decoded = try? JSONDecoder().decode([String: Date].self, from: data) else {
            return [:]
        }
        return decoded
    }

    public func saveDismissedSessions(_ sessions: [String: Date]) {
        if sessions.isEmpty {
            defaults.removeObject(forKey: dismissedKey)
            return
        }
        if let data = try? JSONEncoder().encode(sessions) {
            defaults.set(data, forKey: dismissedKey)
        }
    }

    public func loadPasswordRecord() -> PasswordHashRecord? {
        guard let data = defaults.data(forKey: passwordKey),
              let decoded = try? JSONDecoder().decode(PasswordHashRecord.self, from: data) else {
            return nil
        }
        return decoded
    }

    public func savePassword(_ password: String) {
        if password.isEmpty {
            defaults.removeObject(forKey: passwordKey)
            return
        }
        let record = PasswordHasher.makeRecord(password: password)
        if let data = try? JSONEncoder().encode(record) {
            defaults.set(data, forKey: passwordKey)
        }
    }

    public func verifyPassword(_ password: String) -> Bool {
        guard let record = loadPasswordRecord() else {
            // If no password configured yet, allow unlocking with empty or any confirmation
            return true
        }
        return PasswordHasher.verify(password: password, against: record)
    }

    public var hasPassword: Bool {
        loadPasswordRecord() != nil
    }
}
