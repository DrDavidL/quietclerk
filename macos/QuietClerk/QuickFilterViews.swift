import FinderCoreFFI
import SwiftUI

/// Quick Filters in the main window: "Custom…" to save the current search under a name, then
/// every filter in the user's order. Right-click edits or deletes; drag reorders.
struct QuickFiltersSection: View {
    @EnvironmentObject private var store: QuickFilterStore
    /// The search box's text and scope. With the ticked types they prefill a new saved search and
    /// show which filter is active.
    let currentQuery: String
    let currentScope: FinderCore.Scope
    /// The ticked file types.
    let currentExtensions: Set<String>
    let onApply: (QuickFilter) -> Void

    @State private var editing: EditorRequest?

    private struct EditorRequest: Identifiable {
        let id = UUID()
        let filter: QuickFilter
        let isNew: Bool
    }

    /// Dragged filters travel as text with this prefix, so plain text dropped from elsewhere
    /// (such as "pdf", a built-in's id) is ignored.
    private static let dragPrefix = "app.quietclerk.quickfilter:"

    /// The dragged filter's id, if the payload names an existing filter and filters can change.
    private func known(_ payloads: [String]) -> String? {
        guard !store.isUnreadable, let payload = payloads.first, payload.hasPrefix(Self.dragPrefix) else { return nil }
        let id = String(payload.dropFirst(Self.dragPrefix.count))
        return store.filters.contains(where: { $0.id == id }) ? id : nil
    }

    /// The filter after `id` in the current order, or nil when it is last.
    private func next(after id: String) -> String? {
        guard let index = store.filters.firstIndex(where: { $0.id == id }), index + 2 <= store.filters.count
        else { return nil }
        return index + 2 < store.filters.count ? store.filters[index + 2].id : nil
    }

