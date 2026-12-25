import Foundation
import Darwin

/// 已安装应用清单（/Applications、/System/Applications、~/Applications）。
/// 独立成类型后，DiskScanner 与 UninstallerScanner 都依赖它，
/// 不再产生 Uninstaller → Disk 的跨类型耦合。
nonisolated struct AppInventory {
    private let fileManager = FileManager.default
    private let homeURL: URL

    init(homeURL: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeURL = homeURL
    }

    func apps(token: ScanToken? = nil) -> [InstalledApp] {
        inventory(token: token).apps
    }

    var applicationDirectories: [URL] {
        [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            homeURL.appendingPathComponent("Applications")
        ]
    }

    /// 框架的 Resources 常通过 Versions/Current 链接，允许包内跳转。
    /// 不读取包外文件、设备、管道或异常大的属性列表。
    static func bundleInfo(_ relative: String, in resolvedBundle: URL) -> [String: Any]? {
        let file = resolvedBundle.appendingPathComponent(relative)
        var info = stat()
        guard stat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= 8 * 1024 * 1024 else { return nil }
        let resolved = file.resolvingSymlinksInPath()
        guard resolved.path.hasPrefix(resolvedBundle.path + "/") else { return nil }
        return NSDictionary(contentsOf: resolved) as? [String: Any]
    }

    static func validIdentifier(_ text: String) -> Bool {
        text.utf8.count <= 255 && text.contains(".") &&
            text.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                    || (97...122).contains($0) || $0 == 45 || $0 == 95 }
            }
    }

    func inventory(in roots: [URL]? = nil, token: ScanToken? = nil) -> (apps: [InstalledApp], unreadable: [String]) {
        let locations = roots ?? applicationDirectories
        var result: [InstalledApp] = []
        var unreadable: [String] = []
        var seen = Set<String>()
        for location in locations {
            if token?.isCancelled == true { return ([], []) }
            guard let enumerator = fileManager.enumerator(
                at: location,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles],
                errorHandler: { url, error in
                    if (error as? CocoaError)?.code != .fileReadNoSuchFile { unreadable.append(url.path) }
                    return token?.isCancelled != true
                }
            ) else { unreadable.append(location.path); continue }
            for case let entry as URL in enumerator {
                if token?.isCancelled == true { return ([], []) }
                guard entry.pathExtension.lowercased() == "app" else { continue }
                enumerator.skipDescendants()
                // Safari is a system-supplied link into the OS Cryptex.
                let app = entry.standardizedFileURL
                let resolved = app.resolvingSymlinksInPath()
                let isSystem = resolved.path.hasPrefix("/System/")
                guard (resolved.path == app.path || isSystem),
                      CleanupFileIdentity.capture(at: resolved.path)?.isDirectory == true,
                      seen.insert(resolved.path).inserted else { continue }
                let info = Self.bundleInfo("Contents/Info.plist", in: resolved)
                let name = (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String) ?? app.deletingPathExtension().lastPathComponent
                let identifier = (info?["CFBundleIdentifier"] as? String) ?? ""
                let version = (info?["CFBundleShortVersionString"] as? String) ?? (info?["CFBundleVersion"] as? String) ?? ""
                result.append(InstalledApp(
                    name: name,
                    bundleIdentifier: identifier,
                    displayPath: CleanMacPath.display(app.path, home: homeURL.path),
                    version: version,
                    isSystemApp: isSystem
                ))
            }
        }
        return (result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }, unreadable)
    }
}
