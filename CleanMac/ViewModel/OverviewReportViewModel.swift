import Foundation
import Combine

@MainActor
final class OverviewReportViewModel: ObservableObject {
    nonisolated struct CatalogEntry: Identifiable, Sendable {
        let directory: URL
        let date: Date
        let recordCount: Int?
        let lifetime: String

        var id: String { directory.path }
    }

    @Published private(set) var catalog: [CatalogEntry] = []
    @Published private(set) var selected: OverviewArtifact?
    @Published private(set) var isLoadingCatalog = false
    @Published private(set) var isBusy = false
    @Published private(set) var phase = ""
    @Published private(set) var canCancel = false
    @Published private(set) var message: String?
    @Published private(set) var latestTrash: OverviewAudit?
    private var token: ScanToken?
    private var didLoadCatalog = false

    var selectedID: String? { selected?.directory.path }

    func loadCatalog() {
        guard !didLoadCatalog, !isLoadingCatalog else { return }
        isLoadingCatalog = true
        Task {
            let records = await Task.detached(priority: .utility) {
                let root = OverviewReportEngine.persistentRoot
                let keys: Set<URLResourceKey> = [.creationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
                let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))) ?? []
                return folders.compactMap { directory -> CatalogEntry? in
                    guard UUID(uuidString: directory.lastPathComponent) != nil,
                          let values = try? directory.resourceValues(forKeys: keys),
                          values.isDirectory == true, values.isSymbolicLink != true,
                          FileManager.default.fileExists(atPath: directory.appendingPathComponent("manifest.json").path) else { return nil }
                    return CatalogEntry(directory: directory, date: values.creationDate ?? .distantPast,
                        recordCount: nil, lifetime: OverviewLifetime.persistent.rawValue)
                }
            }.value
            var known = Set(catalog.map(\.id))
            catalog += records.filter { known.insert($0.id).inserted }
            catalog.sort { $0.date > $1.date }
            didLoadCatalog = true
            isLoadingCatalog = false
            if selected == nil, !isBusy, let latest = catalog.first { open(latest.directory) }
        }
    }

    func select(_ id: String?) {
        guard id != selectedID, let entry = catalog.first(where: { $0.id == id }) else { return }
        open(entry.directory)
    }

    func cancel() {
        guard isBusy, canCancel else { return }
        token?.cancel()
        phase = "正在取消…"
        canCancel = false
    }

    private func begin(_ phase: String, cancellable: Bool = true) -> ScanToken {
        let current = ScanToken()
        token = current
        isBusy = true
        canCancel = cancellable
        self.phase = phase
        message = nil
        latestTrash = nil
        return current
    }

    private func finish() {
        canCancel = false
        isBusy = false
        token = nil
    }

    private func applyPhase(_ phase: String, token current: ScanToken) {
        guard isBusy, token === current, !current.isCancelled else { return }
        self.phase = phase
    }

    private func remember(_ artifact: OverviewArtifact) {
        let entry = CatalogEntry(directory: artifact.directory, date: artifact.manifest.createdAt,
            recordCount: artifact.manifest.recordCount, lifetime: artifact.manifest.lifetime)
        catalog.removeAll { $0.id == entry.id }
        catalog.append(entry)
        catalog.sort { $0.date > $1.date }
        selected = artifact
    }

    func generate(cache: PersistedScanCache?, lifetime: OverviewLifetime, refresh: DiskRefreshCompletion? = nil) {
        guard !isBusy, let cache else { return }
        let current = begin("准备导出扫描记录")
        Task {
            defer { finish() }
            do {
                let artifact = try await Task.detached(priority: .userInitiated) {
                    let scoped = try refresh.map { try AgentAnalysisHandoffBuilder.scopedCache(cache, refresh: $0, token: current) } ?? cache
                    return try OverviewReportEngine().generate(cache: scoped, lifetime: lifetime, refresh: refresh, token: current) { phase in
                        Task { @MainActor in self.applyPhase(phase, token: current) }
                    }
                }.value
                remember(artifact)
                phase = "概述已生成"
            } catch is CancellationError {
                phase = "已取消生成"
            } catch {
                phase = ""
                message = error.localizedDescription
            }
        }
    }

    func open(_ directory: URL) {
        guard !isBusy else { return }
        let current = begin("读取概述")
        Task {
            defer { finish() }
            do {
                let loaded = try await Task.detached(priority: .utility) {
                    let engine = OverviewReportEngine()
                    let base = try engine.open(directory)
                    try current.checkCancellation()
                    do {
                        return (try engine.restoreAnalysis(base, token: current), nil as String?)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return (base, "已有分析无法恢复。\(error.localizedDescription)")
                    }
                }.value
                try current.checkCancellation()
                remember(loaded.0)
                message = loaded.1
                phase = ""
            } catch is CancellationError {
                phase = "已取消打开概述"
            } catch {
                phase = ""
                message = error.localizedDescription
            }
        }
    }

    func share() -> AgentAnalysisHandoff? {
        guard !isBusy, let selected else { return nil }
        guard FileManager.default.fileExists(atPath: selected.directory.appendingPathComponent("entries.jsonl").path) else {
            message = "概述已不可用。请重新生成或打开其他概述。"
            return nil
        }
        return AgentAnalysisHandoff(artifactDirectory: selected.directory,
            prompt: AgentAnalysisHandoffBuilder.prompt(for: selected, refresh: nil, preferBundledResources: true))
    }

    func analyze(in directory: URL) {
        guard !isBusy, let artifact = selected else { return }
        guard directory == artifact.directory else {
            message = "当前概述已切换，请重新选择要分析的概述。"
            return
        }
        let current = begin("分析应用、服务和使用证据")
        Task {
            defer { finish() }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try OverviewReportEngine().analyze(artifact, token: current, reuseIdentical: true) { phase in
                        Task { @MainActor in self.applyPhase(phase, token: current) }
                    }
                }.value
                remember(result)
                phase = "归属分析完成"
            } catch is CancellationError {
                phase = "已取消分析，已完成的结果已保留"
            } catch {
                phase = ""
                message = error.localizedDescription
            }
        }
    }

    func trash(_ finding: OverviewFinding, in directory: URL, didMove: @escaping @MainActor (String) async -> Void) {
        guard !isBusy, let artifact = selected else { return }
        guard directory == artifact.directory else {
            message = "当前概述已切换，请重新复核要移除的项目。"
            return
        }
        _ = begin("复核当前使用情况与文件标识", cancellable: false)
        Task {
            defer { finish() }
            do {
                let audit = try await Task.detached(priority: .userInitiated) {
                    try OverviewReportEngine().trashReviewed(finding, artifact: artifact)
                }.value
                phase = "正在更新空间记录"
                await didMove(audit.path)
                selected?.preview.removeAll { UsageEvidenceCollector.contains(finding.path, $0.path) }
                latestTrash = audit
                phase = ""
            } catch {
                phase = ""
                message = error.localizedDescription
            }
        }
    }
}
