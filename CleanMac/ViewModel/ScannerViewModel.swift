import Foundation
import SwiftUI
import Combine
import AppKit

@MainActor
final class ScannerViewModel: ObservableObject {
    // 磁盘分析
    @Published private(set) var result: ScanResult?
    @Published private(set) var isScanning = false
    @Published private(set) var progress = ScanProgress(phase: "准备分析", scannedEntries: 0, fraction: nil)
    @Published private(set) var libraryItems: [DiskItem] = []
    @Published var librarySource: LibrarySource = .npm
    @Published private(set) var cacheStatus = ""
    @Published private(set) var completedDiskRefresh: DiskRefreshCompletion?
    @Published private(set) var isCancelling = false
    @Published private(set) var isCommittingSnapshot = false
    private let cacheStore: ScanCacheStore
    typealias ScanOperation = @Sendable (ScanToken, @escaping @Sendable (ScanProgress) -> Void) async -> ScanResult
    typealias DirectoryOperation = @Sendable (String, ScanToken, @escaping @Sendable (ScanProgress) -> Void) async -> DirectoryScanResult
    typealias UninstallerOperation = @Sendable (ScanToken, @escaping @Sendable (ScanProgress) -> Void) async -> [AppEntry]
    typealias RelatedDataOperation = @Sendable (AppEntry, ScanToken) async -> [JunkItem]
    private let scanOperation: ScanOperation
    private let directoryOperation: DirectoryOperation
    private let uninstallerOperation: UninstallerOperation
    private let relatedDataOperation: RelatedDataOperation
    private enum SnapshotStage { case none, preparing, ready }
    private var snapshotStage: SnapshotStage = .none
    private var libraryResults: [String: [DiskItem]] = [:]
    private var libraryDiagnostics: [String: LibraryScanDiagnostics] = [:]
    private var cacheSavedAt: Date?
    private var cacheNeedsFullSave = false

    // 文件系统浏览
    @Published private(set) var filesystemRows: [DirectoryEntry] = []
    @Published private(set) var directoryRevision: UInt64 = 0
    private var expansionRevision: UInt64 = 0
    private var rowToken: ScanToken?
    private var directoryRefreshFailure: (path: String, message: String)?

    // 智能清理
    @Published private(set) var cleanupCategories: [JunkCategory] = []
    @Published private(set) var checkedJunkIDs = Set<String>()
    @Published private(set) var cleanupReport: CleanupReport?
    @Published private(set) var cleanupScannedAt: Date?
    @Published private(set) var isCleaning = false
    @Published private(set) var cleaningPhase = ""
    @Published private(set) var cleanupNeedsRefresh = false
    private var activeCleanupID: UUID?

    // 应用缓存仅在当前会话共享，勾选状态独立于智能清理和卸载。
    @Published private(set) var appCaches: AppCacheSnapshot?
    @Published private(set) var checkedCacheIDs = Set<String>()
    @Published private(set) var scanningAppCaches = false

    // 磁盘卷
    @Published private(set) var volumes: [VolumeInfo] = []
    private var volumeObservations = Set<AnyCancellable>()
    private var volumeTask: Task<Void, Never>?
    private let observesVolumes: Bool

    // 卸载器
    @Published private(set) var apps: [AppEntry] = []
    @Published private(set) var hasScannedApps = false
    @Published var selectedAppID: String? {
        didSet {
            if selectedAppID != oldValue { loadRelatedData() }
        }
    }
    @Published private(set) var relatedItems: [JunkItem] = []
    @Published private(set) var checkedRelatedIDs = Set<String>()
    @Published private(set) var isLoadingRelatedData = false
    private var loadedRelatedAppID: String?
    private var relatedScanToken: ScanToken?

    private var token: ScanToken?
    @Published private(set) var isRestoringScanCache = false
    var canBrowseAppCaches: Bool { !isCleaning && (!isScanning || (isRestoringScanCache && !scanningAppCaches)) }
    var canCancelScan: Bool { isScanning && token != nil && !isCancelling && !isCommittingSnapshot }

