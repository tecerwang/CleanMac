import SwiftUI

struct LibraryQueryView: View {
    @ObservedObject var model: ScannerViewModel
    let working: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            BrowserHeader(title: "开发库", detail: "按生态查看本机依赖、安装包和缓存。") {
                Picker("库生态", selection: Binding(get: { model.librarySource }, set: model.showCachedLibraries)) {
                    ForEach(LibrarySource.allCases) { source in
                        Label(source.rawValue, systemImage: source.icon).tag(source)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 170)
                .disabled(model.isScanning)
                Button(model.libraryHasResult ? "重新查询" : "开始查询", systemImage: "magnifyingglass") {
                    model.queryLibraries(model.librarySource)
                }
                .disabled(working)
            }
            Divider()

            if model.libraryDiscoveryLimited {
                warning("搜索范围达到上限，当前结果可能不完整。")
            }
            if model.libraryNeedsRefresh {
                warning("部分目录已变更。重新查询可更新累计大小。")
            }
            if let count = model.libraryUnreadableCount, count > 0 {
                warning("\(count.formatted()) 个位置无法读取，当前结果仅包含可读取内容。")
            }
            if model.libraryHasResult {
                ItemListView(items: model.libraryItems, model: model, working: working,
                             emptyTitle: (model.libraryUnreadableCount ?? 0) > 0 ? "没有可读取的开发库" : "未找到开发库",
                             emptyIcon: "shippingbox")
                    .id(model.librarySource)
            } else {
                ContentUnavailableView("尚未查询 \(model.librarySource.rawValue)", systemImage: model.librarySource.icon,
                                       description: Text("开始查询后会显示此生态的目录和大小。"))
            }
        }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(.callout)
            .foregroundStyle(.orange)
            .padding(.horizontal, 20)
            .padding(.vertical, 9)
    }
}
