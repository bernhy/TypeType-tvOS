import SwiftUI

/// Native focusable buttons, not a drag gesture that needs a touch screen.
struct TVLibraryLayoutEditor: View {
    let api: TypeTypeAPI
    let saved: TVLibraryLayout
    let onSaved: (TVLibraryLayout) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [TVLibraryLayoutItem]
    @State private var saving = false
    @State private var error: String?

    init(api: TypeTypeAPI, saved: TVLibraryLayout, onSaved: @escaping (TVLibraryLayout) -> Void) {
        self.api = api.boundToCurrentAccount()
        self.saved = saved
        self.onSaved = onSaved
        _rows = State(initialValue: saved.rows)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("library.layoutTitle").font(.title.bold())
            Text("library.layoutHelp").foregroundStyle(TTTheme.muted)
            ForEach(rows) { row in
                HStack(spacing: 20) {
                    Text(title(row.id))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        guard !saving, let i = rows.firstIndex(where: { $0.id == row.id }),
                              canToggle(i) else { return }
                        rows[i].visible.toggle()
                    } label: {
                        Image(systemName: row.visible ? "eye" : "eye.slash")
                    }
                    .accessibilityLabel(Text(LocalizedStringKey(row.visible ? "library.layoutHide" : "library.layoutShow")))
                    Button {
                        move(row.id, by: -1)
                    } label: { Image(systemName: "arrow.up") }
                    .accessibilityLabel("library.layoutUp")
                    Button {
                        move(row.id, by: 1)
                    } label: { Image(systemName: "arrow.down") }
                    .accessibilityLabel("library.layoutDown")
                }
                .buttonStyle(.bordered)
            }
            if let error { Text(error).foregroundStyle(.orange).font(.callout) }
            HStack {
                Button("common.cancel") { if !saving { dismiss() } }.buttonStyle(.bordered)
                Spacer()
                if saving { ProgressView() }
                Button("common.save") { Task { await save() } }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(54)
        .frame(maxWidth: 1050)
        .interactiveDismissDisabled(saving)
    }

    private func title(_ id: String) -> String {
        if id == "playlists" { return TVL10n.value("action.playlists") }
        return TVLibrarySection(rawValue: id)?.title ?? id
    }

    private func canToggle(_ index: Int) -> Bool {
        !rows[index].visible || rows[index].id == "playlists" ||
            rows.contains { $0.id != rows[index].id && $0.id != "playlists" && $0.visible }
    }

    private func move(_ id: String, by offset: Int) {
        guard !saving, let i = rows.firstIndex(where: { $0.id == id }),
              rows.indices.contains(i + offset) else { return }
        let item = rows.remove(at: i)
        rows.insert(item, at: i + offset)
    }

    @MainActor private func save() async {
        guard !saving, api.isCurrentAccount else { return }
        saving = true
        error = nil
        defer { saving = false }
        do {
            let proposal = saved.replacingRows(rows)
            let confirmed = try await api.setLibraryLayout(proposal)
            guard !Task.isCancelled, api.isCurrentAccount else { return }
            guard confirmed == proposal else { throw TypeTypeError.unexpectedResponse }
            onSaved(confirmed)
        } catch is CancellationError {} catch {
            self.error = error.localizedDescription
        }
    }
}
