import Foundation
import Darwin

nonisolated enum CacheReadIssue: String, CaseIterable, Sendable {
    case waiting = "读取超时"
    case deferred = "尚未读取"
    case denied = "系统限制访问"
    case permission = "文件权限不足"
    case link = "含符号链接"
    case unexpected = "路径异常"
    case changed = "扫描期间有变化"
    case limit = "超出统计上限"
    case volume = "跨卷或重复目录"
    case unreadable = "读取不完整"

    static func posix(_ code: Int32) -> Self {
        switch code {
        case EPERM: .denied
        case EACCES: .permission
        case ENOENT, ENOTDIR: .changed
        case ELOOP: .link
        default: .unreadable
        }
    }

    static func classify(_ error: Error) -> Self {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain { return posix(Int32(clamping: error.code)) }
        if let inner = error.userInfo[NSUnderlyingErrorKey] as? NSError, inner.domain == NSPOSIXErrorDomain {
            return posix(Int32(clamping: inner.code))
        }
        if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoPermissionError { return .permission }
        return .unreadable
    }

    var advice: String {
        switch self {
        case .waiting: "读取未及时返回。若 macOS 正在询问授权，请处理提示后重试。"
        case .deferred: "其他目录仍在等待系统响应，本次未发起读取。稍后重试。"
        case .denied: "系统拒绝了读取请求（EPERM）。可保留原状，或检查「隐私与安全性」中的授权。"
        case .permission: "请检查目录的读取权限。"
        case .link: "已跳过链接及其目标，保留整个缓存目录。"
        case .unexpected: "路径指向其他位置或不是目录，已跳过。"
        case .changed: "请退出相关应用后重新扫描。"
        case .limit: "单个目录达到 100 万项上限，仅显示已统计的大小。"
        case .volume: "已跳过挂载点或重复目录，原位置保留。"
        case .unreadable: "未能读取全部条目或属性。请检查目录是否可用后重试。"
        }
    }
}

nonisolated struct CacheWarning: Hashable, Sendable {
    let issue: CacheReadIssue
    let path: String
    var summary: String { issue.rawValue + " · " + path }
}

nonisolated enum CacheSourceKind: String, CaseIterable, Identifiable, Sendable {
    case application = "应用"
    case framework = "内置库"
    case developer = "开发库"
    var id: Self { self }
}

nonisolated struct AppCacheLocation: Identifiable, Sendable {
    var id: String { path }
    let path: String
    let displayPath: String
    let name: String
    let size: Int64
    let identity: CleanupFileIdentity
    let lockedReason: String?
    let shared: Bool
    let digest: Data?
    var selectable: Bool { size > 0 && lockedReason == nil && !shared && digest != nil }
}

nonisolated struct AppCacheSource: Identifiable, Sendable {
    /// 来源路径区分同名应用和每个应用各自携带的同名框架。
    let id: String
    let name: String
    let kind: CacheSourceKind
    var bundleID = ""
    var hostID: String?
    var system = false
    var developer: LibrarySource?
    var locations: [AppCacheLocation] = []
    var warnings: [CacheWarning] = []

    var size: Int64 { locations.reduce(0) { $0 + ($1.shared ? 0 : $1.size) } }
    var selectableIDs: Set<String> { Set(locations.lazy.filter(\.selectable).map(\.id)) }

    func matches(_ query: String) -> Bool {
        query.isEmpty || name.localizedCaseInsensitiveContains(query) ||
            bundleID.localizedCaseInsensitiveContains(query) || id.localizedCaseInsensitiveContains(query) ||
            locations.contains { $0.displayPath.localizedCaseInsensitiveContains(query)
                || $0.path.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query) }
    }
}

