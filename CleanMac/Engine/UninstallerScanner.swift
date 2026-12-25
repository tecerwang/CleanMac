import Foundation

/// 卸载器：列出已安装应用（含大小）并查找应用相关数据目录。
nonisolated struct UninstallerScanner {
    private let fileManager = FileManager.default
    private let home: URL
    private let workerCount = 4

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    /// 列出已安装应用，并由 4 个 worker 并行计算每个应用包的占用大小。
    func apps(token: ScanToken? = nil, progress: @escaping @Sendable (ScanProgress) -> Void = { _ in }) async -> [AppEntry] {
        let inventory = AppInventory(homeURL: home).apps(token: token)
        let total = inventory.count
        let home = self.home
        let box = WorkIndex(limit: total)
        let taskCount = min(workerCount, max(1, total))

        let merged = await withTaskGroup(of: [AppEntry].self, returning: [AppEntry].self) { group in
            for _ in 0..<taskCount {
                group.addTask {
                    var local: [AppEntry] = []
                    while let index = box.nextIndex(), token?.isCancelled != true {
                        let app = inventory[index]
                        let url = URL(fileURLWithPath: CleanMacPath.expand(app.displayPath, home: home.path)).standardizedFileURL
                        let identity = CleanupFileIdentity.capture(at: url.path)
                        let size = DirectoryScanner().sizeOf(url, token: token)
                        let done = box.bumpProcessed()
                        progress(ScanProgress(phase: "计算大小：\(app.name)", scannedEntries: done, fraction: total > 0 ? Double(done) / Double(total) : 1))
                        guard let identity, identity.isDirectory else { continue }
                        local.append(AppEntry(
                            id: app.displayPath,
                            name: app.name,
                            bundleIdentifier: app.bundleIdentifier,
                            path: app.displayPath,
                            version: app.version,
                            size: size,
                            sizeText: CleanMacFormat.bytes(size),
                            isSystemApp: app.isSystemApp,
                            identity: identity
                        ))
                    }
                    return local
                }
            }
            var merged: [AppEntry] = []
            for await local in group {
                merged.append(contentsOf: local)
            }
            return merged
        }
        return merged.sorted { $0.size > $1.size }
    }

    /// 查找与应用相关的数据目录（支持数据、缓存、偏好设置、容器等）。
    func relatedData(for app: AppEntry, token: ScanToken? = nil) -> [JunkItem] {
        var items: [JunkItem] = []
        for path in relatedPaths(bundleID: app.bundleIdentifier, token: token) {
            if token?.isCancelled == true { return [] }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == url.deletingLastPathComponent().path,
                  let identity = CleanupFileIdentity.capture(at: url.path), !identity.isSymbolicLink else { continue }
            let size = DirectoryScanner().sizeOf(url, token: token)
            items.append(JunkItem(
                id: url.path,
                path: url.path,
                displayPath: CleanMacPath.display(url.path, home: home.path),
                name: url.lastPathComponent,
                size: size,
                sizeText: CleanMacFormat.bytes(size),
                categoryID: "related",
                permanentDeleteOnly: false,
                identity: identity
            ))
        }
        return items.sorted { $0.size == $1.size ? $0.path < $1.path : $0.size > $1.size }
    }

    private func relatedPaths(bundleID: String, token: ScanToken?) -> [String] {
        guard AppInventory.validIdentifier(bundleID) else { return [] }
        let library = home.path + "/Library/"
        var candidates = ["Application Support/\(bundleID)", "Caches/\(bundleID)", "Preferences/\(bundleID).plist",
            "Containers/\(bundleID)", "Application Scripts/\(bundleID)", "Saved Application State/\(bundleID).savedState",
            "WebKit/\(bundleID)", "HTTPStorages/\(bundleID)", "Logs/\(bundleID)"].map { library + $0 }

        // Display-name matches and shared Group Containers don't establish
        // exclusive ownership by one application.
        let byHost = library + "Preferences/ByHost"
        let prefix = bundleID + "."
        let suffix = ".plist"
        if let files = try? fileManager.contentsOfDirectory(atPath: byHost) {
            for file in files {
                if token?.isCancelled == true { return [] }
                guard file.hasPrefix(prefix), file.hasSuffix(suffix) else { continue }
                let host = file.dropFirst(prefix.count).dropLast(suffix.count)
                if UUID(uuidString: String(host)) != nil {
                    candidates.append(byHost + "/" + file)
                }
            }
        }
        return candidates
    }

}
