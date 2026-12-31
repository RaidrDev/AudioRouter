import Foundation

/// What the user chose for one app. Survives quitting either app.
struct AppPreference: Codable, Equatable {
    /// nil means the system's default output, whichever it is at each moment.
    var deviceUID: String?
    /// Remembered so the app can name a device that isn't connected.
    var deviceName: String?
    /// Remembered so the app can be listed while it isn't running.
    var appName: String?
    var volume: Float = 1
    var isMuted = false
    /// Added by hand, so it stays in the list even without any change.
    var isPinned = false
    var equalizer = EqualizerSettings()

    var gain: Float { isMuted ? 0 : volume }
    /// Whether AudioRouter has to touch this app's sound at all.
    var needsRoute: Bool { deviceUID != nil || gain != 1 || equalizer.isActive }
    /// Nothing worth remembering.
    var isDefault: Bool { deviceUID == nil && volume == 1 && !isMuted && !isPinned && equalizer == EqualizerSettings() }
}

extension AppPreference {
    /// Every field is optional on disk, so adding one never discards what was saved before.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        deviceUID = try values.decodeIfPresent(String.self, forKey: .deviceUID)
        deviceName = try values.decodeIfPresent(String.self, forKey: .deviceName)
        appName = try values.decodeIfPresent(String.self, forKey: .appName)
        volume = try values.decodeIfPresent(Float.self, forKey: .volume) ?? 1
        isMuted = try values.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        isPinned = try values.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        equalizer = try values.decodeIfPresent(EqualizerSettings.self, forKey: .equalizer) ?? EqualizerSettings()
    }
}

/// Where an app plays while the device chosen for it isn't connected.
enum FallbackOutput: Codable, Hashable {
    case systemDefault
    case device(uid: String, name: String)
    /// Nowhere: for people who would rather miss a sound than hear it on the speakers.
    case silence
}

/// Per-app preferences in UserDefaults, keyed by bundle ID.
@MainActor
final class AppPreferenceStore {
    static let key = "dev.raidr.audiorouter.appPreferences"
    static let fallbackKey = "dev.raidr.audiorouter.fallbackOutput"
    static let microphoneKey = "dev.raidr.audiorouter.microphone"
    static let softwareVolumesKey = "dev.raidr.audiorouter.softwareVolumes"
    static let volumeKeysKey = "dev.raidr.audiorouter.volumeKeys"
    static let profilesKey = "dev.raidr.audiorouter.profiles"
    /// Profiles this version couldn't read, as they were before saving over them.
    static let unreadableProfilesKey = "dev.raidr.audiorouter.profiles.unreadable"
    /// Versions up to 0.2.1 only stored the device (bundle ID → device UID). Still written, so
    /// going back to one of them keeps the routes.
    static let legacyKey = "dev.raidr.audiorouter.assignments"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func load() -> [String: AppPreference] {
        let saved = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: AppPreference].self, from: $0) } ?? [:]
        guard let legacy = defaults.dictionary(forKey: Self.legacyKey) as? [String: String] else { return saved }
        // Both are always saved together. If they disagree, an older version changed the routes since.
        var preferences = saved
        for id in Set(saved.keys).union(legacy.keys) where legacy[id] != saved[id]?.deviceUID {
            var preference = saved[id] ?? AppPreference()
            preference.deviceUID = legacy[id]
            preference.deviceName = nil
            preferences[id] = preference.isDefault ? nil : preference
        }
        return preferences
    }

    func save(_ preferences: [String: AppPreference]) {
        // An ID without a bundle is a process number: meaningless next time.
        let durable = preferences.filter { !$0.key.hasPrefix("pid:") && !$0.value.isDefault }
        guard let data = try? JSONEncoder().encode(durable) else { return }
        defaults.set(data, forKey: Self.key)
        defaults.set(durable.compactMapValues(\.deviceUID), forKey: Self.legacyKey)
    }

    func loadFallback() -> FallbackOutput {
        defaults.data(forKey: Self.fallbackKey).flatMap { try? JSONDecoder().decode(FallbackOutput.self, from: $0) } ?? .systemDefault
    }

    func saveFallback(_ fallback: FallbackOutput) {
        defaults.set(try? JSONEncoder().encode(fallback), forKey: Self.fallbackKey)
    }

    func loadMicrophone() -> MicrophoneController.Preference {
        defaults.data(forKey: Self.microphoneKey).flatMap {
            try? JSONDecoder().decode(MicrophoneController.Preference.self, from: $0)
        } ?? .init()
    }

    func saveMicrophone(_ preference: MicrophoneController.Preference) {
        defaults.set(try? JSONEncoder().encode(preference), forKey: Self.microphoneKey)
    }

    /// Keyed by device UID, connected or not.
    func loadSoftwareVolumes() -> [String: SoftwareVolume] {
        defaults.data(forKey: Self.softwareVolumesKey).flatMap {
            try? JSONDecoder().decode([String: SoftwareVolume].self, from: $0)
        } ?? [:]
    }

    func saveSoftwareVolumes(_ volumes: [String: SoftwareVolume]) {
        guard let data = try? JSONEncoder().encode(volumes.filter { !$0.value.isDefault }) else { return }
        defaults.set(data, forKey: Self.softwareVolumesKey)
    }

    func loadUsesVolumeKeys() -> Bool { defaults.object(forKey: Self.volumeKeysKey) as? Bool ?? false }
    func saveUsesVolumeKeys(_ enabled: Bool) { defaults.set(enabled as Any, forKey: Self.volumeKeysKey) }

    func loadProfiles() -> ProfileLibrary {
        defaults.data(forKey: Self.profilesKey).flatMap { try? JSONDecoder().decode(ProfileLibrary.self, from: $0) } ?? .init()
    }

    func saveProfiles(_ library: ProfileLibrary) {
        guard let data = try? JSONEncoder().encode(library) else { return }
        if let old = defaults.data(forKey: Self.profilesKey), !ProfileLibrary.isFullyReadable(old) {
            defaults.set(old, forKey: Self.unreadableProfilesKey)
        }
        defaults.set(data, forKey: Self.profilesKey)
    }
}
