import SwiftUI
import AppKit

private struct CacheSearch: Equatable {
    let snapshot: UUID
    let keyword: String
    let selection: Set<String>?
}

struct AppCacheBrowser: View {
    @ObservedObject var model: ScannerViewModel
    let busy: Bool
    @State private var query = ""
    @State private var searchResult: (request: CacheSearch, rows: [AppCacheSource])?
    @State private var kind: CacheSourceKind?
    @State private var descending = true
    @State private var selectedID: String?
    @State private var onlyChecked = false
    @State private var review: CleanupPlan?
    @State private var showWarnings = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        Group {
            if let snapshot = model.appCaches {
                browser(snapshot)
            } else if model.scanningAppCaches {
                ContentUnavailableView {
                    ProgressView().controlSize(.large)
                    Text("正在查找缓存")
                } description: {
                    Text("可以切换页面继续浏览，扫描进度显示在窗口底部。")
                }
            } else {
                ContentUnavailableView {
                    Label("查看应用与库的缓存", systemImage: "square.stack.3d.up")
                } description: {
                    Text("查找已安装应用、内置库和开发工具的缓存。扫描后可按目录勾选，复核后移入废纸篓。")
                } actions: {
                    Button("扫描应用与缓存") { model.scanAppCaches() }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusedSceneValue(\.cleanMacFind) {
            if model.appCaches != nil { searchFocused = true }
        }
        .sheet(item: $review) { plan in
            CleanupReviewSheet(model: model, plan: plan, busy: busy)
        }
        .sheet(isPresented: $showWarnings) {
            CacheWarningsSheet(model: model, busy: busy)
        }
    }

    private func browser(_ snapshot: AppCacheSnapshot) -> some View {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = model.checkedCacheIDs
        let request = CacheSearch(snapshot: snapshot.id, keyword: keyword, selection: onlyChecked ? selected : nil)
        let pending = !keyword.isEmpty && searchResult?.request != request
        let candidates = keyword.isEmpty
            ? (onlyChecked ? snapshot.selectedSources(selected) : snapshot.sources)
            : (pending ? [] : searchResult?.rows ?? [])
        let rows = kind.map { filter in candidates.filter { $0.kind == filter } } ?? candidates
        let ordered = descending ? rows : Array(rows.reversed())
        let source = selectedID.flatMap { id in ordered.first { $0.id == id } } ?? ordered.first
        return VStack(spacing: 0) {
            HSplitView {
                sourceList(snapshot, ordered, active: source?.id)
                    .frame(minWidth: 280, idealWidth: 305, maxWidth: 400)
                if let source {
                    CacheInspector(source: source, snapshot: snapshot, checked: selected, busy: busy, onlyChecked: onlyChecked,
                        select: jump, check: model.setCacheChecked)
                        .id(source.id)
                        .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                } else if pending {
                    ProgressView("正在搜索…")
                        .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("没有匹配的来源", systemImage: "magnifyingglass",
                        description: Text("切换分类或清除搜索条件后再试。"))
                        .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            footer(snapshot, selected)
        }
        .onChange(of: selected.isEmpty) { if selected.isEmpty { onlyChecked = false } }
        .task(id: request) {
            guard !keyword.isEmpty else { searchResult = nil; return }
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) {
                let sources = request.selection.map(snapshot.selectedSources) ?? snapshot.sources
                return sources.filter { !Task.isCancelled && $0.matches(keyword) }
            }
            let matches = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            searchResult = (request, matches)
        }
    }

    private func jump(_ source: AppCacheSource) {
        onlyChecked = false
        query = ""
        kind = source.kind
        selectedID = source.id
    }

    private func sourceList(_ snapshot: AppCacheSnapshot, _ rows: [AppCacheSource], active: String?) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                BrowserSearchField(text: $query, prompt: "搜索应用、库或缓存路径", focus: $searchFocused)
                Picker("来源分类", selection: $kind) {
                    Text("全部").tag(nil as CacheSourceKind?)
                    ForEach(CacheSourceKind.allCases) { Text($0.rawValue).tag(Optional($0)) }
                }
                .pickerStyle(.segmented).labelsHidden()
                HStack {
                    Text("\(rows.count) 项")
                    Spacer()
                    Button {
                        descending.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Text(onlyChecked ? "已选大小" : "缓存大小")
                            Image(systemName: descending ? "chevron.down" : "chevron.up")
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(descending ? "从大到小" : "从小到大")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top], 12)
            .padding(.bottom, 5)
            ScrollViewReader { scroll in
                List(rows, selection: Binding(get: { active }, set: { if let id = $0 { selectedID = id } })) { item in
                    HStack(spacing: 9) {
                        CacheSourceIcon(source: item, size: 29)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name).fontWeight(.medium).lineLimit(1)
                            Text(item.subtitle(snapshot)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 2)
                        if item.locations.contains(where: { model.checkedCacheIDs.contains($0.id) }) {
                            Image(systemName: "checkmark.circle.fill").accessibilityLabel("含已选缓存")
                        }
                        Text(item.usage).font(.callout).monospacedDigit().foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                    .help(item.developer == nil ? item.id : item.name)
                    .tag(item.id)
                }
                .listStyle(.inset)
                .accessibilityLabel("应用与库")
                .onChange(of: active, initial: true) { if let active { scroll.scrollTo(active) } }
                .onChange(of: descending) { if let active { scroll.scrollTo(active) } }
            }
        }
    }

    private func footer(_ snapshot: AppCacheSnapshot, _ selected: Set<String>) -> some View {
        let size = selected.reduce(Int64(0)) { $0 + (snapshot.targets[$1]?.estimatedBytes ?? 0) }
        return HStack(spacing: 12) {
            if selected.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        ForEach(CacheSourceKind.allCases) { key in
                            Text("\(key.rawValue) \(snapshot.counts[key, default: 0])")
                        }
                    }
                    Text("\(snapshot.sources.count) 个来源")
                }
                Text("\(snapshot.warnings.isEmpty ? "缓存合计" : "已统计") \(CleanMacFormat.bytes(snapshot.totalBytes))")
                    .help("共用目录只统计一次，含只读缓存。共用缓存 \(CleanMacFormat.bytes(snapshot.sharedBytes))。")
            } else {
                Toggle("仅看已选", isOn: Binding(get: { onlyChecked }, set: {
                    onlyChecked = $0
                    if $0 { kind = nil; query = "" }
                })).toggleStyle(.checkbox)
                Button("清除选择") { model.setCacheChecked(selected, false) }.disabled(busy)
                Text("已选 \(selected.count) 项 · \(CleanMacFormat.bytes(size))").fontWeight(.medium)
            }
            Spacer(minLength: 2)
            if !snapshot.warnings.isEmpty {
                Button { showWarnings = true } label: {
                    Label("\(snapshot.warnings.count) 处提示", systemImage: "exclamationmark.triangle")
                }.buttonStyle(.plain).foregroundStyle(.orange)
            }
            Button("复核清理…", systemImage: "trash") { review = model.appCachePlan() }
                .buttonStyle(.borderedProminent)
                .disabled(busy || selected.isEmpty)
        }
        .monospacedDigit()
        .font(.callout)
        .padding(.horizontal, 15)
        .padding(.vertical, 12)
        .background(.bar)
    }
}

