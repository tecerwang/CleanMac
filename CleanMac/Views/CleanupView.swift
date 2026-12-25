import SwiftUI
import AppKit

struct CleanupView: View {
    @ObservedObject var model: ScannerViewModel
    var otherOperationInProgress = false
    var showCleanupReport: () -> Void = {}
    @State private var categoryID: String? = "all"
    @State private var reviewPlan: CleanupPlan?

    private var busy: Bool { model.isScanning || model.isCleaning || otherOperationInProgress }
    private var showsTrash: Bool { categoryID == "trash" }
    private var visibleCategories: [JunkCategory] {
        if let categoryID, categoryID != "all" {
            return model.cleanupCategories.filter { $0.id == categoryID }
        }
        return model.cleanupCategories.filter { $0.id != "trash" && (!$0.items.isEmpty || !$0.warnings.isEmpty) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if model.cleanupCategories.isEmpty {
                ContentUnavailableView {
                    Label("扫描清理候选", systemImage: "sparkles")
                } description: {
                    Text("检查浏览器缓存、日志、开发缓存和旧下载。扫描完成后可以逐项复核。")
                } actions: {
                    Button("扫描清理候选") { model.scanCleanup() }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy)
                }
            } else {
                HSplitView {
                    categoryList
                        .frame(minWidth: 155, idealWidth: 190, maxWidth: 220)
                    candidateList
                        .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                }
                Divider()
                footerBar
            }
        }
        .navigationTitle("智能清理")
        .sheet(item: $reviewPlan) { plan in
            CleanupReviewSheet(model: model, plan: plan, busy: busy)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("智能清理").font(.title2.bold())
                if model.cleanupNeedsRefresh {
                    Text("清理结果已更新。重新扫描可查看当前个人废纸篓。")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                } else if let scannedAt = model.cleanupScannedAt {
                    Text("上次扫描 · \(scannedAt.formatted(date: .abbreviated, time: .shortened))")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
            }
            Spacer()
            if model.cleanupReport != nil {
                Button("查看结果", systemImage: "list.bullet.rectangle", action: showCleanupReport)
            }
            if !model.cleanupCategories.isEmpty {
                Button("重新扫描", systemImage: "arrow.clockwise") { model.scanCleanup() }
                    .disabled(busy)
            }
        }
        .padding(20)
    }

    private var categoryList: some View {
        List(selection: $categoryID) {
            Section("清理候选") {
                Label("全部分类", systemImage: "square.grid.2x2")
                    .tag("all")
                ForEach(model.cleanupCategories.filter { $0.id != "trash" }) { category in
                    Label(category.name, systemImage: category.icon)
                        .badge(category.items.count)
                        .tag(category.id)
                }
            }
            Section("废纸篓") {
                if let category = model.cleanupCategories.first(where: { $0.id == "trash" }) {
                    Label(category.name, systemImage: category.icon)
                        .badge(category.items.count)
                        .tag(category.id)
                }
            }
        }
        .listStyle(.inset)
        .accessibilityLabel("清理分类")
    }

    @ViewBuilder
    private var candidateList: some View {
        if visibleCategories.allSatisfy({ $0.items.isEmpty && $0.warnings.isEmpty }) {
            ContentUnavailableView(showsTrash
                ? (model.cleanupNeedsRefresh ? "扫描记录中没有废纸篓项目" : "个人废纸篓为空")
                : "未找到清理候选",
                systemImage: showsTrash ? "trash" : "checkmark.circle",
                description: showsTrash && model.cleanupNeedsRefresh
                    ? Text("根据上次扫描和已完成的操作。重新扫描可查看新移入的内容。")
                    : nil)
        } else {
            List {
                ForEach(visibleCategories) { category in
                    categorySection(category)
                }
            }
            .listStyle(.inset)
        }
    }

    private func categorySection(_ category: JunkCategory) -> some View {
        let checked = category.items.count { model.checkedJunkIDs.contains($0.id) }
        let allChecked = !category.items.isEmpty && checked == category.items.count
        return Section {
            ForEach(category.items) { item in
                HStack(spacing: 10) {
                    if !item.permanentDeleteOnly {
                        Toggle(item.name, isOn: Binding(
                            get: { model.checkedJunkIDs.contains(item.id) },
                            set: { model.setJunkChecked(item, $0) }
                        ))
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .disabled(busy)
                        .accessibilityLabel(item.name)
                        .accessibilityHint("勾选后加入复核清单")
                    }
                    CleanupPathLabel(target: item.target)
                }
                .padding(.vertical, 3)
                .contextMenu {
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.selectFile(item.path, inFileViewerRootedAtPath: "")
                    }
                    Button("复制路径") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(item.path, forType: .string)
                    }
                }
            }
            ForEach(Array(category.warnings.enumerated()), id: \.offset) { _, warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        } header: {
            HStack {
                if category.id != "trash" && !category.items.isEmpty {
                    Button {
                        model.setCategoryChecked(category, !allChecked)
                    } label: {
                        Image(systemName: allChecked ? "checkmark.square" : checked > 0 ? "minus.square" : "square")
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                    .accessibilityLabel(allChecked ? "取消选择\(category.name)" : "选择\(category.name)")
                    .accessibilityValue("已选 \(checked) 项")
                }
                Label(category.name, systemImage: category.icon)
                Spacer()
                Text("\(category.items.count) 项 · \(category.totalSizeText)")
                    .monospacedDigit()
            }
        } footer: {
            Text(category.detail).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var footerBar: some View {
        let selected = model.selectedJunkItems
        HStack(spacing: 10) {
            if showsTrash {
                Text("\(model.trashItems.count) 项 · 扫描大小 \(CleanMacFormat.bytes(model.trashSize))")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button("复核永久删除…", systemImage: "trash") { reviewPlan = model.trashCleanupPlan() }
                    .disabled(busy || model.trashItems.isEmpty)
            } else {
                Button("选择全部分类") { model.selectAllJunk() }.disabled(busy)
                Button("清除选择") { model.deselectAllJunk() }.disabled(busy || selected.isEmpty)
                Spacer()
                Text("已选 \(selected.count) 项 · 扫描大小 \(CleanMacFormat.bytes(model.selectedJunkSize))")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button("复核所选…") { reviewPlan = model.cleanupPlan() }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || selected.isEmpty)
            }
        }
        .padding(14)
        .background(.bar)
    }
}

