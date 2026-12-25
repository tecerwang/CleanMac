import SwiftUI
import AppKit

struct OverviewView: View {
    @ObservedObject var model: ScannerViewModel
    let canScan: Bool
    let startScan: () -> Void
    let openSpace: (SpacePage) -> Void
    let select: (ScanSection) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                storage
                if let result = model.result {
                    scanSummary(result)
                } else {
                    GroupBox {
                        HStack(spacing: 14) {
                            Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(model.isRestoringScanCache ? "正在载入扫描记录" : "尚无扫描结果")
                                    .font(.headline)
                                if !model.isRestoringScanCache {
                                    Text("扫描常用位置，查看占用最大的文件和目录。")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                workflowLinks
            }
            .frame(maxWidth: 1_020, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("存储概览").font(.largeTitle.weight(.semibold))
                if let result = model.result {
                    Text("上次扫描 \(result.generatedAt)").foregroundStyle(.secondary)
                } else {
                    Text("查看磁盘容量和扫描结果").foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(model.result == nil ? "开始扫描…" : "重新扫描…", systemImage: "magnifyingglass", action: startScan)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!canScan)
        }
    }

    private var storage: some View {
        GroupBox {
            if let volume = model.volumes.first(where: { $0.path == "/" }) ?? model.volumes.first {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label(volume.name, systemImage: "internaldrive.fill").font(.headline)
                        Spacer()
                        Button("浏览磁盘", systemImage: "chevron.right") { openSpace(.volumes) }
                            .controlSize(.small)
                    }
                    ProgressView(value: volume.usedFraction)
                        .tint(volume.usedFraction >= 0.9 ? .orange : .accentColor)
                        .accessibilityLabel("磁盘已用比例")
                    HStack {
                        Text("已用 \(CleanMacFormat.bytes(volume.used)) / \(CleanMacFormat.bytes(volume.total))")
                        Spacer()
                        Text("可用 \(CleanMacFormat.bytes(volume.free))")
                    }
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
                .padding(12)
            } else {
                Text("暂无可读取的磁盘容量").foregroundStyle(.secondary).padding(12)
            }
        }
    }

    private func scanSummary(_ result: ScanResult) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("扫描结果").font(.title3.weight(.semibold))
            HStack(spacing: 10) {
                summaryLink("最大文件", value: result.largestFiles.first?.sizeText ?? "无结果",
                            icon: "doc", page: .files)
                summaryLink("最大目录", value: result.largestFolders.first?.sizeText ?? "无结果",
                            icon: "folder", page: .folders)
                summaryLink("疑似应用残留", value: "\(result.residues.count) 项",
                            icon: "questionmark.folder", page: .residues)
            }
            Text("\(result.entryCount.formatted()) 个扫描条目 · \(result.installedApps.count) 个已识别应用 · \(result.durationText)")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let roots = result.scanRoots {
                LabeledContent("扫描范围", value: roots.isEmpty ? "无可扫描的常用位置" : roots.joined(separator: "、"))
                    .font(.callout)
            } else {
                Text("此旧记录未保存扫描范围。").font(.callout).foregroundStyle(.secondary)
            }
            if result.hasLocalChanges == true {
                Text("部分目录已单独刷新或更新。重新扫描常用位置可更新排行。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let unreadable = result.unreadableCount, unreadable > 0 {
                warning(result, count: "\(unreadable.formatted())")
            } else if !result.errors.isEmpty {
                warning(result, count: "至少 \(result.errors.count.formatted())")
            }
            if let excludedMounts = result.excludedMountCount, excludedMounts > 0 {
                Text("已跳过 \(excludedMounts.formatted()) 个挂载边界。可在「空间浏览」中单独扫描磁盘。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if result.scanLimitReached || result.cancelled {
                Label("当前为部分扫描结果", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
    }

    private func warning(_ result: ScanResult, count: String) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("\(count) 项无法读取", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Spacer()
                    if result.hasPermissionErrors {
                        Button("打开隐私设置") {
                            guard let url = URL(string: "x-apple.systemsettings:com.apple.Privacy-Security.extension") else { return }
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
                if !result.errors.isEmpty {
                    DisclosureGroup("查看错误示例") {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(result.errors.enumerated()), id: \.offset) { _, error in
                                Text(error).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                    }
                }
            }
            .padding(8)
        }
    }

    private func summaryLink(_ title: String, value: String, icon: String, page: SpacePage) -> some View {
        Button { openSpace(page) } label: {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: icon).foregroundStyle(Color.accentColor).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.callout).foregroundStyle(.secondary)
                    Text(value).font(.title3.weight(.semibold)).monospacedDigit()
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    private var workflowLinks: some View {
        HStack(spacing: 12) {
            Button("复核缓存和日志", systemImage: "sparkles") { select(.cleanup) }
            Button("管理已安装应用", systemImage: "square.grid.2x2") { select(.uninstaller) }
            Button("查看报告", systemImage: "doc.text") { select(.reports) }
        }
    }
}
