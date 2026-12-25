import Foundation
import Darwin

/// An lstat identity represents the object seen by the scan, including a symlink
/// itself. Birth time distinguishes replacements that reuse an inode.
nonisolated struct CleanupFileIdentity: Codable, Hashable, Sendable {
    let device: Int32
    let inode: UInt64
    let birthSeconds: Int64
    let birthNanoseconds: Int64
    let fileType: UInt32

    var isDirectory: Bool { fileType == UInt32(S_IFDIR) }
    var isSymbolicLink: Bool { fileType == UInt32(S_IFLNK) }

    static func capture(at path: String) -> Self? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        var metadata = stat()
        guard lstat(path, &metadata) == 0 else { return nil }
        return Self(device: metadata.st_dev, inode: metadata.st_ino,
                    birthSeconds: Int64(metadata.st_birthtimespec.tv_sec),
                    birthNanoseconds: Int64(metadata.st_birthtimespec.tv_nsec),
                    fileType: UInt32(metadata.st_mode) & UInt32(S_IFMT))
    }
}

// MARK: - 垃圾清理

nonisolated struct JunkItem: Identifiable, Sendable {
    let id: String
    let path: String
    let displayPath: String
    let name: String
    let size: Int64
    let sizeText: String
    let categoryID: String
    /// 已经位于废纸篓中的项目只能永久删除，不能再“移入废纸篓”
    let permanentDeleteOnly: Bool
    let identity: CleanupFileIdentity

    var target: CleanupTarget {
        CleanupTarget(path: path, name: name, estimatedBytes: size, identity: identity, reason: reviewReason)
    }

    private var reviewReason: String? {
        switch categoryID {
        case "userCaches": "位于用户缓存目录"
        case "browserCaches": "位于已知的浏览器缓存目录"
        case "logs": "位于用户日志目录"
        case "developerJunk": "位于开发工具缓存或设备支持目录"
        case "oldDownloads": "下载目录中超过 30 天未修改的文件"
        case "related": "与应用 Bundle Identifier 精确匹配"
        case "trash": "位于当前用户主目录的废纸篓"
        default: nil
        }
    }
}

nonisolated struct JunkCategory: Identifiable, Sendable {
    let id: String
    let name: String
    let icon: String
    let detail: String
    let defaultChecked: Bool
    let items: [JunkItem]
    var warnings: [String] = []

    var totalSize: Int64 { items.reduce(0) { $0 + $1.size } }
    var totalSizeText: String { CleanMacFormat.bytes(totalSize) }
}

// MARK: - 卸载器

nonisolated struct AppEntry: Identifiable, Sendable {
    let id: String
    let name: String
    let bundleIdentifier: String
    let path: String
    let version: String
    let size: Int64
    let sizeText: String
    let isSystemApp: Bool
    let identity: CleanupFileIdentity
}

// MARK: - 复核清单与结果

nonisolated struct CleanupTarget: Identifiable, Equatable, Sendable {
    var id: String { path }
    let path: String
    let name: String
    let estimatedBytes: Int64
    let identity: CleanupFileIdentity?
    var reason: String? = nil
    var cacheSourceID: String? = nil
    var cacheDigest: Data? = nil
}

nonisolated enum CleanupOperation: Equatable, Sendable {
    case trash
    case diskItem(revision: UInt64)
    case appCaches(snapshot: UUID)
    case deleteFromUserTrash
    case uninstall(appName: String)

    var isPermanent: Bool {
        if case .deleteFromUserTrash = self { return true }
        return false
    }

    var actionTitle: String {
        isPermanent ? "永久删除" : "移入废纸篓"
    }

    var reviewTitle: String {
        switch self {
        case .trash, .diskItem: "复核要移入废纸篓的项目"
        case .appCaches: "复核所选缓存"
        case .deleteFromUserTrash: "复核个人废纸篓"
        case .uninstall(let appName): "复核卸载 \(appName)"
        }
    }
}

nonisolated struct CleanupPlan: Identifiable, Sendable {
    let id = UUID()
    let operation: CleanupOperation
    let targets: [CleanupTarget]

    var estimatedBytes: Int64 { targets.reduce(0) { $0 + $1.estimatedBytes } }
}

nonisolated struct CleanupOutcome: Identifiable, Sendable {
    enum Status: Sendable {
        case succeeded
        case skipped
        case failed
    }

    let id = UUID()
    let target: CleanupTarget
    let status: Status
    var detail: String? = nil
    var trashPath: String? = nil
}

nonisolated struct CleanupReport: Identifiable, Sendable {
    let id = UUID()
    let operation: CleanupOperation
    let outcomes: [CleanupOutcome]

    var movedCount: Int { outcomes.count(where: { $0.status == .succeeded }) }
    var skippedCount: Int { outcomes.count(where: { $0.status == .skipped }) }
    var failedCount: Int { outcomes.count(where: { $0.status == .failed }) }
    var processedBytes: Int64 {
        outcomes.reduce(0) { $0 + ($1.status == .succeeded ? $1.target.estimatedBytes : 0) }
    }
    var movedPaths: [String] {
        outcomes.compactMap { $0.status == .succeeded ? $0.target.path : nil }
    }
    var errors: [String] {
        outcomes.compactMap { outcome in
            outcome.detail.map { "\(outcome.target.path)：\($0)" }
        }
    }
}