    private func previous(before id: String) -> String? {
        guard let index = store.filters.firstIndex(where: { $0.id == id }), index > 0 else { return nil }
        return store.filters[index - 1].id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Quick Filters")
                .font(.headline)
            FlowLayout(spacing: 6) {
                Button {
                    editing = EditorRequest(
                        filter: QuickFilter(
                            name: "", words: currentQuery, extensions: currentExtensions.sorted(),
                            scope: QuickFilter.Scope(currentScope)),
                        isNew: true)
                } label: {
                    Label("Custom…", systemImage: "plus")
                }
                .buttonStyle(ChipButtonStyle())
                .help("Save a search under a name")
                .disabled(store.isUnreadable)
                // Dropping a filter here moves it to the front.
                .dropDestination(for: String.self) { ids, _ in
                    guard let id = known(ids) else { return false }
                    store.move(id: id, before: store.filters.first?.id)
                    return true
                }

                ForEach(store.filters) { filter in
                    let isActive = QuickFilters.isActive(
                        filter, words: currentQuery, ticked: currentExtensions, scope: QuickFilter.Scope(currentScope))
                    Button {
                        onApply(filter)
                    } label: {
                        Label(filter.name, systemImage: filter.icon)
                    }
                    // Drawn by SwiftUI, not AppKit's NSButton, whose click tracking can swallow
                    // the drag that reorders filters.
                    .buttonStyle(ChipButtonStyle(isActive: isActive))
                    .accessibilityAddTraits(isActive ? .isSelected : [])
                    .help(filter.query)
                    .contextMenu {
                        Group {
                            Button("Edit…") { editing = EditorRequest(filter: filter, isNew: false) }
                            Divider()
                            Button("Move to Front") { store.move(id: filter.id, before: store.filters.first?.id) }
                                .disabled(store.filters.first?.id == filter.id)
                            Button("Move Left") {
                                if let before = previous(before: filter.id) { store.move(id: filter.id, before: before) }
                            }
                            .disabled(previous(before: filter.id) == nil)
                            Button("Move Right") { store.move(id: filter.id, before: next(after: filter.id)) }
                                .disabled(store.filters.last?.id == filter.id)
                            Divider()
                            Button("Delete", role: .destructive) { store.delete(id: filter.id) }
                        }
                        .disabled(store.isUnreadable)
                    }
                    .draggable(Self.dragPrefix + filter.id)
                    .dropDestination(for: String.self) { ids, _ in
                        guard let id = known(ids) else { return false }
                        // Dropped on itself: handled here, so the area around doesn't move it to the end.
                        if id != filter.id { store.move(id: id, before: filter.id) }
                        return true
                    }
                }
            }
            .contentShape(Rectangle())
            // Dropping on empty space moves a filter to the end.
            .dropDestination(for: String.self) { ids, _ in
                guard let id = known(ids) else { return false }
                store.move(id: id, before: nil)
                return true
            }
            if store.isUnreadable {
                Text("Your saved filters couldn't be read, so they can't be changed for now. Settings › Quick Filters can start over.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Right-click a filter to edit or move it, or drag to reorder.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .sheet(item: $editing) { request in
            QuickFilterEditor(
                filter: request.filter,
                isNew: request.isNew,
                onSave: { saved in
                    if request.isNew { store.add(saved) } else { store.update(saved) }
                    editing = nil
                },
                onDelete: request.isNew ? nil : {
                    store.delete(id: request.filter.id)
                    editing = nil
                },
                onCancel: { editing = nil })
        }
    }
}

/// A checkbox for every file type, under the quick filters that tick them in groups.
struct FileTypesSection: View {
    let available: [String]
    @Binding var ticked: Set<String>

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("File Types")
                    .font(.headline)
                Text(ticked.isEmpty ? "None ticked: all types" : "\(ticked.count) ticked")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Untick All") { ticked = [] }
                    .controlSize(.small)
                    .disabled(ticked.isEmpty)
            }
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 58), spacing: 4, alignment: .leading)],
                alignment: .leading, spacing: 4
            ) {
                ForEach(available, id: \.self) { type in
                    Toggle(isOn: Binding(
                        get: { ticked.contains(type) },
                        set: { on in
                            if on { ticked.insert(type) } else { ticked.remove(type) }
                        })
                    ) {
                        Text(type)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .help("Search .\(type) files")
                }
            }
        }
    }
}

extension QuickFilter.Scope {
    init(_ scope: FinderCore.Scope) {
        switch scope {
        case .name: self = .name
        case .content: self = .content
        case .both: self = .both
        }
    }

    var finderScope: FinderCore.Scope {
        switch self {
        case .name: return .name
        case .content: return .content
        case .both: return .both
        }
    }
}

/// Creates or edits a quick filter: a name, words in the search syntax, file types and where to
/// search.
struct QuickFilterEditor: View {
    let isNew: Bool
    let onSave: (QuickFilter) -> Void
    let onDelete: (() -> Void)?
    let onCancel: () -> Void

    @State private var draft: QuickFilter
    @State private var groups: Set<String>
    @State private var otherExtensions: String
    private let typeGroups = QuickFilters.defaults()

    init(
        filter: QuickFilter, isNew: Bool, onSave: @escaping (QuickFilter) -> Void,
        onDelete: (() -> Void)?, onCancel: @escaping () -> Void
    ) {
        self.isNew = isNew
        self.onSave = onSave
        self.onDelete = onDelete
        self.onCancel = onCancel
        _draft = State(initialValue: filter)
        // A type group counts as ticked when all its extensions are in the filter; whatever no
        // ticked group covers is shown as "other extensions".
        // Groups are tried in order and one adding nothing new is skipped, so "All Office" doesn't
        // also tick DOC, PDF, XLS and PPT.
        let chosen = Set(filter.extensions)
        var covered = Set<String>()
        var ticked: [QuickFilter] = []
        for group in QuickFilters.defaults() where !group.extensions.isEmpty {
            let extensions = Set(group.extensions)
            guard extensions.isSubset(of: chosen), !extensions.isSubset(of: covered) else { continue }
            ticked.append(group)
            covered.formUnion(extensions)
        }
        _groups = State(initialValue: Set(ticked.map(\.id)))
        _otherExtensions = State(initialValue: filter.extensions.filter { !covered.contains($0) }.joined(separator: ", "))
    }

