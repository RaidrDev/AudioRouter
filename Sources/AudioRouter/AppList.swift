import AppKit
import UniformTypeIdentifiers

/// Shared by the panel and Settings so a paused app stays in profile updates.
struct PanelAppList {
    var listedIDs: Set<String> = []

    @MainActor
    func entries(processes: [AudioProcess], preferences: [String: AppPreference]) -> [AppEntry] {
        AppEntry.list(processes: processes, preferences: preferences, keeping: listedIDs)
    }
}

/// One row of the panel's app list.
struct AppEntry: Identifiable, Hashable {
    let id: String
    let name: String
    let bundleURL: URL?
    let isPlaying: Bool

    /// Apps that are playing, then the ones with settings, running or not. Those in `keeping`
    /// stay for as long as they run, so a row never goes away while someone is using it.
    @MainActor
    static func list(processes: [AudioProcess], preferences: [String: AppPreference], keeping: Set<String> = [],
                     locate: @MainActor (String) -> URL? = AppCatalog.url(for:)) -> [AppEntry] {
        let running = processes.filter { $0.kind == .app && ($0.isRunningAudio || preferences[$0.id] != nil || keeping.contains($0.id)) }
            .map { AppEntry(id: $0.id, name: $0.name, bundleURL: $0.bundleURL, isPlaying: $0.isRunningAudio) }
        let runningIDs = Set(processes.map(\.id))
        let absent = preferences.compactMap { id, preference -> AppEntry? in
            // A process number means nothing once the process is gone.
            guard !runningIDs.contains(id), !id.hasPrefix("pid:") else { return nil }
            let url = locate(id)
            let name = preference.appName ?? url?.deletingPathExtension().lastPathComponent ?? id
            return AppEntry(id: id, name: name, bundleURL: url, isPlaying: false)
        }
        return (running + absent).sorted { lhs, rhs in
            if lhs.isPlaying != rhs.isPlaying { return lhs.isPlaying }
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }
}

/// Apps that can be given a device before they play anything.
@MainActor
enum AppCatalog {
    struct Choice: Identifiable, Hashable {
        /// The same key an `AudioProcess` of this app gets.
        let id: String
        let name: String
    }

    private static var locations: [String: URL] = [:]

    static func url(for id: String) -> URL? {
        if let known = locations[id] { return known }
        let url = id.hasPrefix("/") ? URL(fileURLWithPath: id) : NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        locations[id] = url
        return url
    }

    /// Apps with a Dock icon that are open right now.
    static func openApps(excluding ids: Set<String>) -> [Choice] {
        let choices = NSWorkspace.shared.runningApplications.compactMap { app -> Choice? in
            guard app.activationPolicy == .regular, app.processIdentifier != getpid(),
                  let id = app.bundleIdentifier, !ids.contains(id), let name = app.localizedName
            else { return nil }
            return Choice(id: id, name: name)
        }
        return Set(choices).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func chooseApp(completion: @escaping @MainActor (Choice) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.message = String(localized: "Choose an app to set up before it plays.")
        panel.prompt = String(localized: "Add")
        NSApp.activate()
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated { completion(choice(at: url)) }
        }
    }

    static func choice(at url: URL) -> Choice {
        let bundle = Bundle(url: url)
        let name = FileManager.default.displayName(atPath: url.path)
        return Choice(id: bundle?.bundleIdentifier ?? url.path, name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name)
    }
}
