import Foundation

/// 全盘扫描 worker 的局部结果（最后合并，无锁竞争）。
nonisolated struct ScanWorkerResult: Sendable {
    var topFiles: [DiskItem] = []
    var folderSizes: [String: Int64] = [:]
    var errors: [String] = []
    var unreadableCount = 0
    var permissionErrorCount = 0
    var excludedMountCount = 0
    var warningsByPath: [String: String] = [:]
    var childrenByPath: [String: [DirectoryEntry]] = [:]

    mutating func recordError(_ error: Error, path: String) {
        unreadableCount += 1
        let nsError = error as NSError
        if (nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.fileReadNoPermission.rawValue)
            || (nsError.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(nsError.code)) {
            permissionErrorCount += 1
        }
        if errors.count < 100 { errors.append("\(path): \(error.localizedDescription)") }
    }
}

/// 扫描指定根目录，统计大文件、大型目录与应用残留。
/// 使用 4 个并行 worker 共享一个目录队列，显著缩短全盘分析时间。
nonisolated struct DiskScanner {
    private let fileManager = FileManager.default
    private let maxResults = 250
    private let progressInterval = 2_000
    private let workerCount = 4

    private var homeURL: URL { fileManager.homeDirectoryForCurrentUser }

    static let configuredRootPaths = ["/Users", "/Applications", "/System/Applications", "/Library", "/opt", "/usr/local"]

    func scan(token: ScanToken? = nil, progress: @escaping @Sendable (ScanProgress) -> Void = { _ in }) async -> ScanResult {
        let start = Date()
        let installedApps = AppInventory().apps(token: token)
        progress(ScanProgress(phase: "已读取 \(installedApps.count) 个已安装应用，启动并行分析", scannedEntries: 0, fraction: nil))

        let identities = ScanDirectoryIdentities()
        var initial = ScanWorkerResult()
        let roots = Self.configuredRootPaths.compactMap { path -> QueueItem? in
            switch identities.claim(URL(fileURLWithPath: path, isDirectory: true)) {
            case .accepted(let item): return item
            case .unreadable(let code) where code != ENOENT:
                let error = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                initial.recordError(error, path: path)
                initial.warningsByPath[path] = error.localizedDescription
                return nil
            default: return nil
            }
        }
        let queue = DirectoryQueue(workerCount: workerCount, roots: roots)
        let counter = EntryCounter(limit: Int.max)

        var merged = await withTaskGroup(of: ScanWorkerResult.self, returning: ScanWorkerResult.self) { group in
            for _ in 0..<workerCount {
                group.addTask {
                    await self.workerScan(queue: queue, identities: identities, counter: counter, token: token, progress: progress)
                }
            }
            var merged = initial
            for await result in group {
                if token?.isCancelled == true { await queue.finish(); continue }
                merged.topFiles.append(contentsOf: result.topFiles)
                merged.errors.append(contentsOf: result.errors.prefix(max(0, 100 - merged.errors.count)))
                merged.unreadableCount += result.unreadableCount
                merged.permissionErrorCount += result.permissionErrorCount
                merged.excludedMountCount += result.excludedMountCount
                merged.warningsByPath.merge(result.warningsByPath) { _, new in new }
                merged.childrenByPath.merge(result.childrenByPath) { _, new in new }
                for (path, size) in result.folderSizes {
                    if token?.isCancelled == true { break }
                    merged.folderSizes[path, default: 0] += size
                }
            }
            return merged
        }

        // 流式 top-K：不物化全部目录、不全量排序；
        // 受系统保护的根目录（/Users、/Applications 等）不进入可删除列表。
        ScanDirectoryIdentities.rollUp(&merged.folderSizes, token: token)
        let home = homeURL.path
        let installedIDs = Set(installedApps.map { $0.bundleIdentifier.lowercased() })
        var topFolders: [DiskItem] = []
        var residues: [DiskItem] = []
        for (path, size) in merged.folderSizes {
            if token?.isCancelled == true { break }
            if CleanupEngine.isProtectedPath(path, home: home) { continue }
            let url = URL(fileURLWithPath: path)
            if size > 0 && (topFolders.count < maxResults || size > (topFolders.last?.size ?? 0)) {
                let item = makeItem(path: url, size: size, kind: .folder, isHidden: CleanMacPath.isHidden(path))
                consider(item, in: &topFolders)
            }
            if size > 0 && (residues.count < maxResults || size > (residues.last?.size ?? 0)),
               let evidence = Self.residueEvidence(for: url, installedIDs: installedIDs, homePath: home) {
                consider(makeItem(path: url, size: size, kind: .folder, isHidden: CleanMacPath.isHidden(path),
                    residueEvidence: evidence), in: &residues)
            }
        }
        func withIdentity(_ item: DiskItem) -> DiskItem {
            var item = item
            item.identity = identities.identity(for: item.absolutePath)
            return item
        }
        let finalFiles = Array(merged.topFiles.sorted { $0.size > $1.size }.prefix(maxResults))
        let entryCount = counter.current()
        let reachedLimit = counter.didReachLimit()

        for path in merged.childrenByPath.keys {
            if token?.isCancelled == true { break }
            merged.childrenByPath[path] = merged.childrenByPath[path]!.map { entry in
                guard entry.isDirectory else { return entry }
                let size = merged.folderSizes[entry.path, default: 0]
                return DirectoryEntry(id: entry.id, name: entry.name, path: entry.path, size: size, sizeText: CleanMacFormat.bytes(size), depth: 1, isHidden: entry.isHidden)
            }.sorted { $0.size > $1.size }
        }
        if merged.unreadableCount > 0 || merged.excludedMountCount > 0 {
            let warning = "本次扫描有 \(merged.unreadableCount) 项无法读取，跳过 \(merged.excludedMountCount) 个卷边界。"
            for root in roots { merged.warningsByPath[root.root] = warning }
        }
        let snapshot = DirectoryScanResult(unreadableCount: merged.unreadableCount, cancelled: token?.isCancelled == true,
            childrenByPath: merged.childrenByPath, sizesByPath: merged.folderSizes, scannedEntryCount: entryCount,
            excludedMountCount: merged.excludedMountCount, warningsByPath: merged.warningsByPath)
        return ScanResult(
            generatedAt: CleanMacFormat.timestamp(),
            duration: Date().timeIntervalSince(start),
            entryCount: entryCount,
            installedApps: installedApps,
            largestFiles: finalFiles,
            largestFolders: topFolders.map(withIdentity),
            residues: residues.map(withIdentity),
            errors: merged.errors,
            scanLimitReached: reachedLimit,
            cancelled: token?.isCancelled == true,
            directorySnapshot: snapshot, scanRoots: roots.map(\.root), unreadableCount: merged.unreadableCount,
            permissionErrorCount: merged.permissionErrorCount, excludedMountCount: merged.excludedMountCount
        )
    }

    /// 单个并行 worker：从队列领取目录，枚举子项，子目录放回队列。
    private func workerScan(queue: DirectoryQueue, identities: ScanDirectoryIdentities, counter: EntryCounter,
                            token: ScanToken?, progress: @escaping @Sendable (ScanProgress) -> Void) async -> ScanWorkerResult {
        var result = ScanWorkerResult()
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .isHiddenKey]
        let prefetchKeys = Array(keys)

        loop: while true {
            if token?.isCancelled == true {
                await queue.finish()
                break
            }
            guard let item = await queue.pop() else { break }
            let directoryPath = item.url.path
            result.childrenByPath[directoryPath] = []
            result.folderSizes[directoryPath, default: 0] += 0
            let children: [URL]
            do {
                children = try fileManager.contentsOfDirectory(at: item.url, includingPropertiesForKeys: prefetchKeys, options: [])
            } catch {
                result.recordError(error, path: displayPath(item.url))
                result.warningsByPath[directoryPath] = error.localizedDescription
                continue
            }
            var subdirectories: [QueueItem] = []
            for child in children {
                if token?.isCancelled == true { await queue.finish(); break loop }
                let count = counter.reserve()
                if count < 0 {
                    await queue.finish()
                    break loop
                }
                if count.isMultiple(of: progressInterval) {
                    progress(ScanProgress(phase: "读取目录与文件", scannedEntries: count, fraction: nil))
                }
                do {
                    let values = try child.resourceValues(forKeys: keys)
                    if values.isSymbolicLink == true { continue }
                    let normalized = child.standardizedFileURL
                    let isDirectory = values.isDirectory == true
                    if isDirectory {
                        switch identities.claim(normalized, under: item) {
                        case .accepted(let next): subdirectories.append(next)
                        case .duplicate: continue
                        case .outsideVolume: result.excludedMountCount += 1; continue
                        case .unreadable(let code):
                            result.recordError(NSError(domain: NSPOSIXErrorDomain, code: Int(code)), path: displayPath(normalized))
                            continue
                        }
                    }
                    let size = isDirectory ? 0 : Int64(values.fileSize ?? 0)
                    let sizeText = isDirectory ? "" : CleanMacFormat.bytes(size)
                    result.childrenByPath[directoryPath, default: []].append(DirectoryEntry(id: normalized.path,
                        name: normalized.lastPathComponent, path: normalized.path, size: size, sizeText: sizeText,
                        depth: 1, isHidden: values.isHidden == true, isDirectory: isDirectory))
                    result.folderSizes[directoryPath, default: 0] += size
                    if size > 0 && (result.topFiles.count < maxResults || size > (result.topFiles.last?.size ?? 0)) {
                        var candidate = makeItem(path: normalized, size: size, kind: .file,
                            isHidden: values.isHidden == true, sizeText: sizeText)
                        candidate.identity = ScanDirectoryIdentities.fileIdentity(for: normalized.path, size: size)
                        consider(candidate, in: &result.topFiles)
                    }
                } catch {
                    result.recordError(error, path: displayPath(child))
                }
            }
            await queue.push(subdirectories)
        }
        return result
    }

    /// 只保留最大的 N 个文件：未满时追加排序，满时二分定位插入，
    /// 避免每条记录都触发整段排序。
    private func consider(_ item: DiskItem, in buffer: inout [DiskItem]) {
        var lo = 0
        var hi = buffer.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if buffer[mid].size >= item.size {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        buffer.insert(item, at: lo)
        if buffer.count > maxResults { buffer.removeLast() }
    }

    private func makeItem(path: URL, size: Int64, kind: DiskItemKind, isHidden: Bool,
                          sizeText: String? = nil, residueEvidence: String? = nil) -> DiskItem {
        DiskItem(
            id: path.path,
            name: path.lastPathComponent,
            absolutePath: path.path,
            path: displayPath(path),
            size: size,
            sizeText: sizeText ?? CleanMacFormat.bytes(size),
            source: residueEvidence == nil ? sourceLabel(path) : "待核实的应用数据",
            evidence: residueEvidence ?? "",
            kind: kind,
            isResidue: residueEvidence != nil,
            isHidden: isHidden
        )
    }

    static func residueEvidence(for path: URL, installedIDs: Set<String>, homePath: String) -> String? {
        let dataRoots: Set<String> = ["Application Support", "Caches", "Containers", "Group Containers", "Logs", "Preferences", "Saved Application State"]
        let prefix = homePath + "/Library/"
        guard path.path.hasPrefix(prefix) else { return nil }
        let parts = path.path.dropFirst(prefix.count).split(separator: "/")
        guard parts.count == 2, dataRoots.contains(String(parts[0])) else { return nil }
        let identifier = path.lastPathComponent.lowercased()
        guard identifier.range(of: "^(com|org|net|io|app)\\.[a-z0-9_-]+(\\.[a-z0-9_-]+)+$", options: .regularExpression) != nil,
              !identifier.hasPrefix("com.apple."), !installedIDs.contains(identifier) else { return nil }
        return "路径包含 Bundle Identifier \(identifier)，本次应用清单未匹配。请核实其用途与归属。"
    }

    private func sourceLabel(_ path: URL) -> String {
        let components = Set(path.pathComponents)
        if components.contains("Caches") { return "应用缓存 / macOS 缓存" }
        if components.contains("Application Support") { return "应用数据（Application Support）" }
        if components.contains("Containers") || components.contains("Group Containers") { return "沙盒应用容器" }
        if components.contains("Logs") { return "应用日志" }
        if components.contains("Downloads") { return "下载目录" }
        if components.contains("Desktop") { return "桌面" }
        if components.contains("Applications") { return "已安装应用" }
        return "用户文件或其他来源"
    }

    private func displayPath(_ url: URL) -> String {
        CleanMacPath.display(url.path, home: homeURL.path)
    }
}