    /// The filter as it would be saved.
    private var result: QuickFilter {
        var filter = draft
        filter.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let grouped = typeGroups.filter { groups.contains($0.id) }.flatMap(\.extensions)
        filter.extensions = QuickFilters.normalizedExtensions((grouped + [otherExtensions]).joined(separator: ","))
        return filter
    }

    /// Entries in "Other extensions" that normalization drops, shown so they aren't lost silently.
    private var ignoredExtensions: [String] {
        otherExtensions.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
            .filter { QuickFilters.normalizedExtensions($0).isEmpty }
    }

    private var canSave: Bool {
        !result.name.isEmpty && !result.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "Save a Search" : "Edit Filter")
                .font(.title3.bold())

            Form {
                TextField("Name", text: $draft.name, prompt: Text("e.g. Budget PDFs"))
                TextField("Words", text: $draft.words, prompt: Text("e.g. budget 2026 (optional)"))
                LabeledContent("File types") {
                    VStack(alignment: .leading, spacing: 6) {
                        FlowLayout(spacing: 10) {
                            ForEach(typeGroups) { group in
                                Toggle(group.name, isOn: Binding(
                                    get: { groups.contains(group.id) },
                                    set: { on in
                                        if on { groups.insert(group.id) } else { groups.remove(group.id) }
                                    }))
                                    .toggleStyle(.checkbox)
                            }
                        }
                        TextField("Other extensions", text: $otherExtensions, prompt: Text("e.g. txt, md, csv"))
                        if !ignoredExtensions.isEmpty {
                            Text("Ignored (letters and digits only): \(ignoredExtensions.joined(separator: ", "))")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
                Picker("Search in", selection: $draft.scope) {
                    Text("Current").tag(QuickFilter.Scope?.none)
                    Text("Names").tag(QuickFilter.Scope?.some(.name))
                    Text("Contents").tag(QuickFilter.Scope?.some(.content))
                    Text("Both").tag(QuickFilter.Scope?.some(.both))
                }
                .pickerStyle(.segmented)
                .help("Current keeps whatever the search box is set to")
                LabeledContent("Searches for") {
                    Text(result.isEmpty ? "—" : result.query)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)

            HStack {
                if let onDelete {
                    Button("Delete", role: .destructive, action: onDelete)
                }
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save") { onSave(result) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

/// A small rounded button drawn by SwiftUI (so dragging it works), matching the bordered look.
struct ChipButtonStyle: ButtonStyle {
    var isActive = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isActive
                        ? Color.accentColor.opacity(configuration.isPressed ? 0.4 : 0.25)
                        : Color.primary.opacity(configuration.isPressed ? 0.16 : 0.07)))
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .opacity(isEnabled ? 1 : 0.5)
    }
}

/// Lays its children out left to right, wrapping onto new rows as needed.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        let width = rows.map(\.width).max() ?? 0
        let proposed = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        return CGSize(width: proposed ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = fittedSize(subviews[index], width: bounds.width)
                subviews[index].place(
                    at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    /// A child's natural size, or its size when offered the full row width if it's wider than a
    /// row (a long name then truncates instead of overflowing).
    private func fittedSize(_ subview: LayoutSubview, width: CGFloat) -> CGSize {
        let natural = subview.sizeThatFits(.unspecified)
        guard width.isFinite, natural.width > width else { return natural }
        return subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = fittedSize(subviews[index], width: width)
            let needed = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            if !row.indices.isEmpty && needed > width {
                rows.append(row)
                row = Row()
            }
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}
