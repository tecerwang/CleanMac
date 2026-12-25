import Foundation
import Darwin

private struct CLIUsageError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
private struct PageComplete: Error {}

private struct PageSource: Codable, Equatable {
    let device: Int32
    let inode: UInt64
    let size: UInt64
    let modified: Int
    let modifiedNanos: Int
    let changed: Int
    let changedNanos: Int

    init(_ handle: FileHandle) throws {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_size >= 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw OverviewError.invalid("无法读取概述记录的文件标识。")
        }
        device = info.st_dev
        inode = info.st_ino
        size = UInt64(info.st_size)
        modified = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }
}

private struct PageCursor: Codable {
    let overviewID: String
    let findings: Bool
    let prefix: String?
    let disposition: String?
    let source: PageSource
    let byteOffset: UInt64
    let recordOffset: Int
}

private struct PageRecordHeader: Decodable {
    let path: String
    let cachedBytes: Int64
    let isDirectory: Bool
    let disposition: String?
}

@main
struct CleanMacCLI {
    static let version = "1.0.0"
    static let commands = ["capabilities", "inspect", "entries", "analyze", "findings", "scan", "export"]

    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--help"] || arguments == ["help"] || arguments.last == "--help" {
            print("""
            cleanmac \(version) — local disk-analysis automation (no deletion commands)
            capabilities
            inspect  --overview PATH
            entries  --overview PATH [--path-prefix PATH] [--limit 100] [--offset 0 | --cursor TOKEN]
            analyze  --overview PATH
            findings --overview PATH [--disposition retain|unknown|review] [--path-prefix PATH] [--limit 100] [--offset 0 | --cursor TOKEN]
            scan     (--path PATH | --all) [--lifetime temporary|persistent] [--output-root PATH] [--resources PATH]
            export   [--cache PATH] [--path PATH] [--lifetime temporary|persistent] [--output-root PATH] [--resources PATH]
            stdout: one JSON envelope; stderr: JSONL progress. SIGINT/SIGTERM: cooperative cancellation.
            """)
            return
        }
        if arguments == ["--version"] { print(version); return }
        let token = ScanToken()
        signal(SIGPIPE, SIG_IGN)
        let signals = [SIGINT, SIGTERM].map { number -> DispatchSourceSignal in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInitiated))
            source.setEventHandler { token.cancel() }
            source.resume()
            return source
        }
        var status: Int32 = 0
        do {
            let data = try await run(arguments, token: token)
            try emit(["schemaVersion": 1, "ok": true, "data": data])
        } catch {
            let cancelled = error is CancellationError || token.isCancelled
            status = cancelled ? 130 : (error is CLIUsageError ? 2 : 1)
            try? emit(["schemaVersion": 1, "ok": false,
                "error": ["code": cancelled ? "cancelled" : (status == 2 ? "usage" : "operation_failed"),
                          "message": cancelled ? "已取消；旧缓存和已完成结果保留。" : error.localizedDescription]])
        }
        withExtendedLifetime(signals) {}
        if status != 0 { exit(status) }
    }

    static func run(_ arguments: [String], token: ScanToken) async throws -> [String: Any] {
        guard let command = arguments.first, commands.contains(command) else { throw CLIUsageError(message: "需要有效命令；运行 cleanmac --help。") }
        let allowed: Set<String>
        switch command {
        case "capabilities": allowed = []
        case "inspect", "analyze": allowed = ["overview"]
        case "entries": allowed = ["overview", "path-prefix", "limit", "offset", "cursor"]
        case "findings": allowed = ["overview", "path-prefix", "limit", "offset", "cursor", "disposition"]
        case "scan": allowed = ["path", "all", "lifetime", "output-root", "resources"]
        default: allowed = ["cache", "path", "lifetime", "output-root", "resources"]
        }
        let options = try parse(Array(arguments.dropFirst()), allowed: allowed)
        try token.checkCancellation()
        switch command {
        case "capabilities":
            return ["version": version, "commands": commands, "destructiveCommands": [String](),
                "writesGUICache": false, "stdout": "json-envelope", "progress": "stderr-jsonl",
                "executable": AgentCLIResources.executableURL?.path as Any? ?? NSNull(),
                "cliDocumentation": AgentCLIResources.resource("CLI.md")?.path as Any? ?? NSNull()]
        case "inspect":
            return try describe(open(options))
        case "entries", "findings":
            let directory = try overviewDirectory(options)
            return try page(directory, findings: command == "findings", options: options, token: token)
        case "analyze":
            let artifact = try open(options)
            let analyzed = try OverviewReportEngine().analyze(artifact, token: token) { phase in progress(phase) }
            var description = try describe(analyzed)
            description["analysis"] = try object(analyzed.analysis!)
            return description
        case "scan", "export":
            let lifetime: OverviewLifetime
            switch options["lifetime"] ?? "temporary" {
            case "temporary": lifetime = .temporary
            case "persistent": lifetime = .persistent
            default: throw CLIUsageError(message: "--lifetime 必须为 temporary 或 persistent。")
            }
            let output = try options["output-root"].map { try absoluteURL($0) }
            let resources = try options["resources"].map { try absoluteURL($0) }
            let skill = resources?.appendingPathComponent("SKILL.md") ?? AgentCLIResources.resource("SKILL.md")
            let documentation = resources?.appendingPathComponent("CLI.md") ?? AgentCLIResources.resource("CLI.md")
            // Validate before doing a potentially expensive scan/cache decode.
            guard let skill, let documentation,
                  FileManager.default.fileExists(atPath: skill.path), FileManager.default.fileExists(atPath: documentation.path) else {
                throw CLIUsageError(message: "缺少 CLI.md/SKILL.md；请使用完整 Release 或 --resources。")
            }
            let cache: PersistedScanCache
            let refresh: DiskRefreshCompletion
            if command == "scan" {
                guard (options["path"] != nil) != (options["all"] != nil) else {
                    throw CLIUsageError(message: "scan 必须且只能指定 --path 或 --all。")
                }
                if let path = options["path"] {
                    let root = URL(fileURLWithPath: try OverviewReportEngine.location(absoluteURL(path)), isDirectory: true)
                    var isDirectory: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                        throw CLIUsageError(message: "--path 必须为现有目录。")
                    }
                    try OverviewReportEngine.validateOutput(OverviewReportEngine.outputRoot(lifetime: lifetime, destinationRoot: output),
                        against: [root.path])
                    let result = await DirectoryScanner().scanDirectory(at: root, token: token, retainTree: true) { update in
                        progress(update.phase, count: update.scannedEntries)
                    }
                    try token.checkCancellation()
                    if result.cancelled { throw CancellationError() }
                    guard result.rootWasRead != false else { throw OverviewError.invalid("无法读取扫描目录。请检查目录是否可访问。") }
                    var warnings = result.warningsByPath ?? [:]
                    let excludedMounts = result.excludedMountCount ?? 0
                    if result.unreadableCount > 0 || excludedMounts > 0 {
                        warnings[root.path] = "有 \(result.unreadableCount) 项无法读取，跳过 \(excludedMounts) 个其他卷目录。"
                    }
                    cache = snapshot(children: result.childrenByPath, sizes: result.sizesByPath, warnings: warnings)
                    refresh = DiskRefreshCompletion(refreshedRoot: root.path)
                } else {
                    let existingRoots = DiskScanner.configuredRootPaths.filter { FileManager.default.fileExists(atPath: $0) }
                    try OverviewReportEngine.validateOutput(OverviewReportEngine.outputRoot(lifetime: lifetime, destinationRoot: output),
                        against: existingRoots)
                    let result = await DiskScanner().scan(token: token) { update in progress(update.phase, count: update.scannedEntries) }
                    try token.checkCancellation()
                    guard !result.cancelled, result.directorySnapshot != nil else { throw CancellationError() }
                    let previous = PreparedScanPublication(summary: nil, children: [:], sizes: [:], warnings: [:], expanded: [], rows: [])
                    let prepared = try ScanPublicationPreparer.fullScan(result, previous: previous, roots: [], token: token)
                    cache = snapshot(children: prepared.children, sizes: prepared.sizes, warnings: prepared.warnings, result: prepared.summary)
                    refresh = DiskRefreshCompletion(refreshedRoot: nil)
                }
            } else {
                let cacheURL = try options["cache"].map { try absoluteURL($0) }
                    ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CleanMac/scan-cache.plist")
                progress("读取已有扫描缓存（只读）")
                guard let loaded = try await ScanCacheStore(url: cacheURL).load() else { throw OverviewError.invalid("扫描缓存不存在。") }
                try token.checkCancellation()
                refresh = DiskRefreshCompletion(refreshedRoot: try options["path"].map { try absoluteURL($0).path }, finishedAt: loaded.savedAt)
                cache = try AgentAnalysisHandoffBuilder.scopedCache(loaded, refresh: refresh, token: token)
                guard !cache.directoryChildren.isEmpty else { throw OverviewError.invalid("所选范围没有缓存记录；不会自动重新扫描。") }
            }
            let artifact = try OverviewReportEngine().generate(cache: cache, lifetime: lifetime, destinationRoot: output,
                skillURL: skill, cliDocumentationURL: documentation, cliExecutableURL: AgentCLIResources.executableURL,
                refresh: refresh, token: token) { phase in progress(phase) }
            return try describe(artifact)
        default: throw CLIUsageError(message: "未知命令。")
        }
    }

    static func parse(_ arguments: [String], allowed: Set<String>) throws -> [String: String] {
        var values: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            guard argument.hasPrefix("--") else { throw CLIUsageError(message: "不接受位置参数：\(argument)") }
            let key = String(argument.dropFirst(2))
            guard allowed.contains(key), values[key] == nil else { throw CLIUsageError(message: "未知或重复参数：\(argument)") }
            if key == "all" { values[key] = "true"; index += 1; continue }
            guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") else { throw CLIUsageError(message: "\(argument) 缺少值。") }
            values[key] = arguments[index + 1]
            index += 2
        }
        return values
    }

    static func absoluteURL(_ path: String) throws -> URL {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw CLIUsageError(message: "路径必须为不含 NUL 的绝对路径。") }
        var components: [Substring] = []
        for component in path.split(separator: "/") {
            if component == "." { continue }
            if component == ".." { _ = components.popLast() }
            else { components.append(component) }
        }
        // Do not rewrite filesystem aliases differently before/after creation.
        return URL(fileURLWithPath: "/" + components.joined(separator: "/"), isDirectory: true)
    }

    static func open(_ options: [String: String]) throws -> OverviewArtifact {
        try OverviewReportEngine().open(overviewDirectory(options))
    }

    static func overviewDirectory(_ options: [String: String]) throws -> URL {
        guard let path = options["overview"] else { throw CLIUsageError(message: "缺少 --overview。") }
        return try absoluteURL(path)
    }

    static func snapshot(children: [String: [DirectoryEntry]], sizes: [String: Int64], warnings: [String: String], result: ScanResult? = nil) -> PersistedScanCache {
        PersistedScanCache(result: result, directoryChildren: children, directorySizes: sizes,
            directoryWarnings: warnings, libraryItems: [], librarySource: nil, expandedDirectories: [])
    }

    static func describe(_ artifact: OverviewArtifact) throws -> [String: Any] {
        let manifest = artifact.manifest
        let directory = AgentAnalysisHandoffBuilder.directoryPath(artifact.directory)
        let documentation = directory + "/CLI.md"
        return ["overviewID": artifact.id, "directory": directory,
            "createdAt": manifest.createdAt.ISO8601Format(), "cacheSavedAt": manifest.cacheSavedAt?.ISO8601Format() as Any? ?? NSNull(),
            "roots": manifest.roots, "recordCount": manifest.recordCount, "warnings": manifest.warnings,
            "applicationCount": manifest.applications.count, "serviceCount": manifest.services.count,
            "openFileCount": manifest.runtime.openFiles.count, "runtimeQuerySucceeded": manifest.runtime.querySucceeded,
            "entries": directory + "/entries.jsonl",
            "cliDocumentation": FileManager.default.fileExists(atPath: documentation) ? documentation as Any : NSNull(),
            "agentPrompt": FileManager.default.fileExists(atPath: directory + "/agent-prompt.txt")
                ? (directory + "/agent-prompt.txt") as Any : NSNull()]
    }

    static func page(_ directory: URL, findings: Bool, options: [String: String], token: ScanToken) throws -> [String: Any] {
        guard let limit = Int(options["limit"] ?? "100"), (1...10_000).contains(limit),
              let offset = Int(options["offset"] ?? "0"), (0...100_000_000).contains(offset) else {
            throw CLIUsageError(message: "--limit 为 1–10000，--offset 为 0–100000000。")
        }
        guard options["cursor"] == nil || options["offset"] == nil else {
            throw CLIUsageError(message: "--offset 与 --cursor 不能同时使用。")
        }
        let prefix = try options["path-prefix"].map(absoluteURL)
        let disposition = options["disposition"]
        if let disposition, !["retain", "unknown", "review"].contains(disposition) {
            throw CLIUsageError(message: "--disposition 必须为 retain、unknown 或 review。")
        }
        let overview = try OverviewReportEngine.identity(directory)
        let source: URL
        if findings {
            guard let latest = try OverviewReportEngine.latestAnalysis(in: directory, overviewID: overview.id, recordCount: overview.recordCount) else {
                throw OverviewError.invalid("此概述还没有已完成的归属分析。")
            }
            source = latest.findings
        } else {
            source = try OverviewReportEngine.regularFile(directory.appendingPathComponent("entries.jsonl"))
        }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let sourceIdentity = try PageSource(input)
        let decoder = OverviewReportEngine.decoder()
        var byteOffset: UInt64 = 0
        var recordOffset = offset
        if let encoded = options["cursor"] {
            guard encoded.utf8.count <= 8_192, let data = Data(base64Encoded: encoded),
                  let cursor = try? decoder.decode(PageCursor.self, from: data),
                  cursor.overviewID == overview.id, cursor.findings == findings, cursor.prefix == prefix?.path,
                  cursor.disposition == disposition, cursor.source == sourceIdentity, cursor.recordOffset > 0,
                  cursor.recordOffset < Int.max - 10_000, cursor.byteOffset > 0, cursor.byteOffset < sourceIdentity.size else {
                throw CLIUsageError(message: "游标无效、筛选条件不同或记录已变化，请从首页重新查询。")
            }
            try input.seek(toOffset: cursor.byteOffset - 1)
            guard try input.read(upToCount: 1) == Data([0x0a]) else {
                throw CLIUsageError(message: "游标未指向一条完整记录。")
            }
            byteOffset = cursor.byteOffset
            recordOffset = cursor.recordOffset
        }
        let prefixes = prefix.map(OverviewReportEngine.pathSpellings) ?? []
        var items: [Any] = []
        var skipped = 0
        var next: PageCursor?
        do {
            try OverviewReportEngine.readLines(input, startAt: byteOffset) { data, lineOffset in
                try token.checkCancellation()
                let header = try decoder.decode(PageRecordHeader.self, from: data)
                guard header.cachedBytes >= 0, OverviewReportEngine.validPath(header.path),
                      !findings || ["retain", "unknown", "review"].contains(header.disposition ?? "") else {
                    throw OverviewError.invalid("记录路径、大小或处理状态无效。")
                }
                if !prefixes.isEmpty, !prefixes.contains(where: { UsageEvidenceCollector.contains($0, header.path) }) { return }
                if let disposition, disposition != header.disposition { return }
                if skipped < offset { skipped += 1; return }
                if items.count == limit {
                    next = PageCursor(overviewID: overview.id, findings: findings, prefix: prefix?.path, disposition: disposition,
                        source: sourceIdentity, byteOffset: lineOffset, recordOffset: recordOffset + items.count)
                    throw PageComplete()
                }
                if findings { items.append(try object(decoder.decode(OverviewFinding.self, from: data))) }
                else { items.append(try object(decoder.decode(OverviewRecord.self, from: data))) }
            }
        } catch is PageComplete {}
        try token.checkCancellation()
        guard try PageSource(input) == sourceIdentity else { throw OverviewError.invalid("查询期间记录文件已变化，请重试。") }
        let nextCursor = try next.map { try OverviewReportEngine.encoder().encode($0).base64EncodedString() }
        return ["overviewID": overview.id, "items": items, "nextOffset": next?.recordOffset as Any? ?? NSNull(),
            "nextCursor": nextCursor as Any? ?? NSNull()]
    }

    static func object<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: OverviewReportEngine.encoder().encode(value))
    }

    static func emit(_ value: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    static func progress(_ phase: String, count: Int? = nil) {
        var value: [String: Any] = ["event": "progress", "phase": phase]
        if let count { value["scannedEntries"] = count }
        if var data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) {
            data.append(10)
            try? FileHandle.standardError.write(contentsOf: data)
        }
    }
}
