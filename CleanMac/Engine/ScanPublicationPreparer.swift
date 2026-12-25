import Foundation

/// Plain values are assembled off the main actor. Never mutate an @Published
/// dictionary per directory: Combine's value snapshots can force repeated copies.
nonisolated struct PreparedScanPublication: Sendable {
    var summary: ScanResult?
    var children: [String: [DirectoryEntry]]
    var sizes: [String: Int64]
    var warnings: [String: String]
    var expanded: Set<String>
    var rows: [DirectoryEntry]
    var patch: DirectoryCachePatch? = nil
}

nonisolated enum ScanPublicationPreparer {
    typealias Progress = @Sendable (_ stage: String, _ count: Int) -> Void

    static func fullScan(_ result: ScanResult, previous: PreparedScanPublication,
                         roots: [DirectoryEntry], token: ScanToken,
                         progress: Progress = { _, _ in }) throws -> PreparedScanPublication {
        try token.checkCancellation()
        if result.cancelled { throw CancellationError() }
        var summary = result
        // The UI/cache already own the tree separately. Do not keep another
        // long-lived copy in ScanResult when a subtree is subsequently refreshed.
        summary.directorySnapshot = nil
        guard let snapshot = result.directorySnapshot else {
            var prepared = previous
            prepared.summary = summary
            return prepared
        }
        if snapshot.cancelled { throw CancellationError() }
        var warnings = snapshot.warningsByPath ?? [:]
        if snapshot.warningsByPath == nil, snapshot.unreadableCount > 0 {
            warnings.reserveCapacity(snapshot.childrenByPath.count)
            let warning = "有 \(snapshot.unreadableCount) 项无法读取，当前为可读取内容的统计。"
            var count = 0
            for path in snapshot.childrenByPath.keys {
                try token.checkCancellation()
                warnings[path] = warning
                count += 1
                if count.isMultiple(of: 16_384) { progress("告警", count) }
            }
        }
        let rows = try filesystemRows(roots: roots, children: snapshot.childrenByPath,
            sizes: snapshot.sizesByPath, expanded: previous.expanded, token: token, progress: progress)
        try token.checkCancellation()
        return PreparedScanPublication(summary: summary, children: snapshot.childrenByPath,
            sizes: snapshot.sizesByPath, warnings: warnings, expanded: previous.expanded, rows: rows)
    }

    static func directoryRefresh(_ outcome: DirectoryScanResult, root: String,
                                 previous: PreparedScanPublication, roots: [DirectoryEntry], token: ScanToken,
                                 progress: Progress = { _, _ in }) throws -> PreparedScanPublication {
        try token.checkCancellation()
        if outcome.cancelled { throw CancellationError() }
        let root = URL(fileURLWithPath: root).standardizedFileURL.path
        let warning = outcome.unreadableCount > 0 || (outcome.excludedMountCount ?? 0) > 0
            ? "有 \(outcome.unreadableCount) 项无法读取，跳过 \(outcome.excludedMountCount ?? 0) 个卷边界。当前为可读取部分。"
            : nil
        var patch = DirectoryCachePatch(children: outcome.childrenByPath, sizes: outcome.sizesByPath,
            warnings: outcome.warningsByPath ?? [:], expandedRoot: root)
        patch.sizes[root] = outcome.rootSize
        patch.warnings[root] = warning
        try patch.findRemovals(under: [root], children: previous.children, sizes: previous.sizes,
            warnings: previous.warnings, token: token) { progress("替换目录", $0) }
        if let previousSize = previous.sizes[root] {
            try updateAncestors(of: root, delta: outcome.rootSize - previousSize, remove: false,
                previous: previous, patch: &patch, token: token)
        }
        var prepared = try applying(patch, to: previous, roots: roots, token: token, progress: progress)
        if var summary = prepared.summary, summary.hasLocalChanges != true {
            summary.hasLocalChanges = true
            prepared.summary = summary
            prepared.patch?.result = summary
        }
        return prepared
    }

    static func invalidating(_ paths: [String], previous: PreparedScanPublication,
                             roots: [DirectoryEntry]) throws -> PreparedScanPublication {
        let token = ScanToken()
        let paths = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        let topPaths = paths.filter { path in
            var parent = DirectoryCachePatch.parentPath(of: path)
            while let current = parent {
                if paths.contains(current) { return false }
                parent = DirectoryCachePatch.parentPath(of: current)
            }
            return true
        }
        var ancestors = Set<String>()
        for path in topPaths {
            var parent = DirectoryCachePatch.parentPath(of: path)
            while let current = parent, ancestors.insert(current).inserted {
                parent = DirectoryCachePatch.parentPath(of: current)
            }
        }
        func affected(_ path: String) -> Bool {
            var candidate: String? = path
            while let current = candidate {
                if topPaths.contains(current) { return true }
                candidate = DirectoryCachePatch.parentPath(of: current)
            }
            return false
        }
        var patch = DirectoryCachePatch()
        try patch.findRemovals(under: Array(topPaths), children: previous.children, sizes: previous.sizes,
            warnings: previous.warnings, token: token) { _ in }
        for path in topPaths {
            let parent = DirectoryCachePatch.parentPath(of: path)
            let oldEntry = parent.flatMap { previous.children[$0]?.first(where: { $0.path == path }) }
            try updateAncestors(of: path, delta: -(previous.sizes[path] ?? oldEntry?.size ?? 0),
                remove: true, previous: previous, patch: &patch, token: token)
        }
        if var summary = previous.summary {
            func updated(_ items: [DiskItem]) -> [DiskItem] {
                items.compactMap { item in
                    guard !affected(item.absolutePath) else { return nil }
                    if let size = patch.sizes[item.absolutePath] { return item.withSize(size) }
                    return ancestors.contains(item.absolutePath) ? nil : item
                }.sorted { $0.size > $1.size }
            }
            summary.largestFiles = updated(summary.largestFiles)
            summary.largestFolders = updated(summary.largestFolders)
            summary.residues = updated(summary.residues)
            summary.hasLocalChanges = true
            patch.result = summary
        }
        return try applying(patch, to: previous, roots: roots, token: token)
    }

    /// Update only ancestors that actually included this child. In particular,
    /// refreshing a mounted volume must never add it to the parent volume total.
    private static func updateAncestors(of path: String, delta: Int64, remove: Bool,
                                        previous: PreparedScanPublication, patch: inout DirectoryCachePatch,
                                        token: ScanToken) throws {
        var child = path
        var removesChild = remove
        var adjustment = delta
        while let parent = DirectoryCachePatch.parentPath(of: child) {
            try token.checkCancellation()
            guard var siblings = patch.children[parent] ?? previous.children[parent],
                  let index = siblings.firstIndex(where: { $0.path == child }) else { break }
            let oldSize = siblings[index].size
            let newSize = removesChild ? 0 : patch.sizes[child] ?? max(0, oldSize + adjustment)
            if removesChild {
                siblings.remove(at: index)
            } else {
                siblings[index] = siblings[index].withSize(newSize)
                if newSize != oldSize { siblings.sort { $0.size > $1.size } }
            }
            adjustment = newSize - oldSize
            patch.children[parent] = siblings
            if let old = patch.sizes[parent] ?? previous.sizes[parent] {
                patch.sizes[parent] = max(0, old + adjustment)
            }
            child = parent
            removesChild = false
        }
    }

    private static func applying(_ patch: DirectoryCachePatch, to previous: PreparedScanPublication,
                                 roots: [DirectoryEntry], token: ScanToken,
                                 progress: Progress = { _, _ in }) throws -> PreparedScanPublication {
        var prepared = previous
        try patch.apply(children: &prepared.children, sizes: &prepared.sizes, warnings: &prepared.warnings, token: token)
        if let root = patch.expandedRoot { prepared.expanded.insert(root) }
        if let summary = patch.result { prepared.summary = summary }
        prepared.patch = patch
        prepared.rows = try filesystemRows(roots: roots, children: prepared.children,
            sizes: prepared.sizes, expanded: prepared.expanded, token: token, progress: progress)
        try token.checkCancellation()
        return prepared
    }

    static func filesystemRows(roots: [DirectoryEntry], children: [String: [DirectoryEntry]],
                               sizes: [String: Int64], expanded: Set<String>, token: ScanToken,
                               progress: Progress = { _, _ in }) throws -> [DirectoryEntry] {
        var rows: [DirectoryEntry] = []
        // Iterative traversal also avoids stack overflow for deeply expanded trees.
        var pending = roots.reversed().map { (entry: $0, depth: 0, rootID: $0.path) }
        while let item = pending.popLast() {
            try token.checkCancellation()
            let entry = item.entry
            let size = sizes[entry.path] ?? entry.size
            rows.append(DirectoryEntry(id: item.rootID + "::" + entry.path, name: entry.name,
                path: entry.path, size: size, sizeText: size == entry.size && item.depth > 0
                    ? entry.sizeText : sizes[entry.path].map(CleanMacFormat.bytes) ?? entry.sizeText,
                depth: item.depth, isHidden: entry.isHidden))
            if rows.count.isMultiple(of: 16_384) { progress("可见目录", rows.count) }
            guard expanded.contains(entry.path), let descendants = children[entry.path] else { continue }
            for child in descendants.reversed() where child.isDirectory {
                try token.checkCancellation()
                pending.append((entry: child, depth: item.depth + 1, rootID: item.rootID))
            }
        }
        return rows
    }
}
