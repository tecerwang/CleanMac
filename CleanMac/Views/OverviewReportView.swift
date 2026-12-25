import SwiftUI
import AppKit

struct OverviewReportView: View {
    @ObservedObject var scanner: ScannerViewModel
    @ObservedObject var model: OverviewReportViewModel
    @State private var lifetime: OverviewLifetime = .persistent
    @State private var exportLatestDirectory = false
    @State private var agentHandoff: AgentAnalysisHandoff?
    @State private var pendingTrash: PendingTrash?
    @State private var pendingAnalysis: URL?
    @State private var filter = FindingFilter.all
    @State private var query = ""

    private enum FindingFilter: String, CaseIterable, Identifiable {
        case all = "全部", review = "待复核", unknown = "未知归属", retain = "保留"
        var id: Self { self }

        func includes(_ finding: OverviewFinding) -> Bool {
            switch self {
            case .all: true
            case .review: finding.disposition == "review"
            case .unknown: finding.disposition == "unknown"
            case .retain: finding.disposition == "retain"
            }
        }
    }

    private struct PendingTrash: Identifiable {
        let id = UUID()
        let finding: OverviewFinding
        let directory: URL
    }

    private var busy: Bool { model.isBusy || scanner.isScanning || scanner.isCleaning }
    private var refresh: DiskRefreshCompletion? {
        guard let refresh = scanner.completedDiskRefresh, refresh.refreshedRoot != nil else { return nil }
        return refresh
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            status
            if let artifact = model.selected {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        summary(artifact)
                        if let analysis = artifact.analysis {
                            analysisResults(analysis, for: artifact)
                        } else {
                            ContentUnavailableView {
                                Label("概述已就绪", systemImage: "doc.text.magnifyingglass")
                            } description: {
                                Text("分析应用、服务与进程证据，查看文件归属。")
                            } actions: {
                                Button("分析概述", systemImage: "magnifyingglass") { model.analyze(in: artifact.directory) }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(busy)
                            }
                        }
                    }.padding(24)
                }
            } else if model.isLoadingCatalog {
                ProgressView("查找已保存的概述…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("没有概述", systemImage: "doc.text",
                    description: Text("用已有扫描结果生成概述，或打开本机已保存的概述文件夹。"))
            }
        }
        .navigationTitle("报告")
        .task { model.loadCatalog() }
        .onChange(of: model.selectedID) { _, _ in
            filter = .all
            query = ""
        }
        .sheet(item: $agentHandoff) { handoff in
            AgentAnalysisHandoffSheet(handoff: handoff, dismiss: { agentHandoff = nil })
        }
        .sheet(item: $pendingTrash) { pending in
            reviewSheet(pending)
        }
        .confirmationDialog("重新分析此概述？", isPresented: Binding(
            get: { pendingAnalysis != nil },
            set: { if !$0 { pendingAnalysis = nil } }
        ), titleVisibility: .visible, presenting: pendingAnalysis) { directory in
            Button("重新分析") { if !busy { model.analyze(in: directory) } }
            Button("取消", role: .cancel) { pendingAnalysis = nil }
        } message: { _ in
            Text("将使用概述中的现有证据生成一份新分析，历史结果会保留。需要观察当前进程时，请生成新的概述。")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("概述与归属分析").font(.title.bold())
                Spacer()
                Button("打开概述…", systemImage: "folder", action: openFolder)
                    .disabled(busy)
            }

            HStack(spacing: 12) {
                Picker("保存方式", selection: $lifetime) {
                    ForEach(OverviewLifetime.allCases) { Text($0.rawValue).tag($0) }
                }.fixedSize()
                if let path = refresh?.refreshedRoot {
                    Picker("范围", selection: $exportLatestDirectory) {
                        Text("全部缓存").tag(false)
                        Text("最近刷新的目录").tag(true)
                    }
                    .fixedSize()
                    .help(path)
                }
                Button("生成概述", systemImage: "doc.badge.plus") {
                    model.generate(cache: scanner.overviewCache(), lifetime: lifetime,
                        refresh: exportLatestDirectory ? refresh : nil)
                }
                .buttonStyle(.borderedProminent)
                .disabled(scanner.overviewCache() == nil)
                .help(scanner.overviewCache() == nil ? "先在空间浏览中扫描目录" : "从已有扫描记录导出")
            }.disabled(busy)

            if !model.catalog.isEmpty {
                Picker("已有概述", selection: Binding(get: { model.selectedID }, set: { model.select($0) })) {
                    if model.selectedID == nil { Text("选择概述").tag(String?.none) }
                    ForEach(model.catalog) { entry in
                        let count = entry.recordCount.map { " · \($0.formatted()) 条" } ?? ""
                        Text("\(entry.date.formatted()) · \(entry.lifetime)\(count)")
                            .tag(Optional(entry.id))
                    }
                }.disabled(busy)
            }
        }.padding(20)
    }

    @ViewBuilder
    private var status: some View {
        if let message = model.message {
            Label(message, systemImage: "exclamationmark.circle")
                .foregroundStyle(.orange)
                .textSelection(.enabled)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
        } else if let audit = model.latestTrash {
            HStack {
                Label(audit.message, systemImage: "trash")
                    .textSelection(.enabled)
                Spacer()
                if let path = audit.trashPath {
                    Button("在废纸篓中显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        } else if !model.isBusy, !model.phase.isEmpty {
            Text(model.phase)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
        }
    }

    private func summary(_ artifact: OverviewArtifact) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("\(artifact.manifest.recordCount.formatted()) 条记录", systemImage: "doc.text")
                    .font(.headline)
                Spacer()
                Button("在 Finder 中显示", systemImage: "folder") { NSWorkspace.shared.open(artifact.directory) }
                Button("分享给 Agent…", systemImage: "square.and.arrow.up") { agentHandoff = model.share() }
                    .disabled(busy)
            }
            Text("缓存时间 \(artifact.manifest.cacheSavedAt?.formatted() ?? "未知") · 进程观察 \(artifact.manifest.runtime.observedAt.formatted())")
                .font(.callout).foregroundStyle(.secondary)
            DisclosureGroup("扫描范围与限制") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(artifact.manifest.roots, id: \.self) { path in
                        Text(path).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                    ForEach(Array(artifact.manifest.warnings.enumerated()), id: \.offset) { _, warning in
                        Text(warning).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 6)
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private func analysisResults(_ analysis: OverviewAnalysis, for artifact: OverviewArtifact) -> some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = artifact.preview.filter { finding in
            filter.includes(finding) && (search.isEmpty || finding.path.localizedStandardContains(search)
                || finding.evidence.contains { $0.owner.localizedStandardContains(search) })
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("归属结果").font(.title3.weight(.semibold))
                Text(analysis.analyzedAt.formatted()).foregroundStyle(.secondary)
                Spacer()
                Button("重新分析…", systemImage: "arrow.clockwise") { pendingAnalysis = artifact.directory }
                    .disabled(busy)
            }
            HStack(spacing: 16) {
                Label("待复核 \(analysis.reviewCount.formatted())", systemImage: "checklist")
                Label("未知归属 \(analysis.unknownCount.formatted())", systemImage: "questionmark.folder")
                Label("保留 \(analysis.retainedCount.formatted())", systemImage: "lock.shield")
            }.font(.callout)
            HStack {
                Picker("状态", selection: $filter) {
                    ForEach(FindingFilter.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                TextField("搜索预览中的路径或归属", text: $query)
                    .textFieldStyle(.roundedBorder)
            }
            Text("预览 \(visible.count.formatted()) / \(artifact.preview.count.formatted()) 条。完整结果在概述文件夹中。")
                .font(.caption).foregroundStyle(.secondary)
            if visible.isEmpty {
                ContentUnavailableView("没有匹配的预览记录", systemImage: "magnifyingglass")
            } else {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(visible) { finding in findingRow(finding, directory: artifact.directory) }
                }
            }
        }
    }

    private func findingRow(_ finding: OverviewFinding, directory: URL) -> some View {
        let name = URL(fileURLWithPath: finding.path).lastPathComponent
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label(name.isEmpty ? "/" : name,
                    systemImage: finding.isDirectory ? "folder" : "doc")
                    .fontWeight(.medium)
                    .lineLimit(1)
                Spacer()
                Text(finding.disposition == "review" ? "待复核" : finding.disposition == "unknown" ? "未知归属" : "保留")
                    .foregroundStyle(finding.disposition == "review" ? Color.orange : Color.secondary)
                Text(CleanMacFormat.bytes(finding.cachedBytes)).monospacedDigit()
            }
            Text(finding.path).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            Text(finding.reason).font(.callout).foregroundStyle(.secondary)
            if !finding.evidence.isEmpty {
                DisclosureGroup("归属证据（\(finding.evidence.count)）") {
                    ForEach(Array(finding.evidence.enumerated()), id: \.offset) { _, evidence in
                        Text("\(evidence.owner) · \(evidence.reason)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Button("在 Finder 中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: finding.path)])
                }
                if finding.disposition == "review", finding.fingerprint != nil {
                    Button("复核移除…") { pendingTrash = PendingTrash(finding: finding, directory: directory) }
                        .disabled(busy)
                }
            }.controlSize(.small)
        }
        .padding(12)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
    }

    private func reviewSheet(_ pending: PendingTrash) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("复核缓存并移入废纸篓", systemImage: "trash")
                .font(.title2.bold())
            Text(pending.finding.path)
                .font(.system(.body, design: .monospaced)).textSelection(.enabled)
            Text("记录大小 \(CleanMacFormat.bytes(pending.finding.cachedBytes))")
                .foregroundStyle(.secondary)
            Text("将重新检查当前使用证据和文件标识。需要恢复时，可在 Finder 中打开废纸篓。")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { pendingTrash = nil }.keyboardShortcut(.cancelAction)
                Button("检查后移入废纸篓", role: .destructive) {
                    pendingTrash = nil
                    guard !busy else { return }
                    model.trash(pending.finding, in: pending.directory) { path in
                        await scanner.invalidateMovedPaths([path])
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 540)
    }

    private func openFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "打开概述"
        if panel.runModal() == .OK, let url = panel.url { model.open(url) }
    }
}
