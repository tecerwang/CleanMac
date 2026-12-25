import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var model: ScannerViewModel
    @ObservedObject var reports: OverviewReportViewModel
    @State private var section: ScanSection? = .overview
    @State private var spacePage: SpacePage? = .volumes
    @State private var recentDirectories: [String] = []
    @State private var showScope = false
    @State private var pickFolder = false
    @State private var folderError: String?
    @State private var presentedReport: CleanupReport?
    @State private var managementMode = AppManagementMode.caches

    private var working: Bool { model.isScanning || model.isCleaning || reports.isBusy }
    private var statusNote: String? {
        if model.cacheStatus.contains("失败") || model.cacheStatus.contains("无法") { return model.cacheStatus }
        if model.progress.phase.contains("已取消") { return model.progress.phase }
        if reports.phase.contains("已取消") { return reports.phase }
        return nil
    }

    var body: some View {
        NavigationSplitView {
            List(ScanSection.allCases, selection: $section) { item in
                Label(item.rawValue, systemImage: item.icon).tag(item)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 165, ideal: 190, max: 240)
        } detail: {
            detail
                .navigationTitle((section ?? .overview).rawValue)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Menu("扫描…", systemImage: "magnifyingglass") {
                            Button("扫描常用位置…") { showScope = true }
                                .keyboardShortcut("r", modifiers: [.command, .shift])
                            Button("选择要扫描的文件夹…") { pickFolder = true }
                        }
                        .disabled(working)
                        .accessibilityLabel("扫描选项")
                        .help("选择要扫描的位置")
                    }
                }
        }
        .frame(minWidth: 980, minHeight: 640)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if working || model.cleanupReport != nil || statusNote != nil {
                taskStatus
            }
        }
        .sheet(isPresented: $showScope) { scanScope }
        .sheet(item: $presentedReport) { CleanupReportSheet(report: $0) }
        .fileImporter(isPresented: $pickFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url): scanDirectory(url.path)
            case .failure(let error):
                let failure = error as NSError
                if failure.domain != NSCocoaErrorDomain || failure.code != CocoaError.userCancelled.rawValue {
                    folderError = error.localizedDescription
                }
            }
        }
        .alert("无法打开文件夹", isPresented: Binding(
            get: { folderError != nil },
            set: { if !$0 { folderError = nil } }
        )) {
            Button("好") { folderError = nil }
        } message: { Text(folderError ?? "") }
    }

    @ViewBuilder
    private var detail: some View {
        switch section ?? .overview {
        case .overview:
            OverviewView(model: model, canScan: !working, startScan: { showScope = true },
                         openSpace: openSpace, select: { section = $0 })
        case .space:
            SpaceBrowserView(model: model, page: $spacePage, recentDirectories: $recentDirectories, working: working,
                             chooseFolder: { pickFolder = true }, scanDirectory: scanDirectory)
        case .cleanup:
            CleanupView(model: model, otherOperationInProgress: reports.isBusy, showCleanupReport: showCleanupReport)
        case .uninstaller:
            AppManagementView(model: model, mode: $managementMode, otherOperationInProgress: reports.isBusy)
        case .reports:
            OverviewReportView(scanner: model, model: reports)
        }
    }

    private func openSpace(_ page: SpacePage) {
        spacePage = page
        section = .space
    }

    private func scanDirectory(_ path: String) {
        guard !working else { return }
        let path = URL(fileURLWithPath: path).standardizedFileURL.path
        openSpace(.directory(path))
        model.refreshDirectory(path)
    }

    private func showCleanupReport() {
        presentedReport = model.cleanupReport
    }

    private var scanScope: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("扫描常用位置", systemImage: "magnifyingglass")
                .font(.title2.weight(.semibold))
            Text("查看这些位置的大文件、大型目录和疑似应用残留。扫描只读取文件信息。")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(DiskScanner.configuredRootPaths, id: \.self) { path in
                    Label(path, systemImage: "folder")
                        .font(.system(.callout, design: .monospaced))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
            Text("跳过不存在的位置，受权限限制的项目会列在扫描结果中。")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { showScope = false }
                Button("开始扫描") {
                    guard !working else { return }
                    showScope = false
                    model.scan()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(working)
            }
        }
        .padding(24)
        .frame(width: 470)
    }

    private var taskStatus: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                if working {
                    if let fraction = reports.isBusy ? nil : model.progress.fraction {
                        ProgressView(value: fraction)
                            .progressViewStyle(.linear)
                            .frame(width: 84)
                            .accessibilityLabel("当前任务进度")
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityHidden(true)
                    }
                    Text(reports.isBusy ? reports.phase : model.progress.phase)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityAddTraits(.updatesFrequently)
                    if !reports.isBusy && model.progress.scannedEntries > 0 {
                        Text("\(model.progress.scannedEntries.formatted()) 项")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if reports.isBusy ? reports.canCancel : model.canCancelScan {
                        Button("取消") {
                            if reports.isBusy { reports.cancel() } else { model.cancelScan() }
                        }
                    }
                } else {
                    if let statusNote {
                        Text(statusNote).foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(statusNote)
                    } else if model.cleanupReport != nil {
                        Label("清理结果可查看", systemImage: "checkmark.circle")
                    }
                    Spacer()
                    if model.cleanupReport != nil {
                        Button("查看结果", action: showCleanupReport)
                    }
                }
            }
            .font(.callout)
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .background(.bar)
        }
    }
}
