import Foundation
import CryptoKit

/// 单目录扫描 worker 的局部结果（最后合并，无锁竞争）。
nonisolated struct DirectoryWorkerResult: Sendable {
    var folderSizes: [String: Int64] = [:]
    var directChildren: [String: URL] = [:]
    var unreadableCount = 0
    var excludedMountCount = 0
    var rootWasRead = false
    var childrenByPath: [String: [DirectoryEntry]] = [:]
    var warningsByPath: [String: String] = [:]
}

/// 扫描一个目录树，返回其直接子目录的占用大小（含隐藏目录）。
/// 使用 4 个并行 worker 共享目录队列。
nonisolated struct DirectoryScanner {
    private let fileManager = FileManager.default
    private let workerCount = 4

    /// 返回 (直接子目录列表, 根目录自身的完整占用)。
    /// 根目录大小包含了其下所有子目录与文件的累计占用，
    /// 供界面把子目录的占用递归汇总到父目录上显示。
    func scanDirectory(at root: URL, token: ScanToken? = nil, includeRootWhenEmpty: Bool = false, retainTree: Bool = false, progress: @escaping @Sendable (ScanProgress) -> Void = { _ in }) async -> DirectoryScanResult {
        let root = root.standardizedFileURL
        let identities = ScanDirectoryIdentities()
        let rootItem: QueueItem
        switch identities.claim(root) {
        case .accepted(let item):
            rootItem = item
        case .unreadable(let code):
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            return DirectoryScanResult(unreadableCount: 1, scannedEntryCount: 0, rootWasRead: false,
                warningsByPath: [root.path: error.localizedDescription])
        default:
            return DirectoryScanResult(unreadableCount: 1, scannedEntryCount: 0, rootWasRead: false)
        }
        let queue = DirectoryQueue(workerCount: workerCount, roots: [rootItem])
        let counter = EntryCounter(limit: Int.max)

        var merged = await withTaskGroup(of: DirectoryWorkerResult.self, returning: DirectoryWorkerResult.self) { group in
            for _ in 0..<workerCount {
                group.addTask {
                    await self.workerDirectory(queue: queue, identities: identities, counter: counter,
                        root: root, token: token, retainTree: retainTree, progress: progress)
                }
            }
            var merged = DirectoryWorkerResult()
            for await result in group {
                if token?.isCancelled == true { await queue.finish(); continue }
                merged.unreadableCount += result.unreadableCount
                merged.excludedMountCount += result.excludedMountCount
                merged.rootWasRead = merged.rootWasRead || result.rootWasRead
                merged.childrenByPath.merge(result.childrenByPath) { _, new in new }
                merged.warningsByPath.merge(result.warningsByPath) { _, new in new }
                for (path, size) in result.folderSizes {
                    if token?.isCancelled == true { break }
                    merged.folderSizes[path, default: 0] += size
                }
                for (path, url) in result.directChildren {
                    merged.directChildren[path] = url
                }
            }
            return merged
        }

        if token?.isCancelled == true { return DirectoryScanResult(cancelled: true) }

        ScanDirectoryIdentities.rollUp(&merged.folderSizes, token: token)
        let rootSize = merged.folderSizes[root.path, default: 0]
        var entries = merged.directChildren.map { path, url in
            let size = merged.folderSizes[path, default: 0]
            let hidden = (try? url.resourceValues(forKeys: [.isHiddenKey]).isHidden) ?? url.lastPathComponent.hasPrefix(".")
            return DirectoryEntry(id: path, name: url.lastPathComponent, path: path, size: size, sizeText: CleanMacFormat.bytes(size), depth: 1, isHidden: hidden == true)
        }
        if includeRootWhenEmpty && entries.isEmpty && merged.rootWasRead {
            entries.append(DirectoryEntry(id: root.path, name: root.lastPathComponent, path: root.path, size: rootSize, sizeText: CleanMacFormat.bytes(rootSize), depth: 0, isHidden: root.lastPathComponent.hasPrefix(".")))
        }
        if retainTree {
            for path in merged.childrenByPath.keys {
                if token?.isCancelled == true { return DirectoryScanResult(cancelled: true) }
                merged.childrenByPath[path] = merged.childrenByPath[path]!.map { entry in
                    var updated = entry
                    if updated.isDirectory {
                        let size = merged.folderSizes[entry.path, default: 0]
                        updated = DirectoryEntry(id: entry.id, name: entry.name, path: entry.path, size: size, sizeText: CleanMacFormat.bytes(size), depth: 1, isHidden: entry.isHidden)
                    }
                    return updated
                }.sorted { $0.size > $1.size }
            }
        }
        let entryIdentities = includeRootWhenEmpty
            ? Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
                identities.identity(for: entry.path).map { (entry.path, $0) }
            })
            : nil
        return DirectoryScanResult(entries: entries.sorted { $0.size > $1.size }, rootSize: rootSize,
            unreadableCount: merged.unreadableCount, cancelled: token?.isCancelled == true,
            childrenByPath: merged.childrenByPath, sizesByPath: merged.folderSizes, scannedEntryCount: counter.current(),
            excludedMountCount: merged.excludedMountCount, rootWasRead: merged.rootWasRead, warningsByPath: merged.warningsByPath,
            entryIdentities: entryIdentities)
    }

    private func workerDirectory(queue: DirectoryQueue, identities: ScanDirectoryIdentities, counter: EntryCounter,
                                 root: URL, token: ScanToken?, retainTree: Bool,
                                 progress: @escaping @Sendable (ScanProgress) -> Void) async -> DirectoryWorkerResult {
        var result = DirectoryWorkerResult()
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .isHiddenKey]
        let prefetchKeys = Array(keys)

        loop: while true {
            if token?.isCancelled == true {
                await queue.finish()
                break
            }
            guard let item = await queue.pop() else { break }
            let directoryPath = item.url.path
            if retainTree { result.childrenByPath[directoryPath] = [] }
            result.folderSizes[directoryPath, default: 0] += 0
            let children: [URL]
            do {
                children = try fileManager.contentsOfDirectory(at: item.url, includingPropertiesForKeys: prefetchKeys, options: [])
                if directoryPath == root.path { result.rootWasRead = true }
            } catch {
                result.unreadableCount += 1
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
                if count.isMultiple(of: 2_000) {
                    progress(ScanProgress(phase: "刷新 \(root.path)", scannedEntries: count, fraction: nil))
                }
                guard let values = try? child.resourceValues(forKeys: keys) else {
                    result.unreadableCount += 1
                    continue
                }
                guard values.isSymbolicLink != true else { continue }
                let normalized = child.standardizedFileURL
                let isDirectory = values.isDirectory == true
                if isDirectory {
                    switch identities.claim(normalized, under: item) {
                    case .accepted(let next):
                        subdirectories.append(next)
                        if directoryPath == root.path { result.directChildren[normalized.path] = normalized }
                    case .duplicate: continue
                    case .outsideVolume: result.excludedMountCount += 1; continue
                    case .unreadable: result.unreadableCount += 1; continue
                    }
                }
                let size = isDirectory ? 0 : Int64(values.fileSize ?? 0)
                if retainTree {
                    result.childrenByPath[directoryPath, default: []].append(DirectoryEntry(id: normalized.path,
                        name: normalized.lastPathComponent, path: normalized.path, size: size,
                        sizeText: isDirectory ? "" : CleanMacFormat.bytes(size), depth: 1,
                        isHidden: values.isHidden == true, isDirectory: isDirectory))
                }
                result.folderSizes[directoryPath, default: 0] += size
            }
            await queue.push(subdirectories)
        }
        return result
    }

    /// 递归统计目录（或文件）的总大小，跳过符号链接，支持取消。
    func sizeOf(_ url: URL, token: ScanToken? = nil) -> Int64 {
        // 符号链接根只按链接本身计，避免删除时 freed 字节被高估
        if let linkValues = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey]),
           linkValues.isSymbolicLink == true {
            return Int64(linkValues.fileSize ?? 0)
        }
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        guard isDir.boolValue else {
            return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return measureDirectory(url, token: token).size
    }

    /// 可勾选缓存随计量记录子树元数据。普通大小查询不排序，也不读取额外属性。
    func measureDirectory(_ url: URL, token: ScanToken?, recordChanges: Bool = false, maxEntries: Int = 1_000_000,
                          heartbeat: () -> Void = {}) -> (size: Int64, complete: Bool, digest: Data?, issue: CacheReadIssue?) {
        let identities = ScanDirectoryIdentities()
        let root: QueueItem
        switch identities.claim(url) {
        case .accepted(let item): root = item
        case .unreadable(let code): return (0, false, nil, .posix(code))
        default: return (0, false, nil, .volume)
        }
        var issue: CacheReadIssue?
        func note(_ problem: CacheReadIssue) {
            if issue == nil || issue == .link || problem == .denied { issue = problem }
        }
        var total: Int64 = 0
        var stack = [root]
        var visited = 0
        var hash = SHA256()
        var keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        if recordChanges { keys += [.fileIdentifierKey, .contentModificationDateKey, .isRegularFileKey] }
        let valueKeys = Set(keys)
        // 先检查上限，避免弹出最后一个未读目录后将部分统计误判为完整结果。
        while visited < maxEntries, let directory = stack.popLast() {
            if token?.isCancelled == true { return (total, false, nil, .waiting) }
            var children: [URL]
            do {
                children = try fileManager.contentsOfDirectory(at: directory.url, includingPropertiesForKeys: keys, options: [])
            } catch {
                note(.classify(error))
                continue
            }
            heartbeat()
            if token?.isCancelled == true { return (total, false, nil, .waiting) }
            if children.count > maxEntries - visited { note(.limit) }
            if recordChanges && issue == nil {
                children.sort { $0.absoluteString.utf8.lexicographicallyPrecedes($1.absoluteString.utf8) }
            }
            for child in children {
                if token?.isCancelled == true { return (total, false, nil, .waiting) }
                if visited >= maxEntries { return (total, false, nil, .limit) }
                visited += 1
                if visited.isMultiple(of: 256) { heartbeat() }
                let values: URLResourceValues
                do { values = try child.resourceValues(forKeys: valueKeys) }
                catch { note(.classify(error)); continue }
                if values.isSymbolicLink == true {
                    if recordChanges { note(.link) }
                    continue
                }
                if recordChanges && issue == nil {
                    // 仅保存摘要，不读取文件内容。路径以 NUL 分隔，后跟固定宽度的文件属性。
                    if let inode = values.fileIdentifier, let date = values.contentModificationDate,
                       values.isDirectory == true || values.isRegularFile == true {
                        var row = Data(child.path.utf8)
                        row.append(0)
                        let fields = (inode, date.timeIntervalSinceReferenceDate.bitPattern,
                                      values.isDirectory == true ? Int64(-1) : Int64(values.fileSize ?? 0))
                        withUnsafeBytes(of: fields) { row.append(contentsOf: $0) }
                        hash.update(data: row)
                    } else {
                        note(.unreadable)
                    }
                }
                if values.isDirectory == true {
                    switch identities.claim(child, under: directory) {
                    case .accepted(let next): stack.append(next)
                    case .duplicate: if recordChanges { note(.volume) }
                    case .outsideVolume: note(.volume)
                    case .unreadable(let code): note(.posix(code))
                    }
                } else if let size = values.fileSize {
                    total += Int64(size)
                } else {
                    note(.unreadable)
                }
            }
        }
        if !stack.isEmpty { note(.limit) }
        return (total, issue == nil, recordChanges && issue == nil ? Data(hash.finalize()) : nil, issue)
    }
}
