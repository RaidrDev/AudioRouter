import SwiftUI

/// One button per profile, and a menu to manage them.
struct ProfilesSection: View {
    @ObservedObject var profiles: ProfileController
    @ObservedObject var microphone: MicrophoneController
    /// The panel's list, with the apps that have paused since it opened.
    let apps: [AppEntry]
    // Not used directly: whether a profile is active, and what it's missing, depends on them.
    @EnvironmentObject private var routing: RoutingManager
    @EnvironmentObject private var systemAudio: SystemAudioController
    @Environment(\.isPanelVisible) private var isPanelVisible

    /// Edited in the panel itself, because opening another window closes it.
    private enum Editing: Equatable { case new, renaming(UUID), deleting(UUID) }
    @State private var shownNoticeID: UUID?
    @State private var editing: Editing?
    @State private var name = ""
    @FocusState private var isNameFocused: Bool

    var body: some View {
        let active = profiles.active
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text("PROFILES")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if !profiles.profiles.isEmpty { manageMenu }
                Button {
                    edit(.new)
                } label: {
                    Label("Save Current…", systemImage: "plus")
                        .font(.system(size: 11, weight: .medium))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!profiles.canSave(apps))
                .help("Save the apps' outputs, volumes and equalizers, and the locked microphone, as a profile")
            }

            if !profiles.canSave(apps) {
                notice("Add an app or pin a microphone to save a profile")
            }

            if !profiles.profiles.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(profiles.profiles) { profile in
                        button(for: profile, isActive: profile.id == active?.id)
                    }
                }
            }

            editor

            if let active, case let missing = profiles.missingDevices(in: active), !missing.isEmpty {
                notice("Not connected: \(missing.joined(separator: ", ")). The rest of “\(active.name)” is applied.")
            } else if let profile = profiles.keptMuted {
                notice("“\(profile.name)” didn't change the microphone because it was muted. Click the profile to change it.")
                    .onChange(of: isPanelVisible ? profile.id : nil, initial: true) { _, id in
                        if let id { shownNoticeID = id }
                    }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .onChange(of: isPanelVisible) { _, visible in
            guard !visible else { return }
            editing = nil
            profiles.dismissNotice(shownFor: shownNoticeID)
            shownNoticeID = nil
        }
    }

    private func notice(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func button(for profile: AudioProfile, isActive: Bool) -> some View {
        Button { profiles.apply(profile.id) } label: {
            HStack(spacing: 5) {
                Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isActive ? Color.accentColor : Color.secondary.opacity(0.5))
                Text(profile.name).lineLimit(1)
                Spacer(minLength: 0)
                if profile.trigger != nil {
                    Image(systemName: "bolt.horizontal.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(isActive ? 0.1 : 0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(profile.trigger.map { "Apply “\(profile.name)”. Applied automatically when \($0.name) connects." } ?? "Apply “\(profile.name)”")
        .accessibilityLabel(profile.name)
        .accessibilityHint(profile.trigger.map { "Applies this profile. Applied automatically when \($0.name) connects." } ?? "Applies this profile")
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .contextMenu { actions(for: profile) }
    }

    private var manageMenu: some View {
        Menu {
            ForEach(profiles.profiles) { profile in
                Menu(profile.name) { actions(for: profile) }
            }
        } label: {
            Text("Manage").font(.system(size: 11))
        }
        .menuStyle(.borderlessButton)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("Manage profiles")
    }

    @ViewBuilder private func actions(for profile: AudioProfile) -> some View {
        Button("Update with Current Settings") { profiles.update(profile.id, apps: apps) }
            .disabled(!profiles.canSave(apps))
        Button("Rename…") { edit(.renaming(profile.id), name: profile.name) }

        Divider()

        Picker("Apply When Connected", selection: Binding(
            get: { profile.trigger?.uid },
            set: { uid in profiles.setTrigger(triggers(for: profile).first { $0.uid == uid }, for: profile.id) }
        )) {
            Text("No Device").tag(String?.none)
            ForEach(triggers(for: profile), id: \.uid) { Text($0.name).tag(Optional($0.uid)) }
        }
        .pickerStyle(.menu)

        Picker("Microphone", selection: Binding(
            get: { profile.microphone }, set: { profiles.setMicrophone($0, for: profile.id) }
        )) {
            Text("Leave as It Is").tag(AudioProfile.Microphone?.none)
            Text("Follow System Input").tag(Optional(AudioProfile.Microphone.followSystem))
            ForEach(microphones(for: profile), id: \.uid) { device in
                Text("Lock to \(device.name)").tag(Optional(AudioProfile.Microphone.locked(device)))
            }
        }
        .pickerStyle(.menu)

        Divider()

        Button("Delete…", role: .destructive) { edit(.deleting(profile.id)) }
    }

    /// The connected outputs, plus the chosen one even if it's away.
    private func triggers(for profile: AudioProfile) -> [AudioProfile.Device] {
        choices(systemAudio.devices.map { .init(uid: $0.uid, name: $0.name) }, chosen: profile.trigger)
    }

    private func microphones(for profile: AudioProfile) -> [AudioProfile.Device] {
        var chosen: AudioProfile.Device?
        if case .locked(let device) = profile.microphone { chosen = device }
        return choices(microphone.devices.map { .init(uid: $0.uid, name: $0.name) }, chosen: chosen)
    }

    /// The saved value replaces the connected one, maybe renamed since, so it shows as selected.
    private func choices(_ connected: [AudioProfile.Device], chosen: AudioProfile.Device?) -> [AudioProfile.Device] {
        guard let chosen else { return connected }
        return connected.filter { $0.uid != chosen.uid } + [chosen]
    }

    // MARK: Editing

    @ViewBuilder private var editor: some View {
        switch editing {
        case nil: EmptyView()
        case .deleting(let id):
            HStack(spacing: 8) {
                Text("Delete “\(profiles.profiles.first { $0.id == id }?.name ?? "")”?")
                    .font(.system(size: 12))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button("Cancel") { editing = nil }
                Button("Delete", role: .destructive) {
                    profiles.delete(id)
                    editing = nil
                }
            }
            .controlSize(.small)
        case .new, .renaming:
            HStack(spacing: 8) {
                TextField("Profile name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($isNameFocused)
                    .onSubmit(commit)
                    .onExitCommand { editing = nil }
                    .onAppear { isNameFocused = true }
                Button("Cancel") { editing = nil }
                Button("Save", action: commit)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.small)
        }
    }

    private func edit(_ change: Editing, name: String = "") {
        self.name = name
        editing = change
        isNameFocused = true
    }

    private func commit() {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        switch editing {
        case .new: profiles.saveCurrent(as: name, apps: apps)
        case .renaming(let id): profiles.rename(id, to: name)
        case .deleting, nil: break
        }
        editing = nil
    }
}
