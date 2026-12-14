import SwiftUI

enum TVSubscriptionGroupFilter: Hashable {
    case all, ungrouped, group(String)
}

struct TVSubscriptionGroup: Decodable, Identifiable, Equatable {
    let id: String
    let name: String
    let channelCount: Int
    let hiddenFromAll: Bool?
}

struct TVSubscriptionGroupWrite: Encodable {
    var name: String? = nil
    var hiddenFromAll: Bool? = nil
}

/// Only the explicit management sheet loads the channel membership list.
/// The feed itself asks for its selected server-side group/cursor.
struct TVSubscriptionGroupManager: View {
    let api: TypeTypeAPI
    let onChanged: ([TVSubscriptionGroup]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var groups: [TVSubscriptionGroup] = []
    @State private var channels: [TVSubscription] = []
    @State private var selectedID: String?
    @State private var newName = ""
    @State private var rename = ""
    @State private var loading = true
    @State private var saving = false
    @State private var error: String?
    @State private var confirmDelete = false
    private enum Control: Hashable {
        case close, newName, create, group(String), rename, visibility, delete, channel(String), retry
    }
    @FocusState private var focus: Control?

    private var selected: TVSubscriptionGroup? { groups.first { $0.id == selectedID } }
    private var validName: Bool {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name.utf16.count <= 100
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text("subscriptions.groupsManage").font(.title.bold())
                Spacer()
                Button("common.back") { if !saving { dismiss() } }
                    .buttonStyle(.borderedProminent)
                    .focused($focus, equals: .close)
            }
            HStack(spacing: 24) {
                TextField("subscriptions.groupName", text: $newName)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .newName)
                    .accessibilityIdentifier("subscription-group-new-name")
                    .onSubmit { if validName && !loading { create() } }
                Button("subscriptions.groupCreate") { create() }
                    .buttonStyle(.bordered)
                    .focused($focus, equals: .create)
                    .disabled(loading || !validName)
            }
            .focusSection()
            if loading { ProgressView("settings.remoteLoading") }
            HStack(alignment: .top, spacing: 40) {
                groupList.frame(width: 440)
                if let selected { editor(selected) }
                else { Spacer(minLength: 0) }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            if saving { ProgressView() }
            if let error {
                Text(error).font(.callout).foregroundStyle(.orange)
                Button("common.retry") {
                    guard !saving, !loading else { return }
                    loading = true
                    Task { await reload(publish: false) }
                }
                .buttonStyle(.bordered)
                .focused($focus, equals: .retry)
            }
        }
        .padding(44)
        .frame(width: 1500, height: 850, alignment: .topLeading)
        .tvGlassPopup()
        .defaultFocus($focus, .newName)
        .focusSection()
        .interactiveDismissDisabled(saving)
        .task { await reload(publish: false) }
        .confirmationDialog(TVL10n.value("subscriptions.groupDelete"), isPresented: $confirmDelete) {
            Button("subscriptions.groupDelete", role: .destructive) {
                guard let id = selectedID else { return }
                perform { try await api.deleteSubscriptionGroup(id) }
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("subscriptions.groupDeleteExplanation")
        }
    }

    private var groupList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(groups) { group in
                    Button {
                        selectedID = group.id
                        rename = group.name
                    } label: {
                        HStack {
                            Label(group.name, systemImage: group.hiddenFromAll == true ? "eye.slash" : "folder")
                            Spacer()
                            Text(String(group.channelCount))
                            if group.id == selectedID { Image(systemName: "checkmark") }
                        }
                    }
                    .buttonStyle(.bordered)
                    .focused($focus, equals: .group(group.id))
                }
            }
        }
        .focusSection()
    }

    private func editor(_ group: TVSubscriptionGroup) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            TextField("subscriptions.groupName", text: $rename)
                .autocorrectionDisabled()
                .focused($focus, equals: .rename)
                .accessibilityIdentifier("subscription-group-rename")
                .onSubmit { submitRename(group) }
                .focusSection()
            HStack {
                if let hidden = group.hiddenFromAll {
                    Button {
                        perform { try await api.changeSubscriptionGroup(group.id, hiddenFromAll: !hidden) }
                    } label: {
                        Label(hidden ? "subscriptions.groupShowAll" : "subscriptions.groupHideAll",
                              systemImage: hidden ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.bordered)
                    .focused($focus, equals: .visibility)
                }
                Button("subscriptions.groupDelete", role: .destructive) {
                    if !saving { confirmDelete = true }
                }
                .buttonStyle(.bordered)
                .focused($focus, equals: .delete)
            }
            .focusSection()
            Text("subscriptions.groupChannels").font(.headline)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(channels) { channel in
                        let included = channel.groupIds?.contains(group.id) == true
                        Button {
                            perform {
                                try await api.setSubscriptionGroupMembership(group.id,
                                    channelURL: channel.channelUrl, included: !included)
                            }
                        } label: {
                            HStack {
                                Text(channel.name)
                                Spacer()
                                Image(systemName: included ? "checkmark.circle.fill" : "circle")
                            }
                        }
                        .buttonStyle(.bordered)
                        .focused($focus, equals: .channel(channel.channelUrl))
                    }
                }
            }
            .focusSection()
        }
    }

    private func submitRename(_ group: TVSubscriptionGroup) {
        guard !saving, selectedID == group.id else { return }
        let name = rename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf16.count <= 100 else {
            rename = group.name
            return
        }
        guard name != group.name else { return }
        // The native keyboard's submit action saves once, rather than
        // requiring a second button or sending a write for every keystroke.
        perform { try await api.changeSubscriptionGroup(group.id, name: name) }
    }

    private func create() {
        guard validName, !loading else { return }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        perform {
            let group = try await api.createSubscriptionGroup(name: name)
            selectedID = group.id
            newName = ""
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        guard !saving else { return }
        saving = true
        error = nil
        let scope = api.accountIdentityScope
        Task { @MainActor in
            defer { saving = false }
            do {
                guard api.accountIdentityScope == scope else { return }
                try await action()
                guard api.accountIdentityScope == scope else { return }
                await reload(publish: true)
                if focus == .create && !validName { focus = selectedID.map(Control.group) ?? .newName }
                if focus == .delete && selectedID == nil { focus = .newName }
            } catch { self.error = error.localizedDescription }
        }
    }

    private func reload(publish: Bool) async {
        let scope = api.accountIdentityScope
        defer { loading = false }
        do {
            async let list = api.subscriptionGroups()
            async let membership = api.subscriptionGroupMemberships()
            let (newGroups, newChannels) = try await (list, membership)
            guard !Task.isCancelled, api.accountIdentityScope == scope else { return }
            groups = newGroups
            channels = newChannels.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            if !groups.contains(where: { $0.id == selectedID }) { selectedID = groups.first?.id }
            rename = selected?.name ?? ""
            error = nil
            if publish { onChanged(groups) }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}
