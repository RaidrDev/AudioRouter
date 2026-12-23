import Foundation

/// What the user chose for one app. Survives quitting either app.
struct AppPreference: Codable, Equatable {
    /// nil means the system's default output.
    var deviceUID: String?
    /// Remembered so the app can name a device that isn't connected.
    var deviceName: String?
    var volume: Float = 1
    var isMuted = false

    var gain: Float { isMuted ? 0 : volume }
    var isDefault: Bool { deviceUID == nil && volume == 1 && !isMuted }
}

/// Per-app preferences in UserDefaults, keyed by bundle ID.
@MainActor
final class AppPreferenceStore {
    static let key = "dev.raidr.audiorouter.appPreferences"
    /// Versions up to 0.2.1 only stored the device (bundle ID → device UID). Still written, so
    /// going back to one of them keeps the routes.
    static let legacyKey = "dev.raidr.audiorouter.assignments"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func load() -> [String: AppPreference] {
        if let data = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([String: AppPreference].self, from: data) {
            return saved
        }
        let legacy = defaults.dictionary(forKey: Self.legacyKey) as? [String: String] ?? [:]
        return legacy.mapValues { AppPreference(deviceUID: $0) }
    }

    func save(_ preferences: [String: AppPreference]) {
        // An ID without a bundle is a process number: meaningless next time.
        let durable = preferences.filter { !$0.key.hasPrefix("pid:") && !$0.value.isDefault }
        guard let data = try? JSONEncoder().encode(durable) else { return }
        defaults.set(data, forKey: Self.key)
        defaults.set(durable.compactMapValues(\.deviceUID), forKey: Self.legacyKey)
    }
}
