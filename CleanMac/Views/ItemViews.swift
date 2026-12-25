import SwiftUI
import AppKit
import QuickLook

struct FileLocationActions: View {
    let path: String

    var body: some View {
        Button("在 Finder 中显示") {
            NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
        }
        Button("复制路径") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        }
    }
}

struct BrowserSearchField: View {
    @Binding var text: String
    let prompt: String
    let focus: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused(focus)
                .onExitCommand { text = ""; focus.wrappedValue = false }
            if !text.isEmpty {
                Button {
                    text = ""
                    focus.wrappedValue = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(focus.wrappedValue ? Color.accentColor : Color.secondary.opacity(0.20), lineWidth: focus.wrappedValue ? 2 : 1)
                .allowsHitTesting(false)
        }
    }
}

private struct ItemListingRequest: Equatable {
    let revision: UInt64
    let cacheStatus: String
    let count: Int
    let query: String
    let order: [KeyPathComparator<DiskItem>]
}

struct ItemListView: View {
    let items: [DiskItem]
    @ObservedObject var model: ScannerViewModel
    let working: Bool
    let emptyTitle: String
    let emptyIcon: String

    @State private var search = ""
    @State private var sortOrder = [KeyPathComparator(\DiskItem.size, order: .reverse)]
    @State private var selectedID: String?
    @State private var preview: URL?
    @State private var pendingTrash: CleanupPlan?
    @State private var derived: [DiskItem]?
    @FocusState private var searchFocused: Bool

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var customized: Bool { !query.isEmpty || sortOrder != [KeyPathComparator(\DiskItem.size, order: .reverse)] }
    private var visible: [DiskItem] { customized ? (derived ?? []) : items }
    private var selected: DiskItem? { visible.first { $0.id == selectedID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !items.isEmpty {
                HStack {
                    Spacer()
                    BrowserSearchField(text: $search, prompt: "搜索名称、路径或来源", focus: $searchFocused)
                        .frame(width: 250)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            if items.isEmpty {
                ContentUnavailableView(emptyTitle, systemImage: emptyIcon)
            } else if visible.isEmpty {
                if derived == nil && customized {
                    ProgressView("正在筛选…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("没有匹配的项目", systemImage: "magnifyingglass",
                                           description: Text("试试其他名称、路径或来源。"))
                }
            } else {
                itemTable
                if let item = selected {
                    Divider()
                    inspector(item)
                }
            }
        }
        .focusedSceneValue(\.cleanMacFind, items.isEmpty ? nil : { searchFocused = true })
        .quickLookPreview($preview)
        .sheet(item: $pendingTrash) { plan in
            CleanupReviewSheet(model: model, plan: plan, busy: working)
        }
        .task(id: ItemListingRequest(revision: model.directoryRevision, cacheStatus: model.cacheStatus, count: items.count,
                                     query: query, order: sortOrder)) {
            await prepareListing()
        }
    }

    private var itemTable: some View {
        Table(visible, selection: $selectedID, sortOrder: $sortOrder) {
            TableColumn("名称", value: \.name) { item in
                Label(item.name, systemImage: item.kind == .file ? "doc" : "folder")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.absolutePath)
            }
            TableColumn("大小", value: \.size) { item in
                Text(item.sizeText).monospacedDigit()
            }
            .width(min: 78, ideal: 100, max: 130)
            TableColumn("来源", value: \.source) { item in
                Text(item.source).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 95, ideal: 135)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let item = visible.first(where: { ids.contains($0.id) }) {
                Button("快速查看") { showPreview(item) }
                FileLocationActions(path: item.absolutePath)
                Divider()
                Button("复核移除…", role: .destructive) { review(item) }
                    .disabled(working || !canMove(item))
            }
        } primaryAction: { ids in
            if let item = visible.first(where: { ids.contains($0.id) }) { showPreview(item) }
        }
        .onKeyPress(.space) {
            guard let selected else { return .ignored }
            showPreview(selected)
            return .handled
        }
    }

    private func inspector(_ item: DiskItem) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(item.absolutePath)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
            if !item.evidence.isEmpty {
                Text(item.evidence).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("快速查看", systemImage: "eye") { showPreview(item) }
                Button("在 Finder 中显示", systemImage: "folder") {
                    NSWorkspace.shared.selectFile(item.absolutePath, inFileViewerRootedAtPath: "")
                }
                Spacer()
                if item.identity == nil {
                    Text("此记录缺少文件标识，请先刷新。").foregroundStyle(.secondary)
                } else if !canMove(item) {
                    Text("系统保护位置").foregroundStyle(.secondary)
                } else {
                    Button("复核移除…", systemImage: "trash", role: .destructive) { review(item) }
                        .disabled(working)
                }
            }
            .font(.callout)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    private func canMove(_ item: DiskItem) -> Bool {
        item.identity != nil && !CleanupEngine.isProtectedPath(item.absolutePath, home: NSHomeDirectory())
    }

    private func showPreview(_ item: DiskItem) {
        preview = URL(fileURLWithPath: item.absolutePath)
    }

    private func review(_ item: DiskItem) {
        guard !working, canMove(item) else { return }
        pendingTrash = model.diskItemPlan(item)
    }

    private func prepareListing() async {
        guard customized else { derived = nil; return }
        let items = items
        let query = query
        let sortOrder = sortOrder
        if !query.isEmpty {
            try? await Task.sleep(for: .milliseconds(160))
        }
        guard !Task.isCancelled else { return }
        let worker = Task.detached(priority: .userInitiated) {
            let matches = query.isEmpty ? items : items.filter {
                $0.name.localizedCaseInsensitiveContains(query) ||
                    $0.path.localizedCaseInsensitiveContains(query) ||
                    $0.source.localizedCaseInsensitiveContains(query)
            }
            return matches.sorted(using: sortOrder)
        }
        let filtered = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled else { return }
        derived = filtered
    }
}
