import Foundation

@MainActor
final class RoomRecentSearchStore {
    struct History: Equatable {
        var searches: [String] = []
        var enabled: Bool
    }

    @MainActor
    final class Session {
        fileprivate let key: String
        private let defaults: UserDefaults
        private let initiallyEnabled: Bool
        private var active = true

        fileprivate init(key: String, defaults: UserDefaults, initiallyEnabled: Bool) {
            self.key = key
            self.defaults = defaults
            self.initiallyEnabled = initiallyEnabled
        }

        func invalidate() {
            active = false
        }

        func load() -> History? {
            guard active else { return nil }
            let stored = defaults.dictionary(forKey: key)
            let enabled = stored?["enabled"] as? Bool ?? initiallyEnabled
            let searches = stored?["searches"] as? [String] ?? []
            return History(searches: enabled ? searches : [], enabled: enabled)
        }

        func save(_ history: History) {
            guard active else { return }
            let value: [String: Any] = [
                "enabled": history.enabled,
                "searches": history.enabled ? history.searches : []
            ]
            defaults.set(value, forKey: key)
        }
    }

    private let defaults: UserDefaults
    private weak var currentSession: Session?
    private let initiallyDisabledKey = "chat.recentSearch.initiallyDisabled"
    private let pendingDeletionKey = "chat.recentSearch.pendingDeletionAccountID"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func beginSession(accountID: String) -> Session? {
        currentSession?.invalidate()
        guard let key = key(for: accountID) else { return nil }
        migrateLegacySettings()
        let session = Session(
            key: key, defaults: defaults, initiallyEnabled: !defaults.bool(forKey: initiallyDisabledKey)
        )
        currentSession = session
        return session
    }

    func recordConfirmedDeletion(accountID: String) {
        guard key(for: accountID) != nil else { return }
        defaults.set(accountID, forKey: pendingDeletionKey)
        resumePendingDeletion()
    }

    func resumePendingDeletion() {
        guard let accountID = defaults.string(forKey: pendingDeletionKey),
              let key = key(for: accountID) else { return }
        if currentSession?.key == key {
            currentSession?.invalidate()
        }
        migrateLegacySettings()
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: pendingDeletionKey)
    }

    private func key(for accountID: String) -> String? {
        let id = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        return "chat.recentSearch.account." + Data(id.utf8).base64EncodedString()
    }

    private func migrateLegacySettings() {
        guard defaults.object(forKey: "recentSearches") != nil ||
                defaults.object(forKey: "isRecentSearchEnabled") != nil else { return }
        // 기존 검색어에는 소유자가 없으므로 누구에게도 넘기지 않는다.
        if defaults.object(forKey: "isRecentSearchEnabled") as? Bool == false {
            defaults.set(true, forKey: initiallyDisabledKey)
        }
        defaults.removeObject(forKey: "recentSearches")
        defaults.removeObject(forKey: "isRecentSearchEnabled")
    }
}
