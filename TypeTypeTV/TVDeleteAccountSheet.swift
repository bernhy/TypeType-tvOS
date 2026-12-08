import SwiftUI

struct TVAccountDeletionIdentity: Decodable {
    let managedByOidc: Bool
}

struct TVAccountDeletionProfiles: Decodable {
    struct Profile: Decodable { let id: String }
    let profiles: [Profile]
    let activeProfileId: String
}

struct TVAccountDeletionInfo {
    let managedByOidc: Bool
    let profileIDs: Set<String>
    // In-memory only; the verified credential must still be active on submit.
    let token: String
}

enum TVAccountDeletionError: LocalizedError {
    case confirmation, lastAdmin
    var errorDescription: String? {
        switch self {
        case .confirmation: return TVL10n.value("settings.accountDeleteWrong")
        case .lastAdmin: return TVL10n.value("settings.accountDeleteLastAdmin")
        }
    }
}

struct TVDeleteAccountSheet: View {
    let api: TypeTypeAPI
    let onDeleted: (TVAccountDeletionInfo) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var info: TVAccountDeletionInfo?
    @State private var loading = true
    @State private var saving = false
    @State private var confirmation = ""
    @State private var confirming = false
    @State private var failure: String?
    @FocusState private var cancelFocused: Bool

    var body: some View {
        VStack(spacing: 22) {
            Text("settings.accountDeleteTitle").font(.title.bold())
            Text("settings.accountDeleteWarning")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if loading {
                ProgressView("settings.remoteLoading")
            } else if let info {
                if info.managedByOidc {
                    TextField("settings.accountDeleteEmail", text: $confirmation)
                        .textContentType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.emailAddress)
                } else {
                    SecureField("settings.accountDeletePassword", text: $confirmation)
                        .textContentType(.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                }
                Button("settings.accountDeleteTitle", role: .destructive) {
                    confirming = true
                }
                .buttonStyle(.bordered)
                .disabled(saving || confirmation.isEmpty)
            } else if failure == nil {
                Text("settings.accountDeleteUnsupported").foregroundStyle(.secondary)
            }
            if let failure {
                Text(failure).foregroundStyle(.orange).multilineTextAlignment(.center)
            }
            Button("common.cancel") { dismiss() }
                .buttonStyle(.borderedProminent)
                .focused($cancelFocused)
                .disabled(saving)
        }
        .padding(60)
        .frame(maxWidth: 1050)
        .defaultFocus($cancelFocused, true)
        .interactiveDismissDisabled(saving)
        .task {
            do {
                info = try await api.accountDeletionInfo()
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
            loading = false
        }
        .confirmationDialog(TVL10n.value("settings.accountDeleteTitle"), isPresented: $confirming) {
            Button("settings.accountDeleteTitle", role: .destructive) { submit() }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("settings.accountDeleteWarning")
        }
    }

    private func submit() {
        guard let info, !saving, !confirmation.isEmpty else { return }
        let secret = info.managedByOidc
            ? confirmation.trimmingCharacters(in: .whitespacesAndNewlines) : confirmation
        confirmation = ""
        saving = true
        failure = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await api.deleteOwnAccount(info, confirmation: secret)
                onDeleted(info)
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
