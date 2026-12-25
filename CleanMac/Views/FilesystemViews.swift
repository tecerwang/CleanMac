import SwiftUI
import AppKit
import QuickLook

struct SpaceBrowserView: View {
    @ObservedObject var model: ScannerViewModel
    @Binding var page: SpacePage?
    @Binding var recentDirectories: [String]
    let working: Bool
    let chooseFolder: () -> Void
    let scanDirectory: (String) -> Void

    var body: some View {
        HSplitView {
            List(selection: $page) {
                Section("磁盘与文件") {
                    Label("磁盘", systemImage: "internaldrive").tag(SpacePage.volumes)
                    Label("大文件", systemImage: "doc").tag(SpacePage.files)
                    Label("大型目录", systemImage: "folder").tag(SpacePage.folders)
                    Label("疑似应用残留", systemImage: "questionmark.folder").tag(SpacePage.residues)
                    Label("开发库", systemImage: "shippingbox").tag(SpacePage.libraries)
                }
                Section("目录") {
                    ForEach(model.filesystemRows) { entry in
                        directoryRow(entry).tag(SpacePage.directory(entry.path))
                    }
                }
                if !recentDirectories.isEmpty {
                    Section("本窗口最近访问") {
                        ForEach(recentDirectories, id: \.self) { path in
                            Label(path == "/" ? "/" : URL(fileURLWithPath: path).lastPathComponent, systemImage: "clock")
                                .lineLimit(1)
                                .help(path)
                                .tag(SpacePage.directory(path))
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .frame(minWidth: 200, idealWidth: 228, maxWidth: 320)

            detail
                .frame(minWidth: 490, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: page, initial: true) { _, value in
            guard case .directory(let path) = value,
                  !model.filesystemRows.contains(where: { $0.path == path }) else { return }
            recentDirectories.removeAll { $0 == path }
            recentDirectories.insert(path, at: 0)
            if recentDirectories.count > 6 { recentDirectories.removeLast() }
        }
    }

    private func directoryRow(_ entry: DirectoryEntry) -> some View {
        HStack(spacing: 5) {
            Button {
                model.toggleDirectory(entry.path)
            } label: {
                Image(systemName: model.isDirectoryExpanded(entry.path) ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .frame(width: 16, height: 20)
            }
            .buttonStyle(.borderless)
            .disabled(model.directorySize(for: entry.path) == nil)
            .accessibilityLabel(model.isDirectoryExpanded(entry.path) ? "折叠 \(entry.name)" : "展开 \(entry.name)")

            Label(entry.name, systemImage: entry.path == "/" ? "internaldrive" : "folder")
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.leading, CGFloat(min(entry.depth, 12)) * 12)
        .help(entry.path)
    }

    @ViewBuilder
    private var detail: some View {
        switch page ?? .volumes {
        case .volumes:
            volumeList
        case .files:
            rankedItems("大文件", icon: "doc", items: model.result?.largestFiles)
        case .folders:
            rankedItems("大型目录", icon: "folder", items: model.result?.largestFolders)
        case .residues:
            rankedItems("疑似应用残留", icon: "questionmark.folder", items: model.result?.residues)
        case .libraries:
            LibraryQueryView(model: model, working: working)
        case .directory(let path):
            DirectoryDetailView(path: path, children: model.children(for: path), totalSize: model.directorySize(for: path),
                                warning: model.directoryWarning(for: path), revision: model.directoryRevision,
                                working: working, refresh: { scanDirectory(path) },
                                openDirectory: { page = .directory($0) })
                .equatable()
                .id(path)
        }
    }

    private func rankedItems(_ title: String, icon: String, items: [DiskItem]?) -> some View {
        let description = page == .residues
            ? "根据已安装应用和文件路径判断。移动前请查看归属依据。"
            : "显示扫描范围内最多 250 个结果。大小按文件逻辑字节统计。"
        return VStack(alignment: .leading, spacing: 0) {
            BrowserHeader(title: title, detail: description)
            Divider()
            if let items {
                ItemListView(items: items, model: model, working: working,
                             emptyTitle: "没有找到\(title)", emptyIcon: icon)
            } else {
                if model.isRestoringScanCache {
                    ProgressView("正在载入扫描记录…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("尚无扫描结果", systemImage: icon,
                                           description: Text("使用工具栏的「扫描…」选择扫描范围。"))
                }
            }
        }
        .id(page)
    }

    private var volumeList: some View {
        VStack(alignment: .leading, spacing: 0) {
            BrowserHeader(title: "磁盘", detail: "选择磁盘浏览目录，或扫描任意文件夹。") {
                Button("选择文件夹…", systemImage: "folder.badge.plus", action: chooseFolder)
                    .disabled(working)
            }
            Divider()
            if model.volumes.isEmpty {
                ContentUnavailableView("暂无可读取的磁盘", systemImage: "externaldrive")
            } else {
                List(model.volumes) { volume in
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: volume.path == "/" ? "internaldrive.fill" : "externaldrive.fill")
                            .font(.title2)
                            .foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(volume.name).font(.headline)
                            Text("可用 \(CleanMacFormat.bytes(volume.free)) / \(CleanMacFormat.bytes(volume.total))")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            ProgressView(value: volume.usedFraction)
                                .accessibilityLabel("已用比例")
                                .frame(maxWidth: 320)
                        }
                        Spacer()
                        Button("浏览") { page = .directory(volume.path) }
                        Button("扫描") { scanDirectory(volume.path) }
                            .disabled(working)
                    }
                    .padding(.vertical, 8)
                }
                .listStyle(.inset)
            }
        }
    }
}

struct BrowserHeader<Trailing: View>: View {
    let title: String
    let detail: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.title2.weight(.semibold))
                if !detail.isEmpty {
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            trailing
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}

extension BrowserHeader where Trailing == EmptyView {
    init(title: String, detail: String) {
        self.init(title: title, detail: detail) { EmptyView() }
    }
}

private struct DirectoryListingRequest: Equatable {
    let revision: UInt64
    let itemCount: Int
    let query: String
    let order: [KeyPathComparator<DirectoryEntry>]
}

struct DirectoryDetailView: View, Equatable {
    let path: String
    let children: [DirectoryEntry]
    let totalSize: Int64?
    let warning: String?
    let revision: UInt64
    let working: Bool
    let refresh: () -> Void
    let openDirectory: (String) -> Void

    nonisolated static func == (left: Self, right: Self) -> Bool {
        left.path == right.path && left.revision == right.revision && left.working == right.working
            && left.totalSize == right.totalSize && left.warning == right.warning
    }

    @State private var search = ""
    @State private var order = [KeyPathComparator(\DirectoryEntry.size, order: .reverse)]
    @State private var selection: String?
    @State private var preview: URL?
    @State private var derived: [DirectoryEntry]?
    @State private var isFiltering = false
    @FocusState private var searchFocused: Bool

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var needsFiltering: Bool { !query.isEmpty || order != [KeyPathComparator(\DirectoryEntry.size, order: .reverse)] }
    private var visible: [DirectoryEntry] { needsFiltering ? (derived ?? []) : children }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            BrowserHeader(title: path == "/" ? "磁盘根目录" : URL(fileURLWithPath: path).lastPathComponent,
                          detail: totalSize.map { "已统计 \(CleanMacFormat.bytes($0))" } ?? "尚未扫描此目录") {
                Button(totalSize == nil ? "扫描此目录" : "刷新", systemImage: "arrow.clockwise", action: refresh)
                    .disabled(working)
            }
            breadcrumbs
            Divider()
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 9)
            }
            if !children.isEmpty {
                HStack {
                    Spacer()
                    BrowserSearchField(text: $search, prompt: "在此目录中搜索", focus: $searchFocused)
                        .frame(width: 235)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            directoryContent
        }
        .focusedSceneValue(\.cleanMacFind, children.isEmpty ? nil : { searchFocused = true })
        .quickLookPreview($preview)
        .task(id: DirectoryListingRequest(revision: revision, itemCount: children.count, query: query, order: order)) {
            await prepareListing()
        }
    }

    private var breadcrumbs: some View {
        let components = URL(fileURLWithPath: path).pathComponents
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(components.indices, id: \.self) { index in
                    if index > 0 {
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    Button(components[index] == "/" ? "根目录" : components[index]) {
                        let destination = "/" + components.prefix(index + 1).dropFirst().joined(separator: "/")
                        openDirectory(destination)
                    }
                    .buttonStyle(.link)
                    .disabled(index == components.count - 1)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
        }
        .accessibilityLabel("目录路径")
    }

    @ViewBuilder
    private var directoryContent: some View {
        if children.isEmpty {
            if totalSize == nil {
                ContentUnavailableView("尚无目录记录", systemImage: "folder",
                                       description: Text("扫描此目录后，可以浏览已记录的文件和子目录。"))
            } else if warning != nil {
                ContentUnavailableView("没有可读取的内容", systemImage: "exclamationmark.folder")
            } else {
                ContentUnavailableView("目录为空", systemImage: "folder")
            }
        } else if visible.isEmpty {
            if isFiltering || derived == nil && needsFiltering {
                ProgressView("正在筛选目录…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("没有匹配的项目", systemImage: "magnifyingglass",
                                       description: Text("试试其他文件或目录名称。"))
            }
        } else {
            Table(visible, selection: $selection, sortOrder: $order) {
                TableColumn("名称", value: \.name) { item in
                    Label(item.name, systemImage: item.isDirectory ? "folder" : "doc")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.path)
                }
                TableColumn("大小", value: \.size) { item in
                    Text(item.sizeText).monospacedDigit()
                }
                .width(min: 85, ideal: 105, max: 140)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if let item = entry(in: ids) {
                    if item.isDirectory {
                        Button("打开目录") { openDirectory(item.path) }
                    } else {
                        Button("快速查看") { preview = URL(fileURLWithPath: item.path) }
                    }
                    FileLocationActions(path: item.path)
                }
            } primaryAction: { ids in
                if let item = entry(in: ids) { open(item) }
            }
            .onKeyPress(.space) {
                guard let selection, let item = entry(in: [selection]) else { return .ignored }
                preview = URL(fileURLWithPath: item.path)
                return .handled
            }
            .onKeyPress(.return) {
                guard let selection, let item = entry(in: [selection]) else { return .ignored }
                open(item)
                return .handled
            }
        }
    }

    private func entry(in ids: Set<String>) -> DirectoryEntry? {
        guard let id = ids.first else { return nil }
        return visible.first { $0.id == id }
    }

    private func open(_ item: DirectoryEntry) {
        if item.isDirectory { openDirectory(item.path) }
        else { preview = URL(fileURLWithPath: item.path) }
    }

    private func prepareListing() async {
        guard needsFiltering else {
            derived = nil
            isFiltering = false
            return
        }
        isFiltering = true
        let query = query
        let order = order
        let children = children
        if !query.isEmpty {
            try? await Task.sleep(for: .milliseconds(180))
        }
        guard !Task.isCancelled else { return }
        let worker = Task.detached(priority: .userInitiated) {
            var matches = children
            if !query.isEmpty {
                matches = []
                for entry in children {
                    if Task.isCancelled { return [DirectoryEntry]() }
                    if entry.name.localizedCaseInsensitiveContains(query) { matches.append(entry) }
                }
            }
            guard !Task.isCancelled else { return [] }
            return matches.sorted(using: order)
        }
        let filtered = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled else { return }
        derived = filtered
        isFiltering = false
    }
}