    private let filesystemRoots: [DirectoryEntry] = [
        DirectoryEntry(id: "/", name: "/", path: "/", size: 0, sizeText: "未刷新", depth: 0, isHidden: false),
        DirectoryEntry(id: "/Users", name: "Users", path: "/Users", size: 0, sizeText: "未刷新", depth: 0, isHidden: false),
        DirectoryEntry(id: FileManager.default.homeDirectoryForCurrentUser.path, name: "用户主目录", path: FileManager.default.homeDirectoryForCurrentUser.path, size: 0, sizeText: "未刷新", depth: 0, isHidden: false),
        DirectoryEntry(id: "/Applications", name: "应用程序", path: "/Applications", size: 0, sizeText: "未刷新", depth: 0, isHidden: false),
        DirectoryEntry(id: "/Volumes", name: "已挂载磁盘", path: "/Volumes", size: 0, sizeText: "未刷新", depth: 0, isHidden: false)
    ]
    private var directoryChildren: [String: [DirectoryEntry]] = [:]
    private var expandedDirectories = Set<String>()
    /// 已刷新目录的完整占用（含所有子孙），供侧边栏父目录行与详情页头部显示。
    @Published private(set) var directorySizes: [String: Int64] = [:]
    @Published private(set) var directoryWarnings: [String: String] = [:]

