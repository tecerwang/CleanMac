import Foundation

@main
struct CleanupChecks {
    static func main() async throws {
        let fileManager = FileManager.default
        let home = fileManager.temporaryDirectory
            .appendingPathComponent("CleanMac-cleanup-fixture-" + UUID().uuidString).standardizedFileURL
        try fileManager.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: home) }

        func createFile(_ relative: String, data: Data = Data([1])) throws -> URL {
            let url = home.appendingPathComponent(relative).standardizedFileURL
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            return url
        }

        let safari = try createFile("Library/Caches/com.apple.Safari/cache.bin")
        let generic = try createFile("Library/Caches/Other/cache.bin")
        _ = try createFile("Library/Caches/Google/Chrome/Default/cache.bin")
        let cacheSibling = try createFile("Library/Caches/Google/Other/cache.bin")
        _ = try createFile("Library/Developer/Xcode/Archives/Release.xcarchive/dSYMs/release")
        _ = try createFile("Library/Application Support/Firefox/Profiles/profile/storage/default/web-db")
        _ = try createFile("Library/Application Support/Firefox/Profiles/profile/cache2/entries/cache.bin")
        for number in 0..<301 { _ = try createFile(".Trash/entry-\(number)") }
        let zero = try createFile(".Trash/zero", data: Data())
        let outside = try createFile("outside")
        let link = home.appendingPathComponent(".Trash/link").standardizedFileURL
        try fileManager.createSymbolicLink(at: link, withDestinationURL: outside)
        let categories = await JunkScanner(home: home).scan()
        let items = categories.flatMap(\.items)
        precondition(!items.contains { $0.path.contains("Release.xcarchive") || $0.path.contains("/storage/") })
        precondition(items.contains { $0.path == safari.path })
        precondition(items.contains { $0.path == generic.deletingLastPathComponent().path })
        precondition(items.contains { $0.path == cacheSibling.deletingLastPathComponent().path })
        precondition(CleanupEngine.overlappingParents(Set(items.filter { !$0.permanentDeleteOnly }.map(\.path))).isEmpty)
        precondition(items.filter(\.permanentDeleteOnly).count == 303)
        precondition(items.contains { $0.path == zero.path && $0.size == 0 })
        precondition(items.contains { $0.path == link.path && $0.identity.isSymbolicLink })
        print("PASS candidate coverage: safe defaults, disjoint browser caches, full personal Trash including empty items and links")

        let stale = try createFile(".Trash/changed")
        let replacement = try createFile(".Trash/replacement")
        let staleIdentity = try identity(stale)
        try fileManager.moveItem(at: stale, to: home.appendingPathComponent("original"))
        try fileManager.moveItem(at: replacement, to: stale)
        let frozen = CleanupPlan(operation: .deleteFromUserTrash, targets: [
            target(zero, identity: try identity(zero)),
            target(link, identity: try identity(link)),
            target(stale, identity: staleIdentity),
            target(outside, identity: try identity(outside)),
        ])
        let arrivedAfterReview = try createFile(".Trash/arrived")
        let engine = CleanupEngine(home: home.path)
        let report = await engine.perform(frozen)
        precondition(report.outcomes.map(\.status) == [.succeeded, .succeeded, .skipped, .skipped], "\(report.errors)")
        precondition(!fileManager.fileExists(atPath: zero.path))
        precondition(!fileManager.fileExists(atPath: link.path))
        precondition(fileManager.fileExists(atPath: stale.path))
        precondition(fileManager.fileExists(atPath: outside.path))
        precondition(fileManager.fileExists(atPath: arrivedAfterReview.path))
        let linkedHome = home.appendingPathComponent("linked-home").standardizedFileURL
        try fileManager.createDirectory(at: linkedHome, withIntermediateDirectories: false)
        let linkedTrash = linkedHome.appendingPathComponent(".Trash")
        try fileManager.createSymbolicLink(at: linkedTrash, withDestinationURL: home.appendingPathComponent(".Trash"))
        let linkedItem = linkedTrash.appendingPathComponent(arrivedAfterReview.lastPathComponent)
        let redirected = CleanupPlan(operation: .deleteFromUserTrash, targets: [target(linkedItem, identity: try identity(linkedItem))])
        let redirectedReport = await CleanupEngine(home: linkedHome.path).perform(redirected)
        precondition(redirectedReport.outcomes.first?.status == .skipped)
        precondition(fileManager.fileExists(atPath: arrivedAfterReview.path))
        print("PASS permanent deletion: exact reviewed objects, changed object skipped, unrelated file and link target retained")

        let fixtureA = try createFile("Apps/A.app/Contents/Info.plist").deletingLastPathComponent().deletingLastPathComponent()
        let fixtureB = try createFile("Apps/B.app/Contents/Info.plist").deletingLastPathComponent().deletingLastPathComponent()
        let appA = AppEntry(id: "A", name: "A", bundleIdentifier: "com.example.App", path: fixtureA.path,
            version: "1", size: 1, sizeText: "1 B", isSystemApp: false, identity: try identity(fixtureA))
        let appB = AppEntry(id: "B", name: "B", bundleIdentifier: "com.example.Other", path: fixtureB.path,
            version: "1", size: 1, sizeText: "1 B", isSystemApp: false, identity: try identity(fixtureB))
        let uuid = "550E8400-E29B-41D4-A716-446655440000"
        let pref = try createFile("Library/Preferences/ByHost/com.example.App.\(uuid).plist")
        _ = try createFile("Library/Preferences/ByHost/com.example.App.Helper.\(uuid).plist")
        _ = try createFile("Library/Preferences/ByHost/com.example.AppHelper.\(uuid).plist")
        let associated = UninstallerScanner(home: home).relatedData(for: appA)
        precondition(associated.map(\.path) == [pref.path])
        let plan = CleanupPlan(operation: .uninstall(appName: "A"), targets: [
            target(home.appendingPathComponent("Missing.app"), identity: nil),
            associated[0].target,
        ])
        let blocked = await engine.perform(plan)
        precondition(blocked.outcomes.map(\.status) == [.skipped, .skipped])
        precondition(fileManager.fileExists(atPath: pref.path))
        print("PASS uninstall ordering and exact ByHost ownership")

        let relatedB = JunkItem(id: outside.path, path: outside.path, displayPath: outside.path, name: "B data",
            size: 1, sizeText: "1 B", categoryID: "related", permanentDeleteOnly: false, identity: try identity(outside))
        let fixture = UninstallerFixture(apps: [appA, appB], relatedA: associated, relatedB: [relatedB])
        let model = ScannerViewModel(restoreCache: false, observeVolumes: false,
            uninstallerOperation: { token, _ in await fixture.scan(token: token) },
            relatedDataOperation: { app, _ in await fixture.related(app: app) })
        model.scanUninstaller()
        try await wait { !model.isScanning }
        precondition(model.apps.map(\.id) == ["A", "B"])
        model.selectedAppID = appA.id
        try await wait { await fixture.startedA }
        precondition(model.isLoadingRelatedData && model.uninstallPlan() == nil)
        model.selectedAppID = appB.id
        try await wait { model.relatedDataReady }
        model.setRelatedChecked(relatedB, true)
        guard let reviewed = model.uninstallPlan() else { fatalError("no uninstall plan") }
        precondition(reviewed.targets.map(\.path) == [fixtureB.path, relatedB.path] && model.isCurrentReview(reviewed))
        model.setRelatedChecked(relatedB, false)
        precondition(!model.isCurrentReview(reviewed))
        model.performCleanup(reviewed)
        precondition(!model.isCleaning)
        model.setRelatedChecked(relatedB, true)
        await fixture.releaseA()
        try await wait { await fixture.finishedA }
        try await Task.sleep(for: .milliseconds(50))
        precondition(model.relatedItems.map(\.path) == [relatedB.path])
        precondition(model.isCurrentReview(reviewed))

        model.scanUninstaller()
        try await wait { await fixture.scanCount == 2 }
        model.cancelScan()
        try await wait { !model.isScanning }
        precondition(model.apps.map(\.id) == ["A", "B"] && model.selectedAppID == appB.id && model.relatedDataReady)
        print("PASS uninstall ViewModel: late data cannot overwrite selection, review waits for matching results, cancelling refresh keeps previous state")
        try await cacheBrowserChecks(home: home.appendingPathComponent("cache-browser", isDirectory: true))
        if ProcessInfo.processInfo.environment["CLEANMAC_TEST_CACHE_TRASH"] == "1" {
            try await trashFixture()
        }
    }

    private static func cacheBrowserChecks(home: URL) async throws {
        let fm = FileManager.default
        func write(_ file: String, data: Data = Data([1])) throws -> URL {
            let url = home.appendingPathComponent(file)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            return url.deletingLastPathComponent()
        }
        func bundle(_ path: String, _ identifier: String) throws {
            let root = path.hasSuffix(".app") ? "/Contents/" : "/Resources/"
            let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": identifier],
                                                          format: .xml, options: 0)
            _ = try write(path + root + "Info.plist", data: info)
        }
        let app = "Applications/Sample.app"
        let embedded = app + "/Contents/Frameworks/Video.framework"
        try bundle(app, "example.Sample")
        try bundle(embedded, "example.Video")
        try bundle("Applications/NoCache.app", "example.Nothing")
        try bundle("Applications/Untrusted.app", "../Documents")
        try bundle("Applications/Browser.app", "com.google.Chrome")
        try bundle("Applications/Firefox.app", "org.mozilla.firefox")
        try bundle("Applications/Other.app", "example.Other")
        try bundle("Applications/Copy.app", "example.Other")
        try bundle("Frameworks/System.framework", "example.System")
        let direct = try write("Library/Caches/example.Sample/regular.dat")
        let sandbox = try write("Library/Containers/example.Sample/Data/Library/Caches/regular.dat")
        let inner = try write("Library/Caches/example.Video/video.dat")
        let same = try write("Library/Caches/example.Other/same.dat")
        let system = try write("Library/Caches/example.System/test.dat")
        let npm = try write(".npm/_cacache/content/file")
        let capped = DirectoryScanner().measureDirectory(npm.deletingLastPathComponent(), token: nil,
                                                          recordChanges: true, maxEntries: 1)
        precondition(!capped.complete && capped.digest == nil && capped.issue == .limit,
                     "one pending directory was dropped at the scan limit")
        let denied = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError,
                             userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: 1)])
        precondition(CacheReadIssue.classify(denied) == .denied && CacheReadIssue.posix(13) == .permission)
        let chrome = try write("Library/Caches/Google/Chrome/Default/Cache/data")
        let profile = try write("Library/Application Support/Google/Chrome/Profile 1/Code Cache/data")
        let firefox = try write("Library/Application Support/Firefox/Profiles/default/cache2/cache.data")
        for file in ["Library/Application Support/Firefox/Profiles/default/storage/db",
                     "Library/Application Support/Google/Chrome/Profile 1/Login Data",
                     "Library/Application Support/example.Sample/chat", "Library/Developer/Xcode/Archives/Release.xcarchive/data",
                     "Library/Caches/example.SampleHelper/db", "Library/Documents/db", "node_modules/package/file"] {
            _ = try write(file)
        }
        try fm.createSymbolicLink(at: home.appendingPathComponent("Library/Caches/example.Nothing"), withDestinationURL: direct)
        let scanner = AppCacheScanner(home: home, applicationRoots: [home.appendingPathComponent("Applications")],
                                      frameworkRoots: [home.appendingPathComponent("Frameworks")])
        let model = ScannerViewModel(cacheStore: ScanCacheStore(url: home.appendingPathComponent("state/base.plist")),
                                     restoreCache: true, observeVolumes: false)
        precondition(model.isRestoringScanCache && model.canBrowseAppCaches)
        model.scanAppCaches(using: scanner)
        precondition(model.scanningAppCaches && !model.canBrowseAppCaches)
        try await wait { !model.isScanning }
        precondition(!model.isRestoringScanCache && !model.scanningAppCaches)
        guard let snapshot = model.appCaches else { fatalError("no cache snapshot") }
        precondition(snapshot.counts[.application] == 7 && snapshot.counts[.framework] == 2 && snapshot.counts[.developer] == 1)
        let hostID = home.appendingPathComponent(app).path
        precondition(snapshot.children[hostID]?.first?.id == home.appendingPathComponent(embedded).path)
        precondition(snapshot.byID[hostID]?.size == 2 && snapshot.byID[hostID]?.matches("Containers/example.Sample") == true)
        let selectedOnly = snapshot.selectedSources([direct.path, same.path, system.path])
        precondition(selectedOnly.count == 1 && selectedOnly.first?.id == hostID && selectedOnly.first?.size == 1)
        precondition(selectedOnly.first?.matches("Containers/example.Sample") == false)
        let allowed = Set([direct, sandbox, inner, npm.deletingLastPathComponent(), chrome, profile, firefox].map(\.path))
        precondition(Set(snapshot.targets.keys) == allowed, "unexpected candidates \(snapshot.targets.keys)")
        precondition(snapshot.sharedBytes == 1 && snapshot.totalBytes == 9)
        precondition(snapshot.warnings.contains { $0.issue == .link && $0.path.hasSuffix("/example.Nothing") })
        precondition(snapshot.sources.filter { $0.bundleID == "example.Other" }.allSatisfy {
            $0.locations.first?.shared == true && $0.selectableIDs.isEmpty
        })
        precondition(model.checkedCacheIDs.isEmpty && model.appCachePlan() == nil)
        model.setCacheChecked([same.path, system.path, home.path], true)
        precondition(model.appCachePlan() == nil)
        model.setCacheChecked([direct.path, sandbox.path, inner.path], true)
        model.setCacheChecked([sandbox.path], false)
        guard let plan = model.appCachePlan(), let target = snapshot.targets[direct.path] else { fatalError("no plan") }
        precondition(!plan.operation.isPermanent && Set(plan.targets.map(\.path)) == [direct.path, inner.path])
        precondition(model.isCurrentReview(plan))
        model.setCacheChecked([inner.path], false)
        precondition(!model.isCurrentReview(plan))
        model.performCleanup(plan)
        precondition(!model.isCleaning && model.cleanupReport == nil)
        model.setCacheChecked([profile.path], true)
        precondition(model.checkedCacheIDs.count == plan.targets.count && !model.isCurrentReview(plan))
        model.setCacheChecked([inner.path], true)
        precondition(plan.targets.count == 2 && plan.estimatedBytes == 2 && !model.isCurrentReview(plan))
        model.scanAppCaches(using: scanner)
        model.cancelScan()
        try await wait { !model.isScanning }
        precondition(model.appCaches?.id == snapshot.id && model.checkedCacheIDs.count == 3)
        print("PASS cache browser: app/framework links, empty sources, protected and shared locations, safe roots, frozen selection, cancellation")

        guard let npmTarget = snapshot.targets[npm.deletingLastPathComponent().path] else { fatalError("no npm cache") }
        let before = await AppCacheScanner.changeSinceScan(npmTarget)
        precondition(before == nil)
        let nested = npm.appendingPathComponent("file")
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: nested.path)
        let modified = await AppCacheScanner.changeSinceScan(npmTarget)
        precondition(modified != nil, "equal size, changed nested file must be retained")
        let newChild = try write("Library/Caches/example.Sample/sub/new.dat")
        let added = await AppCacheScanner.changeSinceScan(target)
        precondition(added != nil && newChild.path.hasPrefix(direct.path + "/"))
        let link = newChild.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: sandbox)
        let linked = await scanner.scan(token: ScanToken())
        precondition(linked.targets[direct.path] == nil && linked.targets[sandbox.path] != nil)
        precondition(linked.byID[hostID]?.locations.first { $0.path == direct.path }?.size == 2)
        precondition(linked.byID[hostID]?.warnings.first?.issue == .link)
        precondition(linked.selectedSources([sandbox.path]).first?.warnings.isEmpty == true)
        precondition(!linked.invalidating([hostID]).warnings.contains { $0.path.contains("example.Sample") })
        precondition(!linked.invalidating([direct.path]).warnings.contains { $0.path.contains("example.Sample") })
        print("PASS review guards: selection changes, equal-size edits, new descendants and nested links")

        let inventory = scanner.inventory(token: ScanToken())
        let blockedIdentity = try identity(sandbox)
        let limit = ContinuousClock.now
        let timeout = await CacheDirectoryRead().run(identity: blockedIdentity, token: ScanToken(), timeout: .milliseconds(100)) { _, _ in
            Thread.sleep(forTimeInterval: 1)
            return .init(size: 9, complete: true)
        }
        precondition(timeout.timedOut && !timeout.complete && limit.duration(to: .now) < .milliseconds(850))
        let duplicate = await CacheDirectoryRead().run(identity: blockedIdentity, token: ScanToken()) { _, _ in
            fatalError("Still blocked, must not launch a duplicate worker")
        }
        precondition(duplicate.timedOut && !duplicate.complete)
        let blocked = await CacheDirectoryRead.waitForResponse([blockedIdentity], token: ScanToken(), timeout: .milliseconds(50))
        precondition(!blocked)
        let cancelled = ScanToken()
        let cancelResult = await CacheDirectoryRead().run(identity: try identity(inner), token: cancelled) { _, _ in
            cancelled.cancel()
            Thread.sleep(forTimeInterval: 0.5)
            return .init(size: 12, complete: true)
        }
        precondition(!cancelResult.complete)
        let cancelledWait = await CacheDirectoryRead.waitForResponse([blockedIdentity], token: cancelled)
        precondition(!cancelledWait)
        let resumed = await CacheDirectoryRead.waitForResponse([blockedIdentity], token: ScanToken(), timeout: .seconds(2))
        precondition(resumed)
        let retry = await CacheDirectoryRead.measure(sandbox, identity: blockedIdentity, token: ScanToken(),
                                                     lane: .container, recordChanges: true)
        precondition(retry.complete && retry.size == 1 && retry.issue == nil)
        let delayed = try (0..<9).map { try identity(write("blocked/\($0)/test")) }
        let gate = DispatchSemaphore(value: 0)
        await withTaskGroup(of: CacheDirectoryRead.Result.self) { group in
            for id in delayed.prefix(8) {
                group.addTask {
                    await CacheDirectoryRead().run(identity: id, token: ScanToken(), lane: .system,
                                                   timeout: .milliseconds(80)) { _, _ in
                        _ = gate.wait(timeout: .now() + 3)
                        return .init(size: 1, complete: true)
                    }
                }
            }
            for await result in group { precondition(result.timedOut) }
        }
        let saturated = await CacheDirectoryRead().run(identity: delayed[8], token: ScanToken(), lane: .system) { _, _ in
            fatalError("Do not oversubscribe blocked system reads")
        }
        let normal = await CacheDirectoryRead().run(identity: delayed[8], token: ScanToken()) { _, _ in
            .init(size: 5, complete: true)
        }
        for _ in 0..<8 { gate.signal() }
        precondition(saturated.busy && normal.complete && normal.size == 5)
        print("PASS stalled cache read: timeout, retry deduplication, cancellation, late results and isolated system reads")
        precondition(inventory.validationFailure(for: target, running: [], openPaths: [], servicePaths: []) == nil)
        precondition(inventory.validationFailure(for: target, running: ["example.sample"], openPaths: [], servicePaths: []) != nil)
        precondition(inventory.validationFailure(for: target, running: [], openPaths: [direct.path.lowercased()], servicePaths: []) != nil)
        precondition(inventory.validationFailure(for: target, running: [], openPaths: [], servicePaths: [direct.path + "/worker.log"]) != nil)
        try bundle("Applications/Second.app", "example.Sample")
        let shared = scanner.inventory(token: ScanToken())
        precondition(shared.validationFailure(for: target, running: [], openPaths: [], servicePaths: []) != nil)
        try fm.moveItem(at: direct, to: home.appendingPathComponent("original"))
        _ = try write("Library/Caches/example.Sample/replacement")
        let updated = scanner.inventory(token: ScanToken())
        precondition(updated.validationFailure(for: target, running: [], openPaths: [], servicePaths: []) != nil)
        await model.invalidateMovedPaths([direct.path, hostID])
        precondition(model.appCaches?.byID[hostID] == nil && model.appCaches?.children[hostID] == nil)
        precondition(model.checkedCacheIDs == [profile.path])
        model.performCleanup(plan)
        precondition(!model.isCleaning && model.cleanupReport == nil)
        model.scanAppCaches(using: scanner)
        try await wait { !model.isScanning }
        precondition(model.checkedCacheIDs.isEmpty && model.appCaches?.id != snapshot.id)
        print("PASS cache preflight: running owner, open paths, service references, new copies, replacement, invalidation and stale review")

        try bundle("Applications/Package.app", "org.swift.swiftpm")
        let repositories = try write("Library/Caches/org.swift.swiftpm/repositories/metadata")
        let spoofed = try write("Library/Caches/example.External/file")
        try bundle("outside.app", "example.External")
        let fake = home.appendingPathComponent("Applications/Fake.app/Contents")
        try fm.createDirectory(at: fake, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: fake.appendingPathComponent("Info.plist"),
                                  withDestinationURL: home.appendingPathComponent("outside.app/Contents/Info.plist"))
        let versioned = app + "/Contents/Frameworks/Versioned.framework"
        try bundle(versioned + "/Versions/A", "example.Versioned")
        try fm.createSymbolicLink(atPath: home.appendingPathComponent(versioned + "/Resources").path,
                                  withDestinationPath: "Versions/A/Resources")
        let frameworkCache = try write("Library/Caches/example.Versioned/file")
        let overlaps = await scanner.scan(token: ScanToken())
        precondition(overlaps.targets[repositories.path] == nil &&
            overlaps.sources.flatMap(\.locations).filter { $0.path == repositories.path && $0.shared }.count == 2)
        precondition(overlaps.targets[spoofed.path] == nil && overlaps.targets[frameworkCache.path] != nil)
        precondition(!AppInventory.validIdentifier("CleanMac") && !AppInventory.validIdentifier("a..b"))
        try bundle("Applications/Case.app", "example.Case")
        let actual = try write("Library/Caches/example.case/file")
        let alias = home.appendingPathComponent("Library/Caches/example.Case")
        if fm.fileExists(atPath: alias.path) {
            let corrected = await scanner.scan(token: ScanToken())
            precondition(corrected.targets[actual.path] != nil && corrected.targets[alias.path] == nil)
            precondition(scanner.inventory(token: ScanToken()).validationFailure(for: corrected.targets[actual.path]!,
                running: [], openPaths: [], servicePaths: []) == nil)
        }
        print("PASS cache diagnostics: case-only spelling, symlinks, POSIX errors, entry cap and bounded retry")
        print("PASS ownership: nested claims stay shared, external plists rejected, versioned framework metadata retained")
    }

    /// Only a newly-created synthetic home is eligible. Restore exactly the object returned by trashItem.
    private static func trashFixture() async throws {
        let fm = FileManager.default
        let parent = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("build")
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let home = parent.appendingPathComponent("CleanMac-CacheTest-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: home) }
        let cache = home.appendingPathComponent(".npm/_cacache")
        let openCache = home.appendingPathComponent(".npm/_npx")
        let preserved = home.appendingPathComponent("Library/Caches/Homebrew/api")
        let changed = home.appendingPathComponent("Library/Caches/Homebrew/downloads")
        for folder in [cache, openCache, preserved, changed] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([37]).write(to: folder.appendingPathComponent("sample"))
        }
        let handle = try FileHandle(forReadingFrom: openCache.appendingPathComponent("sample"))
        defer { try? handle.close() }
        let scanner = AppCacheScanner(home: home, applicationRoots: [], frameworkRoots: [])
        let snapshot = await scanner.scan(token: ScanToken())
        guard let plan = snapshot.plan(for: [cache.path, openCache.path, changed.path]), plan.targets.count == 3 else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        let unreviewed = changed.appendingPathComponent("new")
        try Data([42]).write(to: unreviewed)
        let report = await Task.detached {
            await CleanupEngine(home: home.path).perform(plan)
        }.value
        for outcome in report.outcomes where outcome.status == .succeeded {
            guard let trashPath = outcome.trashPath,
                  let expected = outcome.target.identity, CleanupFileIdentity.capture(at: trashPath) == expected else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try fm.moveItem(atPath: trashPath, toPath: outcome.target.path)
        }
        guard report.movedPaths == [cache.path], report.skippedCount == 2,
              report.outcomes.first(where: { $0.target.path == changed.path })?.detail?.contains("内容已变化") == true,
              fm.fileExists(atPath: unreviewed.path),
              fm.fileExists(atPath: openCache.path), fm.fileExists(atPath: preserved.path) else {
            print("Unexpected cache outcomes", report.errors)
            throw CocoaError(.fileWriteUnknown)
        }
        print("PASS actual Trash: selected fixture restored, open and changed caches skipped, unchecked cache unaffected")
    }

    private static func target(_ url: URL, identity: CleanupFileIdentity?) -> CleanupTarget {
        CleanupTarget(path: url.path, name: url.lastPathComponent, estimatedBytes: 0, identity: identity)
    }

    private static func identity(_ url: URL) throws -> CleanupFileIdentity {
        guard let identity = CleanupFileIdentity.capture(at: url.path) else { throw CocoaError(.fileReadUnknown) }
        return identity
    }

    private static func wait(until condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw CocoaError(.validationMissingMandatoryProperty) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor UninstallerFixture {
    let apps: [AppEntry]
    let relatedA: [JunkItem]
    let relatedB: [JunkItem]
    private(set) var scanCount = 0
    private(set) var startedA = false
    private(set) var finishedA = false
    private var allowA = false

    init(apps: [AppEntry], relatedA: [JunkItem], relatedB: [JunkItem]) {
        self.apps = apps
        self.relatedA = relatedA
        self.relatedB = relatedB
    }

    func scan(token: ScanToken) async -> [AppEntry] {
        scanCount += 1
        if scanCount == 1 { return apps }
        while !token.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        return []
    }

    func related(app: AppEntry) async -> [JunkItem] {
        guard app.id == "A" else { return relatedB }
        startedA = true
        while !allowA { try? await Task.sleep(for: .milliseconds(5)) }
        finishedA = true
        return relatedA
    }

    func releaseA() { allowA = true }
}
