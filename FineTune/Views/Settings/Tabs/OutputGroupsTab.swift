// FineTune/Views/Settings/Tabs/OutputGroupsTab.swift
// BetterTune: Settings → Output Groups. A group list on the left, the selected group's
// editor on the right (GR-1, GR-6, GR-7, DL-1…DL-7, LN-1…LN-4, §5.3 IO buffer).
import SwiftUI

@MainActor
struct OutputGroupsTab: View {
    @Environment(\.locale) private var locale
    @Bindable var settings: SettingsManager
    @Bindable var audioEngine: AudioEngine

    @State private var selectedID: UUID?
    @State private var pendingDeleteID: UUID?
    @State private var newGroupDraft: GroupDraft?

    private let navigator = SettingsNavigator.shared

    private var groups: [OutputGroup] { audioEngine.outputGroups }
    private var selectedGroup: OutputGroup? { groups.first { $0.id == selectedID } }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 190)

            Divider()

            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            consumeRequestedGroup()
            ensureSelection()
            rememberNames()
            consumeRequestedNewGroup()
        }
        .onChange(of: navigator.requestedGroupID) { _, requested in
            if requested != nil { consumeRequestedGroup() }
        }
        .onChange(of: navigator.requestedNewGroup) { _, requested in
            if requested { consumeRequestedNewGroup() }
        }
        .sheet(item: $newGroupDraft) { draft in
            NewGroupSheet(
                audioEngine: audioEngine,
                draft: draft,
                onCreate: { createGroup($0) },
                onCancel: { newGroupDraft = nil }
            )
        }
        .onChange(of: groups.map(\.id)) { _, _ in ensureSelection() }
        .onChange(of: audioEngine.outputDevices) { _, _ in rememberNames() }
        .onChange(of: selectedID) { _, _ in TestSignalPlayer.shared.stop() }
        .onDisappear { TestSignalPlayer.shared.stop() }
        .confirmationDialog(
            "Delete this group?",
            isPresented: Binding(get: { pendingDeleteID != nil }, set: { if !$0 { pendingDeleteID = nil } }),
            titleVisibility: .visible,
            presenting: pendingDeleteID
        ) { id in
            Button("Delete Group", role: .destructive) { delete(id) }
            Button("Cancel", role: .cancel) {}
        } message: { id in
            Text("\"\(groups.first { $0.id == id }?.name ?? l10n("This group", locale))\" will be removed. Your devices are not affected.")
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $selectedID) {
                ForEach(groups) { group in
                    GroupSidebarRow(group: group, isOn: audioEngine.activeOutputGroup?.id == group.id)
                        .tag(group.id)
                        .contextMenu {
                            Button("Delete Group", role: .destructive) { pendingDeleteID = group.id }
                        }
                }
                .onMove { source, destination in
                    settings.moveOutputGroups(fromOffsets: source, toOffset: destination)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .overlay {
                if groups.isEmpty {
                    Text("No groups yet")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            HStack(spacing: 2) {
                Button(action: presentNewGroup) {
                    Image(systemName: "plus")
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .help("New group")
                .accessibilityLabel("New group")

                Button {
                    pendingDeleteID = selectedID
                } label: {
                    Image(systemName: "minus")
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .disabled(selectedGroup == nil)
                .help("Delete selected group")
                .accessibilityLabel("Delete selected group")

                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if let group = selectedGroup {
            OutputGroupEditor(
                group: group,
                settings: settings,
                audioEngine: audioEngine,
                onDelete: { pendingDeleteID = group.id }
            )
            .id(group.id)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "hifispeaker.2")
                    .font(.system(size: 30))
                    .foregroundStyle(.tertiary)
                Text("Play on several devices at once")
                    .font(.system(size: 13, weight: .semibold))
                Text("A group sends everything you hear to all of its devices and lets you match their timing.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
                Button("New Group", action: presentNewGroup)
                    .controlSize(.regular)
            }
        }
    }

    // MARK: - Actions

    private func presentNewGroup() {
        newGroupDraft = GroupCreation.newDraft(audioEngine, locale)
    }

    private func createGroup(_ draft: GroupDraft) {
        if let id = GroupCreation.create(draft, in: audioEngine) { selectedID = id }
        newGroupDraft = nil
    }

    private func consumeRequestedNewGroup() {
        if navigator.takeRequestedNewGroup() { presentNewGroup() }
    }

    private func delete(_ id: UUID) {
        TestSignalPlayer.shared.stop()
        let index = groups.firstIndex { $0.id == id }
        audioEngine.deleteOutputGroup(id)
        pendingDeleteID = nil
        if selectedID == id {
            let remaining = audioEngine.outputGroups
            selectedID = remaining.isEmpty ? nil : remaining[min(index ?? 0, remaining.count - 1)].id
        }
    }

    private func consumeRequestedGroup() {
        if let requested = navigator.takeRequestedGroupID(), groups.contains(where: { $0.id == requested }) {
            selectedID = requested
        }
    }

    private func ensureSelection() {
        if let selectedID, groups.contains(where: { $0.id == selectedID }) { return }
        selectedID = groups.first?.id
    }

    private func rememberNames() {
        GroupDeviceNames.remember(audioEngine.outputDevices.map { ($0.uid, $0.name) })
    }
}

// MARK: - Sidebar row

private struct GroupSidebarRow: View {
    let group: OutputGroup
    let isOn: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: group.iconSymbol ?? OutputGroup.defaultIconSymbol)
                .symbolRenderingMode(.hierarchical)
                .frame(width: 18)
            Text(group.name)
                .lineLimit(1)
            Spacer(minLength: 0)
            if isOn {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 6, height: 6)
                    .help("On")
                    .accessibilityLabel("On")
            }
        }
    }
}
