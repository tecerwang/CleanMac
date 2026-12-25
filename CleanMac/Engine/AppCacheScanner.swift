import Foundation
import Darwin
import AppKit
import os

/// 先发现来源和独立缓存根，再按目录身份去重、计量。清理前重新核对归属及所选目录。
nonisolated struct AppCacheScanner: Sendable {
    let home: URL
    let applicationRoots: [URL]
    let frameworkRoots: [URL]

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         applicationRoots: [URL]? = nil, frameworkRoots: [URL]? = nil) {
        self.home = home.standardizedFileURL
        self.applicationRoots = applicationRoots ?? AppInventory(homeURL: home).applicationDirectories
            + [URL(fileURLWithPath: "/System/Library/CoreServices")]
        self.frameworkRoots = frameworkRoots ?? [
            URL(fileURLWithPath: "/System/Library/Frameworks"),
            URL(fileURLWithPath: "/System/Library/PrivateFrameworks"),
            URL(fileURLWithPath: "/Library/Frameworks"), home.appendingPathComponent("Library/Frameworks")
        ]
    }

    struct Root: Sendable {
        let url: URL
        let identity: CleanupFileIdentity
        var labels: [String: String]
        var shared: Bool { labels.count > 1 }
        var container: Bool { url.path.contains("/Library/Containers/") }
    }

    struct Inventory: Sendable {
        var sources: [String: AppCacheSource] = [:]
        var roots: [CleanupFileIdentity: Root] = [:]
        var warnings: [CacheWarning] = []

        func restriction(for root: Root, source: AppCacheSource) -> String? {
            if root.shared { return "多个来源共用此目录，仅供查看。" }
            if source.system { return "系统应用和系统框架的缓存仅供查看。" }
            let host = source.hostID.flatMap { sources[$0] }
            if [source.bundleID, host?.bundleID ?? ""].contains(where: { ["wyq.cleanmac", "cleanmac"].contains($0.lowercased()) }) {
                return "保留 CleanMac 自身缓存。"
            }
            return nil
        }

        func validationFailure(for target: CleanupTarget, running: Set<String>, openPaths: Set<String>,
                               servicePaths: [String]) -> String? {
            guard let identity = target.identity, let root = roots[identity], root.url.path == target.path,
                  let id = target.cacheSourceID, root.labels[id] != nil, let source = sources[id] else {
                return "缓存已变化或无法确认归属，请重新扫描。"
            }
            if let reason = restriction(for: root, source: source) { return reason }
            let host = source.hostID.flatMap { sources[$0] } ?? source
            if running.contains(host.bundleID.lowercased()) {
                return "\(host.name) 正在运行，退出后可重新复核。"
            }
            let path = UsageEvidenceCollector.comparisonPath(target.path)
            if openPaths.contains(path) { return "进程正在使用此缓存，已保留。" }
            if servicePaths.contains(where: { UsageEvidenceCollector.overlaps(path, $0) }) {
                return "服务配置正在引用此目录或其中的内容，已保留。"
            }
            return nil
        }
    }

    /// 每批只重新发现一次目录并观察一次使用状态。逐项移动前仍由清理引擎核验身份。
    func exclusions(for targets: [CleanupTarget]) -> [String: String] {
        let catalog = inventory(token: ScanToken())
        let evidence = UsageEvidenceCollector()
        let services = evidence.services(home: home)
        let runtime = evidence.runtime()
        var blocked = [String: String]()
        guard runtime.querySucceeded, services.warnings.isEmpty else {
            for item in targets { blocked[item.path] = "无法完整检查进程或服务使用情况，已保留。" }
            return blocked
        }
        let checked = Set(targets.map { UsageEvidenceCollector.comparisonPath($0.path) })
        var opened = Set<String>()
        for file in runtime.openFiles {
            var path: String? = UsageEvidenceCollector.comparisonPath(file.path)
            while let current = path {
                if checked.contains(current) { opened.insert(current); break }
                path = DirectoryCachePatch.parentPath(of: current)
            }
        }
        var references = Set<String>()
        for service in services.items {
            let paths = service.referencedPaths + [service.plistPath] + [service.executable].compactMap { $0 }
            for path in paths where path != "/" && path != home.path {
                references.insert(path)
                if path.hasPrefix(home.path + "/") || FileManager.default.fileExists(atPath: path) {
                    references.insert(OverviewReportEngine.location(URL(fileURLWithPath: path)))
                }
            }
        }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier?.lowercased() })
        let servicePaths = Array(references)
        for target in targets {
            blocked[target.path] = catalog.validationFailure(for: target, running: running,
                openPaths: opened, servicePaths: servicePaths)
        }
        return blocked
    }

    /// 根目录本身未被替换时，子项仍可能已经变化。逐项复查，超时或不完整时保留原目录。
    static func changeSinceScan(_ target: CleanupTarget) async -> String? {
        guard let identity = target.identity, let expected = target.cacheDigest,
              target.estimatedBytes > 0, target.cacheSourceID != nil else { return "缺少完整的缓存记录，请重新扫描。" }
        let lane: CacheDirectoryRead.Lane = target.path.contains("/Library/Containers/") ? .container : .regular
        let result = await CacheDirectoryRead.measure(URL(fileURLWithPath: target.path, isDirectory: true),
            identity: identity, token: ScanToken(), lane: lane, recordChanges: true)
        guard result.complete else { return "无法完整复查缓存目录，已保留。请重新扫描。" }
        guard result.digest == expected, result.size == target.estimatedBytes else {
            return "扫描后缓存内容已变化，已保留。请重新扫描。"
        }
        return nil
    }

    func scan(token: ScanToken, progress: @escaping @Sendable (ScanProgress) -> Void = { _ in }) async -> AppCacheSnapshot {
        var catalog = inventory(token: token, progress: progress)
        // Keep independent I/O budgets. A blocked privacy prompt for a system
        // container must not prevent normal caches from being measured on retry.
        let roots = catalog.roots.values.map { root -> (Root, CacheDirectoryRead.Lane, Bool) in
            if root.labels.keys.allSatisfy({ catalog.sources[$0]?.system == true }) { return (root, .system, false) }
            let editable = root.labels.keys.contains { id in
                guard let owner = catalog.sources[id] else { return false }
                return catalog.restriction(for: root, source: owner) == nil
            }
            return (root, root.container ? .container : .regular, editable)
        }.sorted { a, b in
            if a.1 != b.1 { return a.1.rawValue < b.1.rawValue }
            if a.0.container != b.0.container { return !a.0.container }
            return a.0.url.path < b.0.url.path
        }
        let done = catalog.sources.count
        func measure(_ pending: [Int], retry: Bool) async -> [(Int, CacheDirectoryRead.Result)] {
            let indices = WorkIndex(limit: pending.count)
            return await withTaskGroup(of: [(Int, CacheDirectoryRead.Result)].self) { group in
                for _ in 0..<min(4, pending.count) {
                    group.addTask {
                        var values: [(Int, CacheDirectoryRead.Result)] = []
                        while !token.isCancelled, let offset = indices.nextIndex() {
                            let index = pending[offset]
                            let (root, lane, editable) = roots[index]
                            let result = await CacheDirectoryRead.measure(root.url, identity: root.identity, token: token,
                                                                         lane: lane, recordChanges: editable)
                            values.append((index, result))
                            let count = indices.bumpProcessed()
                            if count.isMultiple(of: 4) || count == pending.count {
                                let phase = retry ? "重试未完成的缓存" : "统计缓存"
                                progress(ScanProgress(phase: "\(phase) \(count)/\(pending.count)",
                                    scannedEntries: done + (retry ? roots.count : count),
                                    fraction: retry ? nil : Double(count) / Double(pending.count)))
                            }
                        }
                        return values
                    }
                }
                var results: [(Int, CacheDirectoryRead.Result)] = []
                for await values in group { results += values }
                return results
            }
        }
        var measured = Dictionary(uniqueKeysWithValues: await measure(Array(roots.indices), retry: false))
        let pending = roots.indices.filter { measured[$0]?.timedOut == true || measured[$0]?.busy == true }
        if !pending.isEmpty, !token.isCancelled {
            progress(ScanProgress(phase: "等待系统响应，若有访问提示请先处理", scannedEntries: done + roots.count, fraction: nil))
            let stalled = pending.filter { measured[$0]?.timedOut == true }.map { roots[$0].0.identity }
            if await CacheDirectoryRead.waitForResponse(stalled, token: token) {
                for (index, result) in await measure(pending, retry: true) { measured[index] = result }
            }
        }
        guard !token.isCancelled else { return AppCacheSnapshot(sources: []) }
        for (index, result) in measured {
            let root = roots[index].0
            let display = CleanMacPath.display(root.url.path, home: home.path)
            for (id, label) in root.labels {
                guard var source = catalog.sources[id] else { continue }
                let lock: String?
                if result.complete {
                    lock = catalog.restriction(for: root, source: source)
                } else {
                    let issue = result.issue ?? .unreadable
                    lock = issue.rawValue + "，仅供查看。"
                    source.warnings.append(CacheWarning(issue: issue, path: display))
                }
                source.locations.append(AppCacheLocation(path: root.url.path, displayPath: display,
                    name: label, size: result.size, identity: root.identity, lockedReason: lock, shared: root.shared,
                    digest: result.digest))
                catalog.sources[id] = source
            }
        }
        let sources = catalog.sources.values.map { item in
            var source = item
            source.locations.sort { $0.size == $1.size ? $0.path < $1.path : $0.size > $1.size }
            return source
        }
        return AppCacheSnapshot(sources: sources, warnings: catalog.warnings)
    }

    func inventory(token: ScanToken, progress: (ScanProgress) -> Void = { _ in }) -> Inventory {
        let apps = AppInventory(homeURL: home).inventory(in: applicationRoots, token: token)
        var catalog = Inventory()
        catalog.warnings = apps.unreadable.map { CacheWarning(issue: .unreadable, path: CleanMacPath.display($0, home: home.path)) }
        for app in apps.apps {
            if token.isCancelled { return Inventory() }
            let path = CleanMacPath.expand(app.displayPath, home: home.path)
            catalog.sources[path] = AppCacheSource(id: path, name: app.name, kind: .application,
                bundleID: app.bundleIdentifier, system: app.isSystemApp)
            for folder in ["Contents/Frameworks", "Contents/SharedFrameworks", "Contents/PrivateFrameworks"] {
                addFrameworks(at: URL(fileURLWithPath: path).appendingPathComponent(folder),
                              host: path, system: app.isSystemApp, to: &catalog, token: token)
            }
        }
        for root in frameworkRoots {
            if token.isCancelled { return Inventory() }
            addFrameworks(at: root, host: nil, system: true, to: &catalog, token: token)
        }
        let ordered = catalog.sources.values.sorted { $0.id < $1.id }
        for (index, source) in ordered.enumerated() {
            if token.isCancelled { return Inventory() }
            if index.isMultiple(of: 160) {
                progress(ScanProgress(phase: "匹配应用与内置库缓存", scannedEntries: index, fraction: nil))
            }
            let identifier = source.bundleID
            // Bundle metadata is untrusted. Never use a display name or an arbitrary identifier as a path.
            guard AppInventory.validIdentifier(identifier) else { continue }
            add("Library/Caches/" + identifier, "独立缓存", for: source.id, to: &catalog)
            if source.kind == .application {
                add("Library/Containers/\(identifier)/Data/Library/Caches", "沙盒缓存", for: source.id, to: &catalog)
                addKnownCaches(source, to: &catalog, token: token)
            }
        }
        for (library, locations) in Self.developerCaches {
            if token.isCancelled { return Inventory() }
            let id = "developer:" + library.rawValue
            catalog.sources[id] = AppCacheSource(id: id, name: library.rawValue, kind: .developer, developer: library)
            for (path, label) in locations { add(path, label, for: id, to: &catalog) }
            if !catalog.roots.values.contains(where: { $0.labels[id] != nil }),
               catalog.sources[id]?.warnings.isEmpty == true { catalog.sources[id] = nil }
        }
        // 只统计最内层目录。上级来源同时拥有子目录，不能因去重丢失共用保护。
        let parents = CleanupEngine.overlappingParents(Set(catalog.roots.values.map { $0.url.path.lowercased() }))
        if !parents.isEmpty {
            var owners = [String: [String: String]]()
            for root in catalog.roots.values where parents.contains(root.url.path.lowercased()) {
                owners[root.url.path.lowercased(), default: [:]].merge(root.labels) { current, _ in current }
            }
            catalog.roots = catalog.roots.compactMapValues { root in
                let path = root.url.path.lowercased()
                guard !parents.contains(path) else { return nil }
                var item = root
                var parent = DirectoryCachePatch.parentPath(of: path)
                while let current = parent {
                    if let inherited = owners[current] { item.labels.merge(inherited) { local, _ in local } }
                    parent = DirectoryCachePatch.parentPath(of: current)
                }
                return item
            }
        }
        return catalog
    }

    private func addFrameworks(at root: URL, host: String?, system: Bool, to catalog: inout Inventory, token: ScanToken) {
        let fm = FileManager.default
        guard let files = listing(root, for: host, to: &catalog) else { return }
        for entry in files {
            if token.isCancelled { return }
            let ext = entry.pathExtension.lowercased()
            guard ext == "framework" || ext == "dylib" else { continue }
            let url = entry.standardizedFileURL
            let resolved = url.resolvingSymlinksInPath()
            guard (resolved.path == url.path || resolved.path.hasPrefix("/System/")),
                  fm.fileExists(atPath: resolved.path) else { continue }
            var bundleID = ""
            if ext == "framework" {
                for file in ["Resources/Info.plist", "Info.plist", "Versions/Current/Resources/Info.plist"] {
                    if let value = AppInventory.bundleInfo(file, in: resolved)?["CFBundleIdentifier"] as? String {
                        bundleID = value
                        break
                    }
                }
            }
            catalog.sources[url.path] = AppCacheSource(id: url.path, name: url.deletingPathExtension().lastPathComponent,
                kind: .framework, bundleID: bundleID, hostID: host, system: system || resolved.path.hasPrefix("/System/"))
        }
    }

    private func warn(_ issue: CacheReadIssue, at url: URL, source: String?, catalog: inout Inventory) {
        let warning = CacheWarning(issue: issue, path: CleanMacPath.display(url.path, home: home.path))
        if let source { catalog.sources[source]?.warnings.append(warning) }
        else { catalog.warnings.append(warning) }
    }

    private func listing(_ root: URL, for source: String?, to catalog: inout Inventory) -> [URL]? {
        guard let identity = CleanupFileIdentity.capture(at: root.path) else {
            let code = errno
            if code != ENOENT { warn(.posix(code), at: root, source: source, catalog: &catalog) }
            return nil
        }
        guard identity.isDirectory, root.resolvingSymlinksInPath().path == root.path ||
            root.resolvingSymlinksInPath().path.hasPrefix("/System/") else { return nil }
        do { return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) }
        catch { warn(.classify(error), at: root, source: source, catalog: &catalog); return nil }
    }

    private func add(_ relative: String, _ label: String, for id: String, to catalog: inout Inventory) {
        let url = home.appendingPathComponent(relative)
        guard let identity = CleanupFileIdentity.capture(at: url.path) else {
            let code = errno
            if code != ENOENT { warn(.posix(code), at: url, source: id, catalog: &catalog) }
            return
        }
        // APFS 可能返回磁盘上的实际大小写。只接受同一父目录下同一对象的大小写差异。
        let actual = url.resolvingSymlinksInPath()
        let sameParent = actual.deletingLastPathComponent().path == url.deletingLastPathComponent().path
        guard identity.isDirectory, url.standardizedFileURL.path == url.path, sameParent,
              actual.path == url.path || (actual.lastPathComponent.caseInsensitiveCompare(url.lastPathComponent) == .orderedSame
                  && CleanupFileIdentity.capture(at: actual.path) == identity) else {
            warn(identity.isSymbolicLink ? .link : .unexpected, at: url, source: id, catalog: &catalog)
            return
        }
        catalog.roots[identity, default: Root(url: actual, identity: identity, labels: [:])].labels[id] = label
    }

    private func addKnownCaches(_ source: AppCacheSource, to catalog: inout Inventory, token: ScanToken) {
        let key = source.bundleID.lowercased()
        let id = source.id
        if let browser = Self.chromium[key] {
            for base in ["Library/Caches/", "Library/Application Support/"] {
                let folder = base + browser
                for profile in listing(home.appendingPathComponent(folder), for: id, to: &catalog) ?? [] {
                    if token.isCancelled { return }
                    let name = profile.lastPathComponent
                    guard name == "Default" || name.hasPrefix("Profile ") || name == "Guest Profile" || name == "System Profile" else { continue }
                    for (path, label) in Self.webCaches {
                        add(folder + "/" + name + "/" + path, label + " · " + name, for: id, to: &catalog)
                    }
                }
            }
        } else if key == "org.mozilla.firefox" {
            for folder in ["Library/Caches/Firefox/Profiles", "Library/Application Support/Firefox/Profiles"] {
                for profile in listing(home.appendingPathComponent(folder), for: id, to: &catalog) ?? [] {
                    if token.isCancelled { return }
                    let name = profile.lastPathComponent
                    add(folder + "/" + name + "/cache2", "网页缓存 · " + name, for: id, to: &catalog)
                }
            }
        } else if let folder = Self.electron[key] {
            for (path, label) in Self.webCaches + [("CachedData", "编译缓存")] {
                add("Library/Application Support/\(folder)/\(path)", label, for: id, to: &catalog)
            }
            if key == "com.microsoft.vscode" {
                add("Library/Application Support/Code/CachedExtensionVSIXs", "扩展下载缓存", for: id, to: &catalog)
            }
        } else if key == "com.apple.dt.xcode" {
            add("Library/Developer/Xcode/DerivedData/ModuleCache.noindex", "模块缓存", for: id, to: &catalog)
            add("Library/Caches/com.apple.dt.Xcode.DeveloperDocumentation", "文档缓存", for: id, to: &catalog)
        } else if key == "com.apple.safari" {
            add("Library/Caches/com.apple.Safari.SafeBrowsing", "安全浏览缓存", for: id, to: &catalog)
        }
    }

    private static let chromium = [
        "com.google.chrome": "Google/Chrome", "com.microsoft.edgemac": "Microsoft Edge",
        "com.brave.browser": "BraveSoftware/Brave-Browser", "org.chromium.chromium": "Chromium",
        "company.thebrowser.browser": "Arc/User Data", "com.vivaldi.vivaldi": "Vivaldi"
    ]
    private static let electron = ["com.microsoft.vscode": "Code", "com.todesktop.230313mzl4w4u92": "Cursor",
        "com.tinyspeck.slackmacgap": "Slack", "com.hnc.discord": "discord", "notion.id": "Notion", "com.figma.desktop": "Figma"]
    private static let webCaches = [("Cache", "网页缓存"), ("Code Cache", "代码缓存"),
        ("GPUCache", "图形缓存"), ("DawnCache", "着色器缓存"), ("DawnGraphiteCache", "着色器缓存"),
        ("DawnWebGPUCache", "WebGPU 缓存")]

    /// 只使用已知的可重建目录。安装树、项目依赖、仓库源码和用户资料保持原样。
    private static let developerCaches: [(LibrarySource, [(String, String)])] = [
        (.npm, [(".npm/_cacache", "软件包缓存"), (".npm/_npx", "命令缓存"),
                ("Library/Caches/Yarn", "Yarn 下载缓存"), ("Library/Caches/pnpm", "pnpm 下载缓存")]),
        (.python, [("Library/Caches/pip", "pip 下载缓存"), (".cache/pip", "pip 下载缓存"),
                   ("Library/Caches/pypoetry/artifacts", "Poetry 下载缓存"), (".cache/uv/wheels-v3", "uv 构建缓存")]),
        (.homebrew, [("Library/Caches/Homebrew/downloads", "安装包缓存"), ("Library/Caches/Homebrew/api", "索引缓存")]),
        (.cocoapods, [("Library/Caches/CocoaPods", "下载缓存")]),
        (.rubyGems, [(".gem/specs", "索引缓存")]),
        (.cargo, [(".cargo/registry/cache", "软件包缓存")]),
        (.go, [("Library/Caches/go-build", "构建缓存"), ("go/pkg/mod/cache/download", "下载缓存")]),
        (.gradle, [(".gradle/caches", "构建缓存"), (".gradle/wrapper/dists", "发行包缓存")]),
        (.nuget, [(".local/share/NuGet/http-cache", "HTTP 缓存")]),
        (.composer, [("Library/Caches/composer", "下载缓存"), (".composer/cache", "下载缓存")]),
        (.dart, [(".pub-cache/_temp", "临时下载缓存")]),
        (.swiftPM, [("Library/Caches/org.swift.swiftpm/repositories", "仓库缓存"),
                    ("Library/Caches/org.swift.swiftpm/manifests", "清单缓存")]),
        (.carthage, [("Library/Caches/org.carthage.CarthageKit", "构建缓存")]),
        (.vcpkg, [(".cache/vcpkg/archives", "二进制缓存")]),
        (.bazel, [("Library/Caches/bazel", "构建缓存"), (".cache/bazel", "构建缓存")])
    ]
}