private struct CacheWarningsSheet: View {
    @ObservedObject var model: ScannerViewModel
    let busy: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        let warnings = model.appCaches?.warnings ?? []
        let groups = Dictionary(grouping: warnings, by: \.issue)
        VStack(alignment: .leading, spacing: 12) {
            Text("缓存扫描提示 · \(warnings.count) 处").font(.title2.bold())
            Text("下列位置不参与清理。合计只包含已读取的内容。").foregroundStyle(.secondary)
            List {
                ForEach(CacheReadIssue.allCases, id: \.self) { issue in
                    if let items = groups[issue] {
                        Section {
                            Text(issue.advice).font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            ForEach(items, id: \.self) { warning in
                                Text(warning.path).font(.callout.monospaced()).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } header: {
                            Text("\(issue.rawValue) · \(items.count)").font(.headline)
                        }
                    }
                }
            }
            .listStyle(.inset)
            HStack {
                Button(copied ? "已复制" : "复制清单", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(warnings.map(\.summary).joined(separator: "\n"), forType: .string)
                }
                Spacer()
                if !model.checkedCacheIDs.isEmpty {
                    Text("重新扫描会清空勾选").font(.caption).foregroundStyle(.secondary)
                }
                Button("重新扫描", systemImage: "arrow.clockwise") {
                    dismiss()
                    model.scanAppCaches()
                }.disabled(busy || !model.canBrowseAppCaches)
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .onChange(of: model.appCaches?.id) { copied = false }
        .padding(20).frame(width: 660, height: 475)
    }
}

private struct CacheInspector: View {
    let source: AppCacheSource
    let snapshot: AppCacheSnapshot
    let checked: Set<String>
    let busy: Bool
    let onlyChecked: Bool
    let select: (AppCacheSource) -> Void
    let check: (Set<String>, Bool) -> Void
    private let palette: [Color] = [.blue, .teal, .purple, .orange, .indigo, .pink]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header
                if !onlyChecked, let hostID = source.hostID, let host = snapshot.byID[hostID] {
                    sectionTitle("所属应用")
                    link(host)
                }
                cacheHeader
                if source.locations.isEmpty {
                    Label(source.warnings.isEmpty ? (source.kind == .framework ? "未发现独立缓存" : "未发现缓存") : "没有可完整读取的缓存",
                          systemImage: "folder")
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 16)
                    if source.hostID != nil {
                        Text("库可能使用所属应用的缓存，可在上方查看应用。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                ForEach(Array(source.locations.enumerated()), id: \.element.id) { index, location in
                    locationRow(location, color: palette[index % palette.count])
                    Divider()
                }
                if !onlyChecked && source.locations.contains(where: \.shared) {
                    Label("共用目录仅计入底部合计，保留原位置。", systemImage: "person.2")
                        .font(.callout).foregroundStyle(.secondary).padding(.top, 10)
                }
                ForEach(source.warnings, id: \.self) { warning in
                    Label(warning.summary, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange).padding(.top, 10)
                        .help(warning.issue.advice)
                }
                if !onlyChecked, let children = snapshot.children[source.id] {
                    sectionTitle("应用内置库 · \(children.count)")
                    ForEach(children) { item in link(item) }
                }
            }
            .padding(22)
        }
    }