nonisolated struct AppCacheSnapshot: Sendable {
    let id = UUID()
    let scannedAt: Date
    let sources: [AppCacheSource]
    let warnings: [CacheWarning]
    private let inventoryWarnings: [CacheWarning]
    let byID: [String: AppCacheSource]
    let children: [String: [AppCacheSource]]
    let counts: [CacheSourceKind: Int]
    let totalBytes: Int64
    let sharedBytes: Int64
    let targets: [String: CleanupTarget]

    init(sources: [AppCacheSource], warnings: [CacheWarning] = [], scannedAt: Date = Date()) {
        self.scannedAt = scannedAt
        self.sources = sources.sorted(by: Self.largerFirst)
        self.byID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        self.children = Dictionary(grouping: self.sources.filter { $0.hostID != nil }, by: { $0.hostID! })
        self.counts = Dictionary(grouping: sources, by: \.kind).mapValues(\.count)
        self.inventoryWarnings = warnings
        self.warnings = Set(warnings + sources.flatMap(\.warnings)).sorted { $0.summary < $1.summary }
        var shared: [String: Int64] = [:]
        var targets: [String: CleanupTarget] = [:]
        for source in sources {
            for location in source.locations {
                if location.shared { shared[location.path] = location.size }
                guard location.selectable else { continue }
                targets[location.path] = CleanupTarget(path: location.path, name: source.name + " · " + location.name,
                    estimatedBytes: location.size, identity: location.identity, reason: source.kind.rawValue + "缓存",
                    cacheSourceID: source.id, cacheDigest: location.digest)
            }
        }
        self.targets = targets
        sharedBytes = shared.values.reduce(0, +)
        totalBytes = sources.reduce(0) { $0 + $1.size } + sharedBytes
    }

    private static func largerFirst(_ a: AppCacheSource, _ b: AppCacheSource) -> Bool {
        if a.size != b.size { return a.size > b.size }
        let order = a.name.localizedStandardCompare(b.name)
        return order == .orderedSame ? a.id < b.id : order == .orderedAscending
    }

    /// 仅看已选时，搜索、排序、列表和详情都使用同一批位置。
    func selectedSources(_ checked: Set<String>) -> [AppCacheSource] {
        let owners = Set(checked.compactMap { targets[$0]?.cacheSourceID })
        return owners.compactMap { id -> AppCacheSource? in
            guard var source = byID[id] else { return nil }
            source.locations.removeAll { !checked.contains($0.id) }
            // 受限目录不能勾选。它们的提示仍保留在完整来源和底部受限清单中。
            source.warnings = []
            return source
        }.sorted(by: Self.largerFirst)
    }

    func plan(for checked: Set<String>) -> CleanupPlan? {
        let items = checked.sorted().compactMap { targets[$0] }
        guard !items.isEmpty else { return nil }
        return CleanupPlan(operation: .appCaches(snapshot: id), targets: items)
    }

    func invalidating(_ paths: [String]) -> AppCacheSnapshot {
        let moved = Set(paths)
        var parents = Set<String>()
        for path in paths {
            var parent = DirectoryCachePatch.parentPath(of: path)
            while let next = parent, parents.insert(next).inserted { parent = DirectoryCachePatch.parentPath(of: next) }
        }
        func gone(_ path: String) -> Bool {
            var current: String? = path
            while let p = current {
                if moved.contains(p) { return true }
                current = DirectoryCachePatch.parentPath(of: p)
            }
            return false
        }
        let kept = sources.compactMap { item -> AppCacheSource? in
            guard !gone(item.id) else { return nil }
            var copy = item
            copy.locations.removeAll { gone($0.path) || parents.contains($0.path) }
            for location in item.locations where gone(location.path) || parents.contains(location.path) {
                copy.warnings.removeAll { $0.path == location.displayPath }
                if !gone(location.path) {
                    copy.warnings.append(CacheWarning(issue: .changed, path: location.displayPath))
                }
            }
            return copy
        }
        return AppCacheSnapshot(sources: kept, warnings: inventoryWarnings, scannedAt: scannedAt)
    }
}
