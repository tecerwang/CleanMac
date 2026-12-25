import SwiftUI
import AppKit

enum AppManagementMode: String, CaseIterable {
    case caches = "缓存浏览"
    case uninstall = "应用卸载"
}

struct AppManagementView: View {
    @ObservedObject var model: ScannerViewModel
    @Binding var mode: AppManagementMode
    let otherOperationInProgress: Bool

    private var busy: Bool { model.isScanning || model.isCleaning || otherOperationInProgress }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("应用管理", selection: $mode) {
                    ForEach(AppManagementMode.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 230)
                Spacer()
                if mode == .caches, let snapshot = model.appCaches {
                    Text("上次扫描 · \(snapshot.scannedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("重新扫描", systemImage: "arrow.clockwise") { model.scanAppCaches() }
                        .disabled(!model.canBrowseAppCaches || otherOperationInProgress)
                } else if mode == .uninstall, model.hasScannedApps {
                    Button("重新扫描", systemImage: "arrow.clockwise") { model.scanUninstaller() }
                        .disabled(busy)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            Divider()
            switch mode {
            case .caches:
                AppCacheBrowser(model: model, busy: !model.canBrowseAppCaches || otherOperationInProgress)
            case .uninstall:
                UninstallerView(model: model, otherOperationInProgress: otherOperationInProgress)
            }
        }
    }
}

/// 卸载器：应用列表 + 相关数据勾选卸载。
struct UninstallerView: View {
    @ObservedObject var model: ScannerViewModel
    var otherOperationInProgress = false
    @State private var searchText = ""
    @State private var reviewPlan: CleanupPlan?
    @FocusState private var searchFocused: Bool

    private var busy: Bool { model.isScanning || model.isCleaning || otherOperationInProgress }

    private var filteredApps: [AppEntry] {
        guard !searchText.isEmpty else { return model.apps }
        return model.apps.filter {
            $0.name.localizedCaseInsensitiveContains(searchText) ||
            $0.bundleIdentifier.localizedCaseInsensitiveContains(searchText) ||
            $0.path.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var selectedRelatedSize: Int64 {
        model.relatedItems
            .filter { model.checkedRelatedIDs.contains($0.id) }
            .reduce(0) { $0 + $1.size }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !model.hasScannedApps {
                ContentUnavailableView {
                    Label("扫描已安装应用", systemImage: "square.grid.2x2")
                } description: {
                    Text("查看应用大小和关联数据，并选择要移入废纸篓的项目。")
                } actions: {
                    Button("扫描已安装应用") { model.scanUninstaller() }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy)
                }
            } else if model.apps.isEmpty {
                ContentUnavailableView("未找到可读取的应用", systemImage: "app.dashed",
                    description: Text("检查应用目录的访问权限后重新扫描。"))
            } else {
                HSplitView {
                    appList
                        .frame(minWidth: 210, idealWidth: 300, maxWidth: 380)
                    detailPane
                        .frame(minWidth: 340)
                }
            }
        }
        .navigationTitle("应用管理")
        .focusedSceneValue(\.cleanMacFind) {
            if model.hasScannedApps { searchFocused = true }
        }
        .onChange(of: searchText) {
            if let id = model.selectedAppID, !filteredApps.contains(where: { $0.id == id }) {
                model.selectedAppID = nil
            }
        }
        .sheet(item: $reviewPlan) { plan in
            CleanupReviewSheet(model: model, plan: plan, busy: busy)
        }
    }

    private var appList: some View {
        VStack(alignment: .leading, spacing: 0) {
            BrowserSearchField(text: $searchText, prompt: "应用名称、Bundle ID 或路径", focus: $searchFocused)
                .padding(12)
            Divider()
            if filteredApps.isEmpty {
                ContentUnavailableView("没有匹配的应用", systemImage: "magnifyingglass", description: Text("换个关键词试试，或清除搜索条件。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredApps, selection: $model.selectedAppID) { app in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(app.name).fontWeight(.medium).lineLimit(1)
                            if app.isSystemApp {
                                Text("系统").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(.orange.opacity(0.2), in: Capsule())
                            }
                            Spacer()
                            Text(app.sizeText).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(app.path)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 4)
                    .tag(app.id)
                }
                .listStyle(.inset)
            }
        }
    }

    @ViewBuilder
    private var detailPane: some View {
        if let app = model.selectedApp {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(app.name).font(.title2.bold())
                            if !app.version.isEmpty {
                                Text("版本 \(app.version)").foregroundStyle(.secondary)
                            }
                            Text(app.bundleIdentifier.isEmpty ? "无 Bundle Identifier" : app.bundleIdentifier)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Text(app.sizeText).font(.title3.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    Text(app.path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                .padding(20)
                Divider()

                if app.isSystemApp {
                    VStack {
                        Spacer()
                        Label("这是 macOS 自带的系统应用，卸载可能影响系统稳定。", systemImage: "lock.shield")
                            .foregroundStyle(.orange)
                            .padding(24)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section {
                            HStack {
                                Image(systemName: "app.fill").foregroundStyle(.secondary)
                                Text("应用本体（必选）")
                                Spacer()
                                Text(app.sizeText).foregroundStyle(.secondary)
                            }
                            ForEach(model.relatedItems) { item in
                                HStack(spacing: 10) {
                                    Toggle("", isOn: Binding(
                                        get: { model.checkedRelatedIDs.contains(item.id) },
                                        set: { model.setRelatedChecked(item, $0) }
                                    ))
                                    .toggleStyle(.checkbox)
                                    .labelsHidden()
                                    .disabled(busy || model.relatedDataIsShared)
                                    .accessibilityLabel(item.name)
                                    .accessibilityHint("勾选后随应用一起移入废纸篓")
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.name).lineLimit(1)
                                        Text(item.displayPath)
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Text(item.sizeText).font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 3)
                                .contextMenu {
                                    Button("在 Finder 中显示") {
                                        NSWorkspace.shared.selectFile(item.path, inFileViewerRootedAtPath: "")
                                    }
                                }
                            }
                            if model.isLoadingRelatedData {
                                HStack {
                                    ProgressView().controlSize(.small)
                                    Text("正在查找关联数据…").foregroundStyle(.secondary)
                                }
                            } else if model.relatedItems.isEmpty {
                                Text("未发现可读取且与 Bundle Identifier 精确匹配的数据。")
                                    .foregroundStyle(.secondary)
                            }
                        } header: {
                            Text("相关数据（\(model.relatedItems.count) 项）")
                        } footer: {
                            Text(model.relatedDataIsShared
                                 ? "检测到相同 Bundle Identifier 的其他安装，关联数据保留。"
                                 : "相关数据可能包含设置和应用资料，请按需选择。共享容器保留。")
                        }
                    }
                    .listStyle(.inset)

                    HStack(spacing: 14) {
                        Label("已选关联数据 \(CleanMacFormat.bytes(selectedRelatedSize))", systemImage: "checkmark.circle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Spacer()
                        Button {
                            reviewPlan = model.uninstallPlan()
                        } label: {
                            Label("复核卸载…", systemImage: "trash")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || !model.relatedDataReady)
                    }
                    .padding(16)
                    .background(.bar)
                }
            }
        } else {
            ContentUnavailableView("选择要卸载的应用", systemImage: "hand.tap", description: Text("在左侧列表中选择一个应用，查看它的占用大小与相关数据。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