struct CleanupReviewSheet: View {
    @ObservedObject var model: ScannerViewModel
    let plan: CleanupPlan
    let busy: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let outdated = !model.isCurrentReview(plan)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Label(plan.operation.reviewTitle, systemImage: plan.operation.isPermanent ? "exclamationmark.triangle" : "trash")
                    .font(.title2.bold())
                Text("\(plan.targets.count) 项 · 扫描大小 \(CleanMacFormat.bytes(plan.estimatedBytes))")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Text(explanation)
                    .fixedSize(horizontal: false, vertical: true)
                if outdated {
                    Label("勾选项或扫描结果已改变，请取消并重新复核。", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else if model.isRestoringScanCache {
                    Label("正在载入磁盘记录，完成后可移入废纸篓。", systemImage: "clock")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(20)
            Divider()
            List(plan.targets) { target in
                VStack(alignment: .leading, spacing: 4) {
                    CleanupPathLabel(target: target)
                    if let reason = target.reason, !reason.isEmpty {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                .contextMenu {
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.selectFile(target.path, inFileViewerRootedAtPath: "")
                    }
                    Button("复制路径") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(target.path, forType: .string)
                    }
                }
            }
            .listStyle(.inset)
            Divider()
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(plan.operation.actionTitle, role: .destructive) {
                    model.performCleanup(plan)
                    dismiss()
                }
                .disabled(busy || model.isScanning || model.isCleaning || outdated)
            }
            .padding(16)
        }
        .frame(minWidth: 560, idealWidth: 660, minHeight: 350, idealHeight: 430)
    }

    private var explanation: String {
        switch plan.operation {
        case .trash, .diskItem:
            "清单中的项目会移入废纸篓，可从废纸篓恢复。扫描大小用于参考。"
        case .appCaches:
            "只将下列缓存移入废纸篓，保留应用本体。请先退出相关应用。正在使用、归属或内容已变化、无法完整核对的缓存会跳过。应用可能重新生成缓存。"
        case .deleteFromUserTrash:
            "将永久删除清单中的项目及其子项，无法恢复。其他磁盘及扫描后新增的废纸篓顶层项目保留。"
        case .uninstall:
            "应用本体会先移入废纸篓。只有应用成功移动后，才处理你选择的关联数据。"
        }
    }
}

struct CleanupReportSheet: View {
    let report: CleanupReport
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(report.operation.isPermanent ? "永久删除结果" : "移入废纸篓结果")
                    .font(.title2.bold())
                HStack(spacing: 16) {
                    Label("成功 \(report.movedCount)", systemImage: "checkmark.circle")
                    Label("跳过 \(report.skippedCount)", systemImage: "minus.circle")
                    Label("失败 \(report.failedCount)", systemImage: "exclamationmark.circle")
                }
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
            .padding(20)
            Divider()
            List(report.outcomes) { outcome in
                HStack(alignment: .top, spacing: 12) {
                    Label(status(outcome), systemImage: symbol(outcome))
                        .labelStyle(.iconOnly)
                        .foregroundStyle(outcome.status == .succeeded ? Color.green : Color.orange)
                        .accessibilityLabel(status(outcome))
                    VStack(alignment: .leading, spacing: 4) {
                        CleanupPathLabel(target: outcome.target)
                        if let detail = outcome.detail {
                            Text(detail).foregroundStyle(.secondary)
                        }
                        if let path = outcome.trashPath {
                            Button("在废纸篓中显示") {
                                NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
                            }
                            .buttonStyle(.link)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .listStyle(.inset)
            Divider()
            HStack {
                Text("成功处理项目的扫描大小 \(CleanMacFormat.bytes(report.processedBytes))")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(minWidth: 570, idealWidth: 680, minHeight: 350, idealHeight: 440)
    }

    private func status(_ outcome: CleanupOutcome) -> String {
        switch outcome.status {
        case .succeeded: "成功"
        case .skipped: "跳过"
        case .failed: "失败"
        }
    }

    private func symbol(_ outcome: CleanupOutcome) -> String {
        switch outcome.status {
        case .succeeded: "checkmark.circle.fill"
        case .skipped: "minus.circle"
        case .failed: "exclamationmark.circle"
        }
    }
}

private struct CleanupPathLabel: View {
    let target: CleanupTarget

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(target.name).fontWeight(.medium)
                Text(target.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(target.path)
            }
            Spacer()
            Text(CleanMacFormat.bytes(target.estimatedBytes))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}
