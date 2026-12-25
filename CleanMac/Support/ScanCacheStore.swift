import Foundation

/// Keep scan snapshots in Application Support: they survive restarts and have
/// no expiry. Refreshing is the only operation that replaces these records.
nonisolated struct PersistedScanCache: Codable, Sendable {
    var version = 1
    var savedAt = Date()
    var result: ScanResult?
    var directoryChildren: [String: [DirectoryEntry]]
    var directorySizes: [String: Int64]
    var directoryWarnings: [String: String]
    var libraryItems: [DiskItem]
    var librarySource: String?
    var expandedDirectories: Set<String>
    var libraryResults: [String: [DiskItem]]? = nil
    var libraryDiagnostics: [String: LibraryScanDiagnostics]? = nil
    var generation: UUID? = nil

    var patchGeneration: String {
        generation?.uuidString ?? "legacy-\(savedAt.timeIntervalSinceReferenceDate.bitPattern)"
    }
}

/// A directory commit replaces just its subtree and the cached ancestors it
/// affected. Patches belong to one base generation and can be replayed by CLI.
nonisolated struct DirectoryCachePatch: Codable, Sendable {
    var savedAt = Date()
    var removedDirectories: [String] = []
    var removedSizes: [String] = []
    var removedWarnings: [String] = []
    var children: [String: [DirectoryEntry]] = [:]
    var sizes: [String: Int64] = [:]
    var warnings: [String: String] = [:]
    var expandedRoot: String? = nil
    var result: ScanResult? = nil

    mutating func findRemovals(under paths: [String], children: [String: [DirectoryEntry]], sizes: [String: Int64],
                               warnings: [String: String], token: ScanToken?, progress: (Int) -> Void) throws {
        let removed = Set(paths)
        let singleRoot = removed.count == 1 ? removed.first : nil
        func contains(_ path: String) -> Bool {
            if let singleRoot { return singleRoot == "/" || path == singleRoot || path.hasPrefix(singleRoot + "/") }
            var cursor: String? = path
            while let current = cursor {
                if removed.contains(current) { return true }
                cursor = Self.parentPath(of: current)
            }
            return false
        }
        for (offset, path) in children.keys.enumerated() {
            try token?.checkCancellation()
            if contains(path), self.children[path] == nil { removedDirectories.append(path) }
            if (offset + 1).isMultiple(of: 16_384) { progress(offset + 1) }
        }
        for path in sizes.keys {
            try token?.checkCancellation()
            if contains(path), self.sizes[path] == nil { removedSizes.append(path) }
        }
        for path in warnings.keys {
            try token?.checkCancellation()
            if contains(path), self.warnings[path] == nil { removedWarnings.append(path) }
        }
    }

    func apply(children oldChildren: inout [String: [DirectoryEntry]], sizes oldSizes: inout [String: Int64],
               warnings oldWarnings: inout [String: String], token: ScanToken? = nil) throws {
        for path in removedDirectories { try token?.checkCancellation(); oldChildren.removeValue(forKey: path) }
        for path in removedSizes { try token?.checkCancellation(); oldSizes.removeValue(forKey: path) }
        for path in removedWarnings { try token?.checkCancellation(); oldWarnings.removeValue(forKey: path) }
        for (path, entries) in children {
            try token?.checkCancellation()
            oldChildren[path] = entries
        }
        for (path, size) in sizes {
            try token?.checkCancellation()
            oldSizes[path] = size
        }
        for (path, warning) in warnings {
            try token?.checkCancellation()
            oldWarnings[path] = warning
        }
    }

    static func parentPath(of path: String) -> String? {
        guard path != "/", let slash = path.lastIndex(of: "/") else { return nil }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }
}

private nonisolated struct LibraryCacheFile: Codable {
    var source: String?
    var results: [String: [DiskItem]]
    var diagnostics: [String: LibraryScanDiagnostics]
}

