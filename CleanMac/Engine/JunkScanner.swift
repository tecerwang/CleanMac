import Foundation

/// 扫描系统中可以安全清理的垃圾文件：用户缓存、浏览器缓存、
/// 日志、开发垃圾（Xcode）、旧下载以及废纸篓。
nonisolated struct JunkScanner {
    private let fileManager = FileManager.default
    private let home: URL
    private let maxItemsPerCategory = 300
    private let workerCount = 4

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    func scan(token: ScanToken? = nil, progress: @escaping @Sendable (ScanProgress) -> Void = { _ in }) async -> [JunkCategory] {
        let discoveredBrowserRoots = browserCacheRoots()
        let browserParents = CleanupEngine.overlappingParents(Set(discoveredBrowserRoots.map { $0.standardizedFileURL.path }))
        let browserRoots = discoveredBrowserRoots.filter { !browserParents.contains($0.standardizedFileURL.path) }
        let browserPaths = Set(browserRoots.map { $0.standardizedFileURL.path })
        let specs: [(String, String, String, String, Bool, [URL])] = [
            ("userCaches", "用户缓存", "internaldrive.fill", "检查应用用途与重建成本后再选择。", false, [home.appendingPathComponent("Library/Caches")]),
            ("browserCaches", "浏览器缓存", "globe", "已知的浏览器缓存目录。", true, browserRoots),
            ("logs", "日志与报告", "doc.text", "可能用于故障排查和问题复现。", false, [home.appendingPathComponent("Library/Logs")]),
            ("developerJunk", "开发缓存", "hammer", "Xcode 构建缓存、设备支持文件与模拟器缓存。", false, developerJunkRoots()),
            ("trash", "个人废纸篓", "trash", "当前用户主目录中的废纸篓。永久删除仅处理确认清单中的项目。", false, [home.appendingPathComponent(".Trash")])
        ]

        var categories: [JunkCategory] = []
        for spec in specs {
            if token?.isCancelled == true { break }
            let (id, name, icon, detail, defaultChecked, roots) = spec
            var items: [JunkItem] = []
            var warnings: [String] = []
            for root in roots {
                if token?.isCancelled == true { break }
                let result = await itemsIn(root, categoryID: id,
                    excluding: id == "userCaches" ? browserPaths : [], token: token)
                items += result.items
                warnings += result.warnings
            }
            var seen = Set<String>()
            let unique = items.filter { seen.insert($0.path).inserted }.sorted {
                $0.size == $1.size ? $0.path < $1.path : $0.size > $1.size
            }
            let limited = id == "trash" ? unique : Array(unique.prefix(maxItemsPerCategory))
            if limited.count < unique.count {
                warnings.append("显示按大小排序的前 \(limited.count) 项，共找到 \(unique.count) 项。")
            }
            categories.append(JunkCategory(id: id, name: name, icon: icon, detail: detail, defaultChecked: defaultChecked, items: limited, warnings: warnings))
            progress(ScanProgress(phase: "已完成「\(name)」", scannedEntries: categories.count, fraction: Double(categories.count) / Double(specs.count + 1)))
        }

        // 旧下载（单独处理，默认不勾选，只统计文件）
        guard token?.isCancelled != true else { return [] }
        categories.append(oldDownloadsCategory(token: token))
        progress(ScanProgress(phase: "已完成「旧下载」", scannedEntries: categories.count, fraction: 1))
        return categories
    }

    /// 返回 root 的直接子项（文件与目录）作为垃圾条目，
    /// 由 4 个 worker 并行计算每个子项的大小。
    private func itemsIn(_ root: URL, categoryID: String, excluding coveredRoots: Set<String>,
                         token: ScanToken?) async -> (items: [JunkItem], warnings: [String]) {
        let root = root.standardizedFileURL
        guard root.resolvingSymlinksInPath().standardizedFileURL.path == root.path else {
            return ([], ["已略过链接目录：\(displayPath(root.path))"])
        }
        let keys: Set<URLResourceKey> = [.fileSizeKey]
        let listing = candidatesIn(root, covering: coveredRoots, keys: Array(keys), token: token)
        let children = listing.urls
        let permanent = categoryID == "trash"
        let box = WorkIndex(limit: children.count)
        let taskCount = min(workerCount, max(1, children.count))

        return await withTaskGroup(of: (items: [JunkItem], unreadable: Int).self) { group in
            for _ in 0..<taskCount {
                group.addTask {
                    var local: [JunkItem] = []
                    var unreadable = 0
                    while let index = box.nextIndex(), token?.isCancelled != true {
                        let child = children[index]
                        let path = child.standardizedFileURL.path
                        guard let identity = CleanupFileIdentity.capture(at: path) else {
                            unreadable += 1
                            continue
                        }
                        guard permanent || !identity.isSymbolicLink else { continue }
                        let size: Int64
                        if identity.isDirectory {
                            size = DirectoryScanner().sizeOf(child, token: token)
                        } else {
                            size = Int64((try? child.resourceValues(forKeys: keys).fileSize) ?? 0)
                        }
                        guard permanent || size > 0 else { continue }
                        local.append(JunkItem(
                            id: path,
                            path: path,
                            displayPath: displayPath(path),
                            name: child.lastPathComponent,
                            size: size,
                            sizeText: CleanMacFormat.bytes(size),
                            categoryID: categoryID,
                            permanentDeleteOnly: permanent,
                            identity: identity
                        ))
                    }
                    return (local, unreadable)
                }
            }
            var merged: [JunkItem] = []
            var unreadable = 0
            for await local in group {
                merged.append(contentsOf: local.items)
                unreadable += local.unreadable
            }
            var warnings = listing.warnings
            if unreadable > 0 { warnings.append("\(displayPath(root.path)) 有 \(unreadable) 项无法读取文件标识。") }
            return (merged, warnings)
        }
    }

    /// Split a general cache branch only where a dedicated browser category
    /// owns a descendant. Keep unrelated siblings without exposing that parent.
    private func candidatesIn(_ root: URL, covering coveredRoots: Set<String>, keys: [URLResourceKey],
                              token: ScanToken?) -> (urls: [URL], warnings: [String]) {
        var splitParents = Set<String>()
        for path in coveredRoots where path.hasPrefix(root.path + "/") {
            var parent = (path as NSString).deletingLastPathComponent
            while parent != root.path && parent != "/" && !parent.isEmpty {
                splitParents.insert(parent)
                parent = (parent as NSString).deletingLastPathComponent
            }
        }

        var pending = [root]
        var candidates: [URL] = []
        var warnings: [String] = []
        while let directory = pending.popLast(), token?.isCancelled != true {
            do {
                let urls = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [])
                for url in urls {
                    if token?.isCancelled == true { return ([], []) }
                    let path = url.standardizedFileURL.path
                    if coveredRoots.contains(path) { continue }
                    if splitParents.contains(path) {
                        if CleanupFileIdentity.capture(at: path)?.isDirectory == true { pending.append(url) }
                    } else {
                        candidates.append(url)
                    }
                }
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                continue
            } catch {
                warnings.append("无法读取 \(displayPath(directory.path))：\(error.localizedDescription)")
            }
        }
        return (candidates, warnings)
    }

    private func oldDownloadsCategory(token: ScanToken?) -> JunkCategory {
        let root = home.appendingPathComponent("Downloads")
        var items: [JunkItem] = []
        let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        var stack = [root]
        var visited = 0
        var unreadable = 0
        var reachedLimit = false
        var warnings: [String] = []
        if root.resolvingSymlinksInPath().standardizedFileURL.path != root.standardizedFileURL.path {
            stack.removeAll()
            warnings.append("已略过链接目录 ~/Downloads。")
        }
        while visited < 100_000, items.count < maxItemsPerCategory, let directory = stack.popLast() {
            if token?.isCancelled == true { break }
            let children: [URL]
            do {
                children = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [])
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                continue
            } catch {
                unreadable += 1
                continue
            }
            for child in children {
                if token?.isCancelled == true { break }
                guard visited < 100_000, items.count < maxItemsPerCategory else {
                    reachedLimit = true
                    break
                }
                visited += 1
                guard let values = try? child.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true else { continue }
                if values.isDirectory == true {
                    stack.append(child)
                    continue
                }
                let path = child.standardizedFileURL.path
                guard let modified = values.contentModificationDate, modified < cutoff,
                      let size = values.fileSize, size > 0,
                      let identity = CleanupFileIdentity.capture(at: path), !identity.isSymbolicLink else { continue }
                items.append(JunkItem(
                    id: path,
                    path: path,
                    displayPath: displayPath(path),
                    name: child.lastPathComponent,
                    size: Int64(size),
                    sizeText: CleanMacFormat.bytes(Int64(size)),
                    categoryID: "oldDownloads",
                    permanentDeleteOnly: false,
                    identity: identity
                ))
            }
        }
        if unreadable > 0 { warnings.append("有 \(unreadable) 个下载目录无法读取。") }
        if reachedLimit || !stack.isEmpty && (visited >= 100_000 || items.count >= maxItemsPerCategory) {
            warnings.append("已达到下载扫描上限，仅显示部分文件。")
        }
        return JunkCategory(
            id: "oldDownloads",
            name: "下载目录旧文件",
            icon: "arrow.down.circle",
            detail: "~/Downloads 中超过 30 天未修改的文件（默认不勾选，请自行确认）。",
            defaultChecked: false,
            items: items.sorted { $0.size > $1.size },
            warnings: warnings
        )
    }

    private func browserCacheRoots() -> [URL] {
        var roots: [URL] = []
        func add(_ path: String) {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            if fileManager.fileExists(atPath: url.path) { roots.append(url) }
        }
        // Safari
        add(home.path + "/Library/Caches/com.apple.Safari")
        add(home.path + "/Library/Caches/com.apple.Safari.SafeBrowsing")
        add(home.path + "/Library/Containers/com.apple.Safari/Data/Library/Caches")
        // Chromium 系浏览器：主缓存 + 各 Profile 的缓存子目录
        let chromium: [(vendor: String, browser: String)] = [
            ("Google", "Chrome"),
            ("Microsoft", "Edge"),
            ("BraveSoftware", "Brave-Browser"),
            ("Opera Software", "Opera"),
            ("The Browser Company", "Arc"),
            ("Chromium", "Chromium"),
            ("Vivaldi", "Vivaldi")
        ]
        let profileCacheDirs = ["Cache", "Code Cache", "GPUCache", "DawnCache"]
        for (vendor, browser) in chromium {
            add(home.path + "/Library/Caches/\(vendor)/\(browser)")
            let profiles = URL(fileURLWithPath: home.path + "/Library/Application Support/\(vendor)/\(browser)")
            guard let profileChildren = try? fileManager.contentsOfDirectory(at: profiles, includingPropertiesForKeys: [.isDirectoryKey], options: []) else { continue }
            for profile in profileChildren where (try? profile.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                for cacheDir in profileCacheDirs {
                    add(profile.path + "/\(cacheDir)")
                }
            }
        }
        // Firefox
        add(home.path + "/Library/Caches/Firefox")
        let ffProfiles = URL(fileURLWithPath: home.path + "/Library/Application Support/Firefox/Profiles")
        if let profileChildren = try? fileManager.contentsOfDirectory(at: ffProfiles, includingPropertiesForKeys: [.isDirectoryKey], options: []) {
            for profile in profileChildren where (try? profile.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                add(profile.path + "/cache2")
            }
        }
        return roots
    }

    private func developerJunkRoots() -> [URL] {
        [
            home.appendingPathComponent("Library/Developer/Xcode/DerivedData"),
            home.appendingPathComponent("Library/Developer/Xcode/iOS DeviceSupport"),
            home.appendingPathComponent("Library/Developer/CoreSimulator/Caches")
        ].filter { fileManager.fileExists(atPath: $0.path) }
    }

    private func displayPath(_ path: String) -> String {
        CleanMacPath.display(path, home: home.path)
    }
}