    private var header: some View {
        let size = source.size
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                CacheSourceIcon(source: source, size: 52)
                VStack(alignment: .leading, spacing: 4) {
                    Text(source.name).font(.title2.bold()).textSelection(.enabled)
                    Text(source.bundleID.isEmpty ? source.subtitle(snapshot) : source.bundleID)
                        .foregroundStyle(.secondary).font(.callout).textSelection(.enabled)
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(onlyChecked ? CleanMacFormat.bytes(size) : source.usage).font(.title2.weight(.semibold)).monospacedDigit()
                    Text(onlyChecked ? "本项已选" : "独立缓存").font(.caption).foregroundStyle(.secondary)
                }.fixedSize()
            }
            if source.developer == nil {
                HStack(spacing: 8) {
                    Text(source.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(source.id)
                    reveal(source.id)
                }.contextMenu { FileLocationActions(path: source.id) }
            }
            if size > 0 {
                GeometryReader { proxy in
                    let items = source.locations.enumerated().filter { !$0.element.shared && $0.element.size > 0 }
                    let width = max(0, proxy.size.width - CGFloat(items.count - 1) * 2)
                    HStack(spacing: 2) {
                        ForEach(items, id: \.element.id) { index, item in
                            palette[index % palette.count]
                                .frame(width: width * CGFloat(item.size) / CGFloat(size))
                                .help(item.name + " · " + CleanMacFormat.bytes(item.size))
                        }
                    }.clipShape(RoundedRectangle(cornerRadius: 4))
                }.frame(height: 9).accessibilityHidden(true)
            }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.headline).padding(.top, 22).padding(.bottom, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) { Divider() }
    }

    private var cacheHeader: some View {
        let ids = source.selectableIDs
        let all = ids.isSubset(of: checked)
        return HStack {
            Text("缓存位置 · \(source.locations.count)").font(.headline)
            Spacer()
            if !onlyChecked && !ids.isEmpty {
                Button(all ? "取消选择本项" : "全选本项缓存") { check(ids, !all) }
                    .buttonStyle(.link).font(.callout).disabled(busy)
            }
        }
        .padding(.top, 22).padding(.bottom, 10)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func locationRow(_ item: AppCacheLocation, color: Color) -> some View {
        HStack(spacing: 10) {
            Toggle(item.name, isOn: Binding(get: { checked.contains(item.id) }, set: { check([item.id], $0) }))
                .toggleStyle(.checkbox).labelsHidden()
                .disabled(busy || !item.selectable)
                .accessibilityLabel(item.name + " " + item.displayPath)
            Image(systemName: "folder.fill").font(.title2).foregroundStyle(color).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).fontWeight(.medium)
                Text(item.displayPath).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if let reason = item.lockedReason {
                    Label(reason, systemImage: "lock").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Text(item.size == 0 ? (item.lockedReason == nil ? "空目录" : "—") : CleanMacFormat.bytes(item.size))
                .monospacedDigit().fixedSize()
            reveal(item.path)
        }
        .padding(.vertical, 12)
        .contextMenu { FileLocationActions(path: item.path) }
    }

    private func reveal(_ path: String) -> some View {
        Button("在 Finder 中显示", systemImage: "magnifyingglass") {
            NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
        }
        .buttonStyle(.borderless).labelStyle(.iconOnly).help("在 Finder 中显示")
    }

    private func link(_ item: AppCacheSource) -> some View {
        Button { select(item) } label: {
            HStack(spacing: 9) {
                CacheSourceIcon(source: item, size: 24)
                Text(item.name).lineLimit(2)
                Spacer()
                Text(item.usage).font(.callout).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 10)
        }.buttonStyle(.plain)
        .overlay(alignment: .bottom) { Divider() }
    }
}