/// A system privacy prompt can block open(2) indefinitely. Keep those calls off
/// the cooperative executor and never wait for a late result after cancellation.
nonisolated final class CacheDirectoryRead: @unchecked Sendable {
    enum Lane: Int, Sendable { case regular, container, system }
    struct Result: Sendable {
        let size: Int64
        let complete: Bool
        var digest: Data?
        var issue: CacheReadIssue?
        var timedOut: Bool { issue == .waiting }
        var busy: Bool { issue == .deferred }
    }
    private static let queue = DispatchQueue(label: "CleanMac.cacheIO", qos: .userInitiated, attributes: .concurrent)
    private static let active = OSAllocatedUnfairLock(initialState: [CleanupFileIdentity: Lane]())
    private let lock = NSLock()
    private let request = ScanToken()
    private var lastProgress = ContinuousClock.now
    private var completion: CheckedContinuation<Result, Never>?

    /// 给系统提示留出一次全局等待时间。没有线程返回时不再向阻塞队列追加读取。
    static func waitForResponse(_ stalled: [CleanupFileIdentity], token: ScanToken,
                                timeout: Duration = .seconds(12)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !token.isCancelled && !Task.isCancelled {
            if active.withLock({ jobs in stalled.isEmpty || stalled.contains { jobs[$0] == nil } }) { return true }
            if ContinuousClock.now >= deadline { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    static func measure(_ url: URL, identity: CleanupFileIdentity, token: ScanToken,
                        lane: Lane, recordChanges: Bool) async -> Result {
        await CacheDirectoryRead().run(identity: identity, token: token, lane: lane) { request, heartbeat in
            guard !request.isCancelled, identity.isDirectory, CleanupFileIdentity.capture(at: url.path) == identity,
                  url.resolvingSymlinksInPath().path == url.path else { return Result(size: 0, complete: false, issue: .changed) }
            let measurement = DirectoryScanner().measureDirectory(url, token: request, recordChanges: recordChanges,
                                                                   heartbeat: heartbeat)
            let stable = measurement.complete && CleanupFileIdentity.capture(at: url.path) == identity
            return Result(size: measurement.size, complete: stable, digest: stable ? measurement.digest : nil,
                          issue: stable ? nil : (measurement.issue ?? .changed))
        }
    }

    func run(identity: CleanupFileIdentity, token: ScanToken, lane: Lane = .regular, timeout: Duration = .seconds(3),
             work: @escaping @Sendable (ScanToken, () -> Void) -> Result) async -> Result {
        // A blocked syscall cannot be force-cancelled. Never queue it twice or
        // create unbounded waiting threads across repeated scans.
        let rejection: Result? = Self.active.withLock { current in
            if current[identity] != nil { return Result(size: 0, complete: false, issue: .waiting) }
            if current.values.count(where: { $0 == lane }) >= 8 {
                return Result(size: 0, complete: false, issue: .deferred)
            }
            current[identity] = lane
            return nil
        }
        if let rejection { return rejection }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            lock.withLock { completion = continuation; lastProgress = .now }
            timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let expired = self.lock.withLock { self.lastProgress.duration(to: .now) >= timeout }
                if token.isCancelled || expired {
                    self.request.cancel()
                    self.finish(Result(size: 0, complete: false, issue: .waiting))
                }
            }
            timer.resume()
            Self.queue.async { [self] in
                let result = work(request) { self.lock.withLock { self.lastProgress = .now } }
                _ = Self.active.withLock { $0.removeValue(forKey: identity) }
                finish(result)
            }
        }
    }

    private func finish(_ result: Result) {
        let callback = lock.withLock {
            defer { completion = nil }
            return completion
        }
        callback?.resume(returning: result)
    }
}
