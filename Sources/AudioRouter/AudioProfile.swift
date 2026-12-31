import Foundation

/// A named set of choices that can be brought back at once.
struct AudioProfile: Codable, Equatable, Identifiable {
    struct Device: Codable, Hashable {
        var uid: String
        /// Remembered so a device that isn't connected can be named.
        var name: String
    }

    enum Microphone: Codable, Hashable {
        case followSystem
        case locked(Device)
    }

    var id = UUID()
    var name: String
    /// Keyed like the app preferences. An app at its defaults is saved too: that's how it was.
    /// Apps that aren't here are left alone.
    var apps: [String: AppPreference] = [:]
    /// nil in profiles from before there was an equalizer: they leave it alone.
    var includesEqualizer: Bool?
    /// nil leaves the microphone alone.
    var microphone: Microphone?
    /// Connecting this output applies the profile.
    var trigger: Device?
}

/// What's saved on disk.
struct ProfileLibrary: Equatable {
    static let version = 1

    var profiles: [AudioProfile] = []
    var lastAppliedID: UUID?
}

extension ProfileLibrary: Codable {
    private enum CodingKeys: CodingKey { case version, profiles, lastAppliedID }

    /// Takes any value, so that one unreadable profile doesn't lose the others.
    private struct Lenient: Decodable {
        let profile: AudioProfile?
        init(from decoder: any Decoder) throws { profile = try? AudioProfile(from: decoder) }
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        profiles = try values.decode([Lenient].self, forKey: .profiles).compactMap(\.profile)
        lastAppliedID = try? values.decodeIfPresent(UUID.self, forKey: .lastAppliedID)
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(Self.version, forKey: .version)
        try values.encode(profiles, forKey: .profiles)
        try values.encodeIfPresent(lastAppliedID, forKey: .lastAppliedID)
    }

    /// Whether saving over `data` would lose something this version can't read.
    static func isFullyReadable(_ data: Data) -> Bool {
        struct Header: Decodable { let version: Int; let profiles: [AudioProfile] }
        return (try? JSONDecoder().decode(Header.self, from: data)).map { $0.version <= version } ?? false
    }
}