private extension AppCacheSource {
    func subtitle(_ snapshot: AppCacheSnapshot) -> String {
        if let hostID, let name = snapshot.byID[hostID]?.name { return "内置库 · " + name }
        if system { return kind == .application ? "系统应用" : "系统框架" }
        return kind.rawValue
    }

    var usage: String {
        if size > 0 { return CleanMacFormat.bytes(size) }
        if locations.contains(where: \.shared) { return "共用" }
        if !warnings.isEmpty { return "受限" }
        return kind == .framework ? "无独立缓存" : "无缓存"
    }
}

private struct CacheSourceIcon: View {
    let source: AppCacheSource
    let size: CGFloat
    @State private var icon: NSImage?

    var body: some View {
        Group {
            if let icon {
                Image(nsImage: icon).resizable().scaledToFit()
            } else {
                let symbol = source.developer?.icon ?? (source.kind == .application ? "app" : "shippingbox.fill")
                Image(systemName: symbol)
                    .font(.system(size: size * 0.60))
                    .foregroundStyle(source.kind == .framework ? Color.indigo : Color.accentColor)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: source.id) {
            icon = nil
            guard source.kind == .application else { return }
            let path = source.id
            let image = await Task.detached(priority: .utility) { NSWorkspace.shared.icon(forFile: path) }.value
            if !Task.isCancelled { icon = image }
        }
    }
}