actor ScanCacheStore {
    private struct GenerationChanged: Error {}
    private let url: URL
    private var patchGeneration: String?
    private var nextPatch = 0
    private let patchLimit = 32

    init(url: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CleanMac/scan-cache.plist")) {
        self.url = url
    }

    func load() throws -> PersistedScanCache? {
        for _ in 0..<3 {
            do { return try loadGeneration() }
            catch is GenerationChanged { continue }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileReadNoSuchFile.rawValue {
                continue
            }
        }
        throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "扫描缓存正在更新，请重试。"])
    }

    private func loadGeneration() throws -> PersistedScanCache? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let resolved = url.resolvingSymlinksInPath().path
        let baseIdentity = CleanupFileIdentity.capture(at: resolved)
        var cache = try decode(PersistedScanCache.self, at: url)
        guard cache.version == 1 else {
            throw CocoaError(.coderReadCorrupt)
        }
        let directory = patchDirectory(for: cache.patchGeneration)
        let patches = try patchURLs(in: directory)
        for path in patches {
            let patch = try decode(DirectoryCachePatch.self, at: path)
            try patch.apply(children: &cache.directoryChildren, sizes: &cache.directorySizes, warnings: &cache.directoryWarnings)
            if let root = patch.expandedRoot { cache.expandedDirectories.insert(root) }
            if let result = patch.result { cache.result = result }
            cache.savedAt = patch.savedAt
        }
        // The old patch directory may have been removed after an atomic
        // replacement of the base by a separate CleanMac process.
        guard baseIdentity == CleanupFileIdentity.capture(at: resolved) else { throw GenerationChanged() }
        patchGeneration = directory.lastPathComponent
        nextPatch = patches.count
        if FileManager.default.fileExists(atPath: libraryURL.path) {
            let library = try decode(LibraryCacheFile.self, at: libraryURL)
            cache.librarySource = library.source
            cache.libraryResults = library.results
            cache.libraryItems = library.source.flatMap { library.results[$0] } ?? []
            cache.libraryDiagnostics = library.diagnostics
        }
        return cache
    }

    func save(_ snapshot: PersistedScanCache) throws {
        var cache = snapshot
        cache.generation = UUID()
        let previous = patchGeneration
        try write(cache, to: url)
        patchGeneration = cache.patchGeneration
        nextPatch = 0
        if let previous { try? FileManager.default.removeItem(at: patchDirectory(for: previous)) }
    }

    func save(_ patch: DirectoryCachePatch, compacting snapshot: PersistedScanCache) throws {
        if patchGeneration == nil, try load() == nil {
            let baseline = PersistedScanCache(result: nil, directoryChildren: [:], directorySizes: [:],
                directoryWarnings: [:], libraryItems: [], librarySource: nil, expandedDirectories: [])
            try save(baseline)
        }
        guard let generation = patchGeneration else { throw CocoaError(.fileWriteUnknown) }
        if nextPatch >= patchLimit {
            try save(snapshot)
            return
        }
        let directory = patchDirectory(for: generation)
        try write(patch, to: directory.appendingPathComponent(String(format: "%08d.plist", nextPatch)))
        nextPatch += 1
    }

    func saveLibraries(source: String, results: [String: [DiskItem]],
                       diagnostics: [String: LibraryScanDiagnostics]) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            let baseline = PersistedScanCache(result: nil, directoryChildren: [:], directorySizes: [:],
                directoryWarnings: [:], libraryItems: [], librarySource: nil, expandedDirectories: [])
            try save(baseline)
        }
        try write(LibraryCacheFile(source: source, results: results, diagnostics: diagnostics), to: libraryURL)
    }

    private var libraryURL: URL { url.appendingPathExtension("libraries") }

    private func patchDirectory(for generation: String) -> URL {
        url.appendingPathExtension("updates").appendingPathComponent(generation, isDirectory: true)
    }

    private func patchURLs(in directory: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "plist" && Int($0.deletingPathExtension().lastPathComponent) != nil }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func decode<T: Decodable>(_ type: T.Type, at url: URL) throws -> T {
        try PropertyListDecoder().decode(type, from: Data(contentsOf: url))
    }

    private func write<T: Encodable>(_ value: T, to destination: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(value)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Atomic replacement leaves the previous snapshot intact if writing fails.
        try data.write(to: destination, options: .atomic)
    }
}