    init(cacheStore: ScanCacheStore = ScanCacheStore(), restoreCache: Bool = true, observeVolumes: Bool = true,
         scanOperation: @escaping ScanOperation = { token, progress in
             await DiskScanner().scan(token: token, progress: progress)
         },
         directoryOperation: @escaping DirectoryOperation = { path, token, progress in
             await DirectoryScanner().scanDirectory(at: URL(fileURLWithPath: path), token: token, retainTree: true, progress: progress)
         },
         uninstallerOperation: @escaping UninstallerOperation = { token, progress in
             await UninstallerScanner().apps(token: token, progress: progress)
         },
         relatedDataOperation: @escaping RelatedDataOperation = { app, token in
             UninstallerScanner().relatedData(for: app, token: token)
         }) {
        self.cacheStore = cacheStore
        self.observesVolumes = observeVolumes
        self.scanOperation = scanOperation
        self.directoryOperation = directoryOperation
        self.uninstallerOperation = uninstallerOperation
        self.relatedDataOperation = relatedDataOperation
        filesystemRows = filesystemRoots
        if restoreCache {
            isRestoringScanCache = true
            beginBusy("正在读取上次扫描记录")
            Task {
                do {
                    if let cache = try await cacheStore.load() {
                        let roots = filesystemRoots
                        let rows = try await Task.detached(priority: .utility) {
                            try ScanPublicationPreparer.filesystemRows(roots: roots, children: cache.directoryChildren,
                                sizes: cache.directorySizes, expanded: cache.expandedDirectories, token: ScanToken())
                        }.value
                        cacheSavedAt = cache.savedAt
                        result = cache.result
                        directoryChildren = cache.directoryChildren
                        directorySizes = cache.directorySizes
                        directoryWarnings = cache.directoryWarnings
                        libraryItems = cache.libraryItems
                        librarySource = cache.librarySource.flatMap(LibrarySource.init(rawValue:)) ?? .npm
                        libraryResults = cache.libraryResults ?? (cache.librarySource == nil ? [:] : [librarySource.rawValue: cache.libraryItems])
                        libraryDiagnostics = cache.libraryDiagnostics ?? [:]
                        cacheStatus = "已载入缓存 · \(cache.savedAt.formatted(date: .abbreviated, time: .shortened))"
                        directoryRevision &+= 1
                        if expansionRevision == 0 {
                            expandedDirectories = cache.expandedDirectories
                            filesystemRows = rows
                        } else {
                            rebuildFilesystemRows()
                        }
                    }
                } catch {
                    cacheStatus = "无法读取缓存：\(error.localizedDescription)"
                }
                isRestoringScanCache = false
                if !scanningAppCaches { isScanning = false }
            }
        }
        if observeVolumes {
            loadVolumes()
            for notification in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
                NSWorkspace.shared.notificationCenter.publisher(for: notification).sink { [weak self] _ in
                    Task { @MainActor in self?.loadVolumes() }
                }.store(in: &volumeObservations)
            }
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification).sink { [weak self] _ in
                Task { @MainActor in self?.loadVolumes() }
            }.store(in: &volumeObservations)
        }
    }

    private func persistScanCache(patch: DirectoryCachePatch? = nil) async {
        isCommittingSnapshot = true
        let previousProgress = progress
        progress = ScanProgress(phase: "正在保存扫描记录（提交阶段）", scannedEntries: progress.scannedEntries, fraction: nil)
        defer { isCommittingSnapshot = false; progress = previousProgress }
        // The tree already lives in directoryChildren/directorySizes; avoid
        // encoding a second copy inside the overview scan result.
        var summary = result
        summary?.directorySnapshot = nil
        let cache = PersistedScanCache(savedAt: patch?.savedAt ?? Date(), result: summary, directoryChildren: directoryChildren,
            directorySizes: directorySizes, directoryWarnings: directoryWarnings,
            libraryItems: libraryItems, librarySource: librarySource.rawValue,
            expandedDirectories: expandedDirectories, libraryResults: libraryResults, libraryDiagnostics: libraryDiagnostics)
        do {
            if let patch, !cacheNeedsFullSave {
                try await cacheStore.save(patch, compacting: cache)
            } else {
                try await cacheStore.save(cache)
            }
            cacheSavedAt = cache.savedAt
            cacheNeedsFullSave = false
            cacheStatus = "缓存已保存 · \(cache.savedAt.formatted(date: .abbreviated, time: .shortened))"
        } catch {
            cacheNeedsFullSave = true
            cacheStatus = "缓存保存失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 通用

    /// Read-only export of the current snapshot; generating an overview never
    /// refreshes directories or changes the persistent scan cache.
    func overviewCache() -> PersistedScanCache? {
        guard !isScanning, !isCleaning, !directoryChildren.isEmpty else { return nil }
        var summary = result
        summary?.directorySnapshot = nil
        return PersistedScanCache(savedAt: cacheSavedAt ?? Date(), result: summary,
            directoryChildren: directoryChildren, directorySizes: directorySizes,
            directoryWarnings: directoryWarnings, libraryItems: libraryItems,
            librarySource: librarySource.rawValue, expandedDirectories: expandedDirectories,
            libraryResults: libraryResults, libraryDiagnostics: libraryDiagnostics)
    }

    func cancelScan() {
        guard canCancelScan else { return }
        token?.cancel()
        isCancelling = true
        progress = ScanProgress(phase: "正在取消，保留上次扫描记录…", scannedEntries: progress.scannedEntries, fraction: nil)
    }

    private func makeToken() -> ScanToken {
        let newToken = ScanToken()
        token = newToken
        isCancelling = false
        return newToken
    }

    private func beginBusy(_ phase: String) {
        snapshotStage = .none
        isScanning = true
        progress = ScanProgress(phase: phase, scannedEntries: 0, fraction: nil)
    }

    /// 开始清理类操作：同时重置进度，避免遮罩显示上一次扫描的陈旧进度。
    private func beginCleaning(_ phase: String) {
        isCleaning = true
        cleaningPhase = phase
        progress = ScanProgress(phase: phase, scannedEntries: 0, fraction: nil)
    }

    /// 合并进度更新：多个 worker 回调乱序到达主线程时保持计数单调，进度条不回退。
    private func applyProgress(_ update: ScanProgress, for scanToken: ScanToken) {
        guard isScanning, token === scanToken, !scanToken.isCancelled, !isCommittingSnapshot, snapshotStage == .none else { return }
        if update.scannedEntries >= progress.scannedEntries {
            progress = update
        }
    }

    // MARK: - 磁盘分析

    func scan() {
        guard !isScanning, !isCleaning else { return }
        beginBusy("准备分析")
        let scanToken = makeToken()
        let previous = publicationState()
        let expansionAtStart = expansionRevision
        let roots = filesystemRoots
        let operation = scanOperation
        let work = Task.detached(priority: .userInitiated) {
            let result = await operation(scanToken) { update in
                Task { @MainActor in
                    self.applyProgress(update, for: scanToken)
                }
            }
            try scanToken.checkCancellation()
            await self.beginSnapshotPreparation(token: scanToken)
            return try ScanPublicationPreparer.fullScan(result, previous: previous, roots: roots, token: scanToken) { stage, count in
                Task { @MainActor in self.applyPreparationProgress(stage: stage, count: count, token: scanToken) }
            }
        }
        Task { @MainActor in
            do {
                let prepared = try await work.value
                try await self.publishPreparedSnapshot(prepared, token: scanToken, refreshedRoot: nil,
                    entryCount: prepared.summary?.entryCount ?? 0, expansionAtStart: expansionAtStart)
            } catch {
                self.finishCancelledPublication(token: scanToken)
            }
        }
    }

    private func publicationState() -> PreparedScanPublication {
        PreparedScanPublication(summary: result, children: directoryChildren, sizes: directorySizes,
            warnings: directoryWarnings, expanded: expandedDirectories, rows: filesystemRows)
    }

    private func beginSnapshotPreparation(token currentToken: ScanToken) {
        guard token === currentToken, !currentToken.isCancelled else { return }
        snapshotStage = .preparing
        progress = ScanProgress(phase: "正在整理扫描结果", scannedEntries: progress.scannedEntries, fraction: nil)
    }

    private func applyPreparationProgress(stage: String, count: Int, token currentToken: ScanToken) {
        guard isScanning, token === currentToken, !currentToken.isCancelled, snapshotStage == .preparing else { return }
        progress = ScanProgress(phase: "正在整理扫描结果：\(stage) \(count) 项", scannedEntries: progress.scannedEntries, fraction: nil)
    }

    private func publishPreparedSnapshot(_ prepared: PreparedScanPublication, token currentToken: ScanToken,
                                         refreshedRoot: String?, entryCount: Int, expansionAtStart: UInt64) async throws {
        try currentToken.checkCancellation()
        snapshotStage = .ready
        progress = ScanProgress(phase: "扫描结果已就绪，准备发布", scannedEntries: entryCount, fraction: nil)
        // Give already queued Cancel events a chance to run before the atomic
        // publication boundary. No old UI state or disk cache changes before it.
        await Task.yield()
        try currentToken.checkCancellation()
        guard token === currentToken else { throw CancellationError() }
        result = prepared.summary
        directoryChildren = prepared.children
        directorySizes = prepared.sizes
        directoryWarnings = prepared.warnings
        directoryRevision &+= 1
        directoryRefreshFailure = nil
        rowToken?.cancel()
        if expansionRevision == expansionAtStart {
            expandedDirectories = prepared.expanded
            filesystemRows = prepared.rows
        } else {
            if let refreshedRoot { expandedDirectories.insert(refreshedRoot) }
            rebuildFilesystemRows()
        }
        progress = ScanProgress(phase: refreshedRoot == nil ? "分析完成" : "目录刷新完成", scannedEntries: entryCount, fraction: 1)
        await persistScanCache(patch: prepared.patch)
        snapshotStage = .none
        isScanning = false
        isCancelling = false
        completedDiskRefresh = DiskRefreshCompletion(refreshedRoot: refreshedRoot)
        if observesVolumes { loadVolumes() }
    }

    private func finishCancelledPublication(token currentToken: ScanToken) {
        guard token === currentToken else { return }
        snapshotStage = .none
        progress = ScanProgress(phase: "分析已取消，保留上次记录", scannedEntries: progress.scannedEntries, fraction: nil)
        isScanning = false
        isCancelling = false
    }

    // MARK: - 智能清理

    var selectedJunkItems: [JunkItem] {
        cleanupCategories
            .flatMap(\.items)
            .filter { checkedJunkIDs.contains($0.id) && !$0.permanentDeleteOnly }
    }

    var selectedJunkSize: Int64 {
        selectedJunkItems.reduce(0) { $0 + $1.size }
    }

    var trashItems: [JunkItem] {
        cleanupCategories.first(where: { $0.id == "trash" })?.items ?? []
    }

    var trashSize: Int64 {
        trashItems.reduce(0) { $0 + $1.size }
    }

    func scanCleanup() {
        guard !isScanning, !isCleaning else { return }
        beginBusy("扫描垃圾文件")
        let scanToken = makeToken()
        let work = Task.detached(priority: .userInitiated) {
            let scanner = JunkScanner()
            return await scanner.scan(token: scanToken) { update in
                Task { @MainActor in
                    self.applyProgress(update, for: scanToken)
                }
            }
        }
        Task { @MainActor in
            let categories = await work.value
            if scanToken.isCancelled {
                self.finishCancelledPublication(token: scanToken)
                return
            }
            self.cleanupCategories = categories
            var defaults = Set<String>()
            for category in categories where category.defaultChecked {
                for item in category.items where !item.permanentDeleteOnly {
                    defaults.insert(item.id)
                }
            }
            self.checkedJunkIDs = defaults
            self.cleanupScannedAt = Date()
            self.cleanupNeedsRefresh = false
            self.progress = ScanProgress(phase: "垃圾扫描完成", scannedEntries: categories.reduce(0) { $0 + $1.items.count }, fraction: 1)
            self.isScanning = false
        }
    }

    func setJunkChecked(_ item: JunkItem, _ checked: Bool) {
        if checked {
            checkedJunkIDs.insert(item.id)
        } else {
            checkedJunkIDs.remove(item.id)
        }
    }

    func selectAllJunk() {
        for category in cleanupCategories {
            for item in category.items where !item.permanentDeleteOnly {
                checkedJunkIDs.insert(item.id)
            }
        }
    }

    func deselectAllJunk() {
        checkedJunkIDs.removeAll()
    }

    func setCategoryChecked(_ category: JunkCategory, _ checked: Bool) {
        for item in category.items where !item.permanentDeleteOnly {
            if checked {
                checkedJunkIDs.insert(item.id)
            } else {
                checkedJunkIDs.remove(item.id)
            }
        }
    }

    func cleanupPlan() -> CleanupPlan? {
        let targets = selectedJunkItems.map(\.target)
        guard !targets.isEmpty else { return nil }
        return CleanupPlan(operation: .trash, targets: targets)
    }

    func trashCleanupPlan() -> CleanupPlan? {
        let targets = trashItems.map(\.target)
        guard !targets.isEmpty else { return nil }
        return CleanupPlan(operation: .deleteFromUserTrash, targets: targets)
    }

    func diskItemPlan(_ item: DiskItem) -> CleanupPlan? {
        guard let identity = item.identity else { return nil }
        let target = CleanupTarget(path: item.absolutePath, name: item.name, estimatedBytes: item.size,
                                   identity: identity, reason: item.evidence.isEmpty ? item.source : item.evidence)
        return CleanupPlan(operation: .diskItem(revision: directoryRevision), targets: [target])
    }

    /// 各窗口共享选择。旧复核单既不能包含已取消的项目，也不能自动纳入新增项目。
    func isCurrentReview(_ plan: CleanupPlan) -> Bool {
        let current: CleanupPlan?
        switch plan.operation {
        case .diskItem(let revision):
            guard revision == directoryRevision, plan.targets.count == 1, let target = plan.targets.first else { return false }
            let lists = [result?.largestFiles, result?.largestFolders, result?.residues, libraryItems]
            return lists.contains { items in
                items?.contains { $0.absolutePath == target.path && diskItemPlan($0)?.targets == plan.targets } == true
            }
        case .appCaches: current = appCaches?.plan(for: checkedCacheIDs)
        case .trash: current = cleanupPlan()
        case .deleteFromUserTrash: current = trashCleanupPlan()
        case .uninstall: current = uninstallPlan()
        }
        return current?.operation == plan.operation && current?.targets == plan.targets
    }

    func performCleanup(_ plan: CleanupPlan) {
        guard !isCleaning, !isScanning, isCurrentReview(plan) else { return }
        activeCleanupID = plan.id
        if case .appCaches = plan.operation { beginCleaning("正在核对缓存归属和使用状态") }
        else { beginCleaning("正在\(plan.operation.actionTitle)") }
        let work = Task.detached(priority: .userInitiated) {
            await CleanupEngine().perform(plan) { done, total, path in
                Task { @MainActor in
                    guard self.activeCleanupID == plan.id, done >= self.progress.scannedEntries else { return }
                    self.cleaningPhase = "已处理 \(done)/\(total) · \(URL(fileURLWithPath: path).lastPathComponent)"
                    self.progress = ScanProgress(phase: self.cleaningPhase, scannedEntries: done, fraction: total > 0 ? Double(done) / Double(total) : nil)
                }
            }
        }
        Task { @MainActor in
            let report = await work.value
            self.activeCleanupID = nil
            self.cleanupReport = report
            if !report.movedPaths.isEmpty {
                self.cleaningPhase = "正在更新扫描记录"
                self.progress = ScanProgress(phase: self.cleaningPhase, scannedEntries: report.outcomes.count, fraction: nil)
                await self.invalidateMovedPaths(report.movedPaths)
            }
            self.progress = ScanProgress(phase: "处理结束 · 成功 \(report.movedCount) · 跳过 \(report.skippedCount) · 失败 \(report.failedCount)",
                scannedEntries: report.outcomes.count, fraction: 1)
            self.isCleaning = false
        }
    }

    private func removeMovedCleanupItems(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        let moved = Set(paths)
        var changedParents = Set<String>()
        for path in paths {
            var parent = DirectoryCachePatch.parentPath(of: path)
            while let current = parent, changedParents.insert(current).inserted {
                parent = DirectoryCachePatch.parentPath(of: current)
            }
        }
        func wasMoved(_ path: String) -> Bool {
            var candidate = path
            while !candidate.isEmpty && candidate != "/" {
                if moved.contains(candidate) { return true }
                candidate = (candidate as NSString).deletingLastPathComponent
            }
            return false
        }
        func outdated(_ path: String) -> Bool { changedParents.contains(path) || wasMoved(path) }
        if !cleanupCategories.isEmpty {
            cleanupCategories = cleanupCategories.map { category in
                JunkCategory(id: category.id, name: category.name, icon: category.icon, detail: category.detail,
                    defaultChecked: category.defaultChecked, items: category.items.filter { !outdated($0.path) }, warnings: category.warnings)
            }
            checkedJunkIDs = Set(checkedJunkIDs.filter { !outdated($0) })
            cleanupNeedsRefresh = true
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if apps.contains(where: { wasMoved(CleanMacPath.expand($0.path, home: home)) }) {
            apps.removeAll { wasMoved(CleanMacPath.expand($0.path, home: home)) }
            if selectedApp == nil { selectedAppID = nil }
        }
        if selectedApp != nil && (isLoadingRelatedData || relatedItems.contains(where: { outdated($0.path) })) {
            loadRelatedData()
        }
    }

    // MARK: - 缓存浏览

    func scanAppCaches(using scanner: AppCacheScanner = AppCacheScanner()) {
        guard canBrowseAppCaches else { return }
        scanningAppCaches = true
        beginBusy("查找应用和内置库")
        let request = makeToken()
        let work = Task.detached(priority: .userInitiated) {
            await scanner.scan(token: request) { update in
                Task { @MainActor in self.applyProgress(update, for: request) }
            }
        }
        Task {
            let snapshot = await work.value
            guard token === request else { return }
            if request.isCancelled {
                progress = ScanProgress(phase: "缓存扫描已取消，保留上次记录", scannedEntries: progress.scannedEntries, fraction: nil)
            } else {
                checkedCacheIDs = []
                appCaches = snapshot
                progress = ScanProgress(phase: "缓存扫描完成", scannedEntries: snapshot.sources.count, fraction: 1)
            }
            token = nil
            isCancelling = false
            scanningAppCaches = false
            isScanning = isRestoringScanCache
            if isRestoringScanCache {
                progress = ScanProgress(phase: "正在读取上次磁盘记录，完成后可清理", scannedEntries: 0, fraction: nil)
            }
        }
    }

    func setCacheChecked(_ ids: Set<String>, _ checked: Bool) {
        guard canBrowseAppCaches, let snapshot = appCaches else { return }
        if checked {
            checkedCacheIDs.formUnion(ids.filter { snapshot.targets[$0] != nil })
        } else {
            checkedCacheIDs.subtract(ids)
        }
    }

    func appCachePlan() -> CleanupPlan? {
        guard canBrowseAppCaches else { return nil }
        return appCaches?.plan(for: checkedCacheIDs)
    }

    // MARK: - 磁盘卷

    func loadVolumes() {
        volumeTask?.cancel()
        let work = Task.detached(priority: .utility) {
            VolumeScanner().volumes()
        }
        volumeTask = Task { @MainActor [weak self] in
            let loaded = await work.value
            guard !Task.isCancelled else { return }
            self?.volumes = loaded
        }
    }

    // MARK: - 卸载器

    func scanUninstaller() {
        guard !isScanning, !isCleaning else { return }
        beginBusy("读取已安装应用")
        let scanToken = makeToken()
        let operation = uninstallerOperation
        let work = Task.detached(priority: .userInitiated) {
            await operation(scanToken) { update in
                Task { @MainActor in
                    self.applyProgress(update, for: scanToken)
                }
            }
        }
        Task { @MainActor in
            let appList = await work.value
            guard !scanToken.isCancelled else {
                self.finishCancelledPublication(token: scanToken)
                return
            }
            let previousApp = self.selectedApp
            self.apps = appList
            self.hasScannedApps = true
            if let previousApp, self.selectedApp?.identity == previousApp.identity {
                self.loadRelatedData()
            } else {
                self.selectedAppID = nil
            }
            self.progress = ScanProgress(phase: "已读取 \(appList.count) 个应用", scannedEntries: appList.count, fraction: 1)
            self.isScanning = false
        }
    }

    var selectedApp: AppEntry? {
        guard let id = selectedAppID else { return nil }
        return apps.first { $0.id == id }
    }

    var relatedDataReady: Bool {
        selectedAppID != nil && selectedAppID == loadedRelatedAppID
    }

    var relatedDataIsShared: Bool {
        guard let app = selectedApp, !app.bundleIdentifier.isEmpty else { return false }
        return apps.contains { $0.id != app.id && $0.bundleIdentifier.caseInsensitiveCompare(app.bundleIdentifier) == .orderedSame }
    }

    private func loadRelatedData() {
        relatedScanToken?.cancel()
        relatedScanToken = nil
        loadedRelatedAppID = nil
        isLoadingRelatedData = false
        relatedItems = []
        checkedRelatedIDs = []
        guard let app = selectedApp, !app.isSystemApp else { return }
        let request = ScanToken()
        relatedScanToken = request
        isLoadingRelatedData = true
        let operation = relatedDataOperation
        let work = Task.detached(priority: .userInitiated) {
            await operation(app, request)
        }
        Task { @MainActor in
            let items = await work.value
            guard self.relatedScanToken === request, !request.isCancelled, self.selectedAppID == app.id else { return }
            self.relatedItems = items
            self.loadedRelatedAppID = app.id
            self.isLoadingRelatedData = false
        }
    }

    func setRelatedChecked(_ item: JunkItem, _ checked: Bool) {
        guard relatedDataReady, !relatedDataIsShared else { return }
        if checked {
            checkedRelatedIDs.insert(item.id)
        } else {
            checkedRelatedIDs.remove(item.id)
        }
    }

    func uninstallPlan() -> CleanupPlan? {
        guard relatedDataReady, let app = selectedApp, !app.isSystemApp else { return nil }
        let path = CleanMacPath.expand(app.path, home: FileManager.default.homeDirectoryForCurrentUser.path)
        let appTarget = CleanupTarget(path: path, name: app.name, estimatedBytes: app.size, identity: app.identity, reason: "所选应用本体")
        let related = relatedDataIsShared ? [] : relatedItems.filter { checkedRelatedIDs.contains($0.id) }.map(\.target)
        return CleanupPlan(operation: .uninstall(appName: app.name), targets: [appTarget] + related)
    }

    // MARK: - 文件系统浏览

    func isDirectoryExpanded(_ path: String) -> Bool {
        expandedDirectories.contains(path)
    }

    func children(for path: String) -> [DirectoryEntry] {
        directoryChildren[URL(fileURLWithPath: path).standardizedFileURL.path] ?? []
    }

    /// 目录的完整占用（刷新后可用）。
    func directorySize(for path: String) -> Int64? {
        directorySizes[URL(fileURLWithPath: path).standardizedFileURL.path]
    }

    func directoryWarning(for path: String) -> String? {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        if directoryRefreshFailure?.path == normalized { return directoryRefreshFailure?.message }
        return directoryWarnings[normalized]
    }

    func refreshDirectory(_ path: String) {
        guard !isScanning, !isCleaning else { return }
        let root = URL(fileURLWithPath: path).standardizedFileURL.path
        beginBusy("读取目录 \(path)")
        let scanToken = makeToken()
        let previous = publicationState()
        let expansionAtStart = expansionRevision
        let roots = filesystemRoots
        let operation = directoryOperation
        let work = Task.detached(priority: .userInitiated) {
            let outcome = await operation(path, scanToken) { update in
                Task { @MainActor in
                    self.applyProgress(update, for: scanToken)
                }
            }
            try scanToken.checkCancellation()
            guard outcome.rootWasRead != false else {
                throw CocoaError(.fileReadNoPermission,
                    userInfo: [NSLocalizedDescriptionKey: outcome.warningsByPath?[root] ?? "目录已移动或无法读取"])
            }
            await self.beginSnapshotPreparation(token: scanToken)
            let prepared = try ScanPublicationPreparer.directoryRefresh(outcome, root: root, previous: previous,
                roots: roots, token: scanToken) { stage, count in
                Task { @MainActor in self.applyPreparationProgress(stage: stage, count: count, token: scanToken) }
            }
            return (snapshot: prepared, entryCount: outcome.scannedEntryCount ?? outcome.entries.count)
        }
        Task { @MainActor in
            do {
                let prepared = try await work.value
                try await self.publishPreparedSnapshot(prepared.snapshot, token: scanToken, refreshedRoot: root,
                    entryCount: max(prepared.entryCount, self.progress.scannedEntries), expansionAtStart: expansionAtStart)
            } catch is CancellationError {
                self.finishCancelledPublication(token: scanToken)
            } catch {
                guard self.token === scanToken else { return }
                let message = "目录刷新失败：\(error.localizedDescription)。已有记录仍可浏览。"
                self.directoryRefreshFailure = (root, message)
                self.progress = ScanProgress(phase: message, scannedEntries: self.progress.scannedEntries, fraction: nil)
                self.isScanning = false
                self.isCancelling = false
            }
        }
    }

    func toggleDirectory(_ path: String) {
        if expandedDirectories.contains(path) {
            expandedDirectories.remove(path)
        } else {
            expandedDirectories.insert(path)
        }
        expansionRevision &+= 1
        rebuildFilesystemRows()
    }

    func invalidateMovedPaths(_ paths: [String]) async {
        guard !paths.isEmpty else { return }
        removeMovedCleanupItems(paths)
        if let snapshot = appCaches {
            let next = await Task.detached(priority: .userInitiated) { snapshot.invalidating(paths) }.value
            if appCaches?.id == snapshot.id {
                appCaches = next
                checkedCacheIDs.formIntersection(next.targets.keys)
            }
        }
        if observesVolumes { loadVolumes() }
        let previous = publicationState()
        let roots = filesystemRoots
        let expansionAtStart = expansionRevision
        let previousLibraries = libraryResults
        let work = Task.detached(priority: .utility) {
            let updated = try ScanPublicationPreparer.invalidating(paths, previous: previous, roots: roots)
            let removed = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
            var affectedParents = Set<String>()
            for path in removed {
                var parent = DirectoryCachePatch.parentPath(of: path)
                while let current = parent, affectedParents.insert(current).inserted {
                    parent = DirectoryCachePatch.parentPath(of: current)
                }
            }
            var changedSources = Set<String>()
            var refreshNeeded = Set<String>()
            var libraries: [String: [DiskItem]] = [:]
            for (source, items) in previousLibraries {
                libraries[source] = items.compactMap { item -> DiskItem? in
                    var cursor: String? = item.absolutePath
                    while let path = cursor {
                        if removed.contains(path) { changedSources.insert(source); return nil }
                        cursor = DirectoryCachePatch.parentPath(of: path)
                    }
                    if affectedParents.contains(item.absolutePath) {
                        changedSources.insert(source)
                        if let size = updated.patch?.sizes[item.absolutePath] { return item.withSize(size) }
                        refreshNeeded.insert(source)
                        return nil
                    }
                    return item
                }.sorted { $0.size > $1.size }
            }
            return (updated, libraries, changedSources, refreshNeeded)
        }
        do {
            let (updated, libraries, changedSources, refreshNeeded) = try await work.value
            result = updated.summary
            directoryChildren = updated.children
            directorySizes = updated.sizes
            directoryWarnings = updated.warnings
            directoryRevision &+= 1
            rowToken?.cancel()
            if expansionAtStart == expansionRevision {
                filesystemRows = updated.rows
            } else {
                rebuildFilesystemRows()
            }
            if !changedSources.isEmpty {
                libraryResults = libraries
                for source in refreshNeeded { libraryDiagnostics[source, default: LibraryScanDiagnostics()].needsRefresh = true }
                libraryItems = libraries[librarySource.rawValue] ?? []
            }
            await persistScanCache(patch: updated.patch)
            if !changedSources.isEmpty { await persistLibraryCache() }
        } catch {
            cacheStatus = "更新清理后的扫描记录失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 开发库

    func showCachedLibraries(_ source: LibrarySource) {
        librarySource = source
        libraryItems = libraryResults[source.rawValue] ?? []
    }

    var libraryHasResult: Bool { libraryResults[librarySource.rawValue] != nil }
    var libraryUnreadableCount: Int? { libraryDiagnostics[librarySource.rawValue]?.unreadableCount }
    var libraryDiscoveryLimited: Bool { libraryDiagnostics[librarySource.rawValue]?.discoveryLimited == true }
    var libraryNeedsRefresh: Bool { libraryDiagnostics[librarySource.rawValue]?.needsRefresh == true }

    func queryLibraries(_ source: LibrarySource) {
        guard !isScanning, !isCleaning else { return }
        librarySource = source
        beginBusy("查询 \(source.rawValue) 库")
        let scanToken = makeToken()
        let work = Task.detached(priority: .userInitiated) {
            await LibraryScanner().scan(source: source, token: scanToken) { update in
                Task { @MainActor in
                    self.applyProgress(update, for: scanToken)
                }
            }
        }
        Task { @MainActor in
            let outcome = await work.value
            guard !scanToken.isCancelled else { self.finishCancelledPublication(token: scanToken); return }
            self.libraryResults[source.rawValue] = outcome.items
            self.libraryDiagnostics[source.rawValue] = outcome.diagnostics
            if self.librarySource == source { self.libraryItems = outcome.items }
            self.progress = ScanProgress(phase: "库查询完成 · 找到 \(outcome.items.count) 项",
                scannedEntries: self.progress.scannedEntries, fraction: 1)
            await self.persistLibraryCache()
            self.isScanning = false
        }
    }

    private func persistLibraryCache() async {
        isCommittingSnapshot = true
        defer { isCommittingSnapshot = false }
        do {
            try await cacheStore.saveLibraries(source: librarySource.rawValue, results: libraryResults, diagnostics: libraryDiagnostics)
        } catch {
            cacheStatus = "开发库记录保存失败：\(error.localizedDescription)"
        }
    }

    private func rebuildFilesystemRows() {
        rowToken?.cancel()
        let token = ScanToken()
        rowToken = token
        let roots = filesystemRoots
        let children = directoryChildren
        let sizes = directorySizes
        let expanded = expandedDirectories
        let work = Task.detached(priority: .userInitiated) {
            try ScanPublicationPreparer.filesystemRows(roots: roots, children: children, sizes: sizes, expanded: expanded, token: token)
        }
        Task { @MainActor [weak self] in
            guard let rows = try? await work.value, let self, self.rowToken === token, !token.isCancelled else { return }
            self.filesystemRows = rows
        }
    }
}
