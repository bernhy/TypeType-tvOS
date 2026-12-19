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
    @FocusState private var focusedControl: Control?
    private enum Control: Hashable {
        case visibility(String), up(String), down(String), cancel, save
    }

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
                            .frame(minWidth: 70)
                    }
                    .accessibilityLabel(Text(LocalizedStringKey(row.visible ? "library.layoutHide" : "library.layoutShow")))
                    .accessibilityIdentifier("library-layout-visibility-\(row.id)")
                    .focused($focusedControl, equals: .visibility(row.id))
                    Button {
                        move(row.id, by: -1)
                    } label: {
                        Image(systemName: "arrow.up").frame(minWidth: 70)
                    }
                    .accessibilityLabel("library.layoutUp")
                    .accessibilityIdentifier("library-layout-up-\(row.id)")
                    .focused($focusedControl, equals: .up(row.id))
                    Button {
                        move(row.id, by: 1)
                    } label: {
                        Image(systemName: "arrow.down").frame(minWidth: 70)
                    }
                    .accessibilityLabel("library.layoutDown")
                    .accessibilityIdentifier("library-layout-down-\(row.id)")
                    .focused($focusedControl, equals: .down(row.id))
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity, alignment: .leading)
                // The whole row forms a native navigation region, including
                // the horizontal gap before the action buttons.
                .focusSection()
            }
            if let error { Text(error).foregroundStyle(.orange).font(.callout) }
            HStack(spacing: 20) {
                if saving { ProgressView() }
                Spacer()
                // Both footer controls sit below the action columns, not
                // on opposite edges of the sheet. Up from either one has
                // a nearby native focus target in the last row.
                Button {
                    if !saving { dismiss() }
                } label: {
                    Text("common.cancel").frame(minWidth: 120)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("library-layout-cancel")
                .focused($focusedControl, equals: .cancel)
                Button {
                    Task { await save() }
                } label: {
                    Text("common.save").frame(minWidth: 120)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("library-layout-save")
                .focused($focusedControl, equals: .save)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .focusSection()
        }
        .defaultFocus($focusedControl, rows.first.map { Control.visibility($0.id) } ?? .cancel)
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
            #if DEBUG
            if api.origin.host == "preview.invalid" {
                onSaved(proposal)
                return
            }
            #endif
            let confirmed = try await api.setLibraryLayout(proposal)
            guard !Task.isCancelled, api.isCurrentAccount else { return }
            guard confirmed == proposal else { throw TypeTypeError.unexpectedResponse }
            onSaved(confirmed)
        } catch is CancellationError {} catch {
            self.error = error.localizedDescription
        }
    }
}
