import Foundation
import Darwin

// MARK: - 并行调度基础设施

nonisolated struct QueueItem: Sendable {
    let url: URL
    let root: String
    let device: dev_t
    let dataDevice: dev_t?
}

/// Idle workers suspend without occupying a cooperative executor thread.
actor DirectoryQueue {
    private var items: [QueueItem]
    private var waiters: [CheckedContinuation<QueueItem?, Never>] = []
    private var finished = false
    private let totalWorkers: Int

    init(workerCount: Int, roots: [QueueItem]) {
        self.totalWorkers = workerCount
        self.items = roots
    }

    func push(_ newItems: [QueueItem]) {
        guard !finished, !newItems.isEmpty else { return }
        items.append(contentsOf: newItems)
        while !waiters.isEmpty, let item = items.popLast() {
            waiters.removeLast().resume(returning: item)
        }
    }

    func finish() {
        guard !finished else { return }
        finished = true
        items.removeAll()
        for waiter in waiters { waiter.resume(returning: nil) }
        waiters.removeAll()
    }

    func pop() async -> QueueItem? {
        if finished { return nil }
        if let item = items.popLast() { return item }
        if waiters.count + 1 == totalWorkers {
            finish()
            return nil
        }
        return await withCheckedContinuation { waiters.append($0) }
    }
}

/// Directory aliases, firmlinks and mounted volumes can expose the same tree
/// under multiple paths. Claims are per scan and use filesystem identity.
nonisolated final class ScanDirectoryIdentities: @unchecked Sendable {
    enum Claim { case accepted(QueueItem), duplicate, outsideVolume, unreadable(Int32) }
    private struct Identity: Hashable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int64
        let birthNanoseconds: Int64

        init(_ captured: CleanupFileIdentity) {
            device = captured.device
            inode = captured.inode
            birthSeconds = captured.birthSeconds
            birthNanoseconds = captured.birthNanoseconds
        }
    }

    private let lock = NSLock()
    private var claimed: [Identity: String] = [:]

    func claim(_ url: URL, under parent: QueueItem? = nil) -> Claim {
        let path = url.path
        if parent?.root == "/", path == "/Volumes" || path == "/System/Volumes" {
            // Scan macOS through the logical paths and offer other volumes as
            // separate roots. The APFS backing tree duplicates those paths.
            return .outsideVolume
        }
        var info = stat()
        let flags = parent == nil ? 0 : AT_SYMLINK_NOFOLLOW
        let status = path.withCString { fstatat(AT_FDCWD, $0, &info, flags) }
        guard status == 0 else { return .unreadable(errno) }
        guard info.st_mode & S_IFMT == S_IFDIR else { return .unreadable(ENOTDIR) }
        if let parent, info.st_dev != parent.device, info.st_dev != parent.dataDevice { return .outsideVolume }
        let identity = Identity(Self.fileIdentity(info))
        guard lock.withLock({
            guard claimed[identity] == nil else { return false }
            claimed[identity] = path
            return true
        }) else { return .duplicate }
        if let parent {
            return .accepted(QueueItem(url: url, root: parent.root, device: parent.device, dataDevice: parent.dataDevice))
        }
        var dataVolume = stat()
        let dataDevice = path == "/" && fstatat(AT_FDCWD, "/System/Volumes/Data", &dataVolume, 0) == 0
            ? dataVolume.st_dev : nil
        return .accepted(QueueItem(url: url, root: path, device: info.st_dev, dataDevice: dataDevice))
    }

    func identity(for path: String) -> CleanupFileIdentity? {
        guard let current = CleanupFileIdentity.capture(at: path), !current.isSymbolicLink,
              lock.withLock({ claimed[Identity(current)] == path }) else { return nil }
        return current
    }

    static func fileIdentity(for path: String, size: Int64) -> CleanupFileIdentity? {
        var info = stat()
        guard path.withCString({ lstat($0, &info) }) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size == size else { return nil }
        return fileIdentity(info)
    }

    private static func fileIdentity(_ info: stat) -> CleanupFileIdentity {
        CleanupFileIdentity(device: info.st_dev, inode: info.st_ino,
            birthSeconds: Int64(info.st_birthtimespec.tv_sec), birthNanoseconds: Int64(info.st_birthtimespec.tv_nsec),
            fileType: UInt32(info.st_mode) & UInt32(S_IFMT))
    }

    /// Add each directory's immediate file total to its parents once.
    static func rollUp(_ sizes: inout [String: Int64], token: ScanToken?) {
        var levels: [Int: [String]] = [:]
        for path in sizes.keys where path != "/" {
            if token?.isCancelled == true { return }
            let depth = path.utf8.reduce(0) { $1 == 47 ? $0 + 1 : $0 }
            levels[depth, default: []].append(path)
        }
        for depth in levels.keys.sorted(by: >) {
            for path in levels[depth] ?? [] {
                if token?.isCancelled == true { return }
                guard let parent = parentPath(of: path), sizes[parent] != nil else { continue }
                sizes[parent, default: 0] += sizes[path, default: 0]
            }
        }
    }

    static func parentPath(of path: String) -> String? {
        guard path != "/", let slash = path.lastIndex(of: "/") else { return nil }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }
}

/// 线程安全的全局条目计数器，同时承担扫描上限判断。
nonisolated final class EntryCounter: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var count = 0
    private var limitReached = false

    init(limit: Int) { self.limit = limit }

    /// 申请处理一个条目；达到上限后返回 -1 且不再自增。
    func reserve() -> Int {
        lock.lock()
        defer { lock.unlock() }
        if count >= limit {
            limitReached = true
            return -1
        }
        count += 1
        return count
    }

    func current() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func didReachLimit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return limitReached
    }
}

/// 线程安全的下标分发器：多个 worker 轮流领取 0..<limit 的任务下标。
nonisolated final class WorkIndex: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var next = 0
    private var processed = 0

    init(limit: Int) { self.limit = limit }

    func nextIndex() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard next < limit else { return nil }
        let index = next
        next += 1
        return index
    }

    func bumpProcessed() -> Int {
        lock.lock()
        defer { lock.unlock() }
        processed += 1
        return processed
    }
}
