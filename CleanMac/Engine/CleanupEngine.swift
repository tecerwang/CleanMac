import Foundation

/// 删除引擎：把选中的项目移入废纸篓（可恢复）或永久删除（仅废纸篓内容）。
/// 所有删除入口都经过受保护路径校验，避免误伤系统目录。
nonisolated struct CleanupEngine {
    private let fileManager = FileManager.default
    private let home: String

    init(home: String = FileManager.default.homeDirectoryForCurrentUser.path) {
        self.home = URL(fileURLWithPath: home).standardizedFileURL.path
    }

    /// 判断路径是否属于系统保护目录（拒绝删除）。
    static func isProtectedPath(_ path: String, home: String) -> Bool {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path.lowercased()
        let home = home.lowercased()
        if normalized == "/" || normalized == home || normalized == "/users" || normalized == "/applications"
            || normalized == home + "/library" || normalized == home + "/.trash" {
            return true
        }
        let protectedRoots = ["/system", "/library", "/usr", "/bin", "/sbin", "/etc", "/var", "/private", "/opt", "/volumes"]
        for root in protectedRoots where normalized == root || normalized.hasPrefix(root + "/") {
            return true
        }
        return false
    }

    /// Returns parents that would also move an explicitly listed child.
    static func overlappingParents(_ paths: Set<String>) -> Set<String> {
        var parents = Set<String>()
        for path in paths {
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty && parent != "/" {
                if paths.contains(parent) { parents.insert(parent) }
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        return parents
    }

    func perform(_ plan: CleanupPlan, progress: @escaping @Sendable (Int, Int, String) -> Void = { _, _, _ in }) async -> CleanupReport {
        let overlapping = Self.overlappingParents(Set(plan.targets.map(\.path)))
        let isUninstall: Bool
        if case .uninstall = plan.operation { isUninstall = true } else { isUninstall = false }
        let exclusions: [String: String]
        if case .appCaches = plan.operation {
            exclusions = AppCacheScanner(home: URL(fileURLWithPath: home)).exclusions(for: plan.targets)
        } else {
            exclusions = [:]
        }

        var seen = Set<String>()
        var outcomes: [CleanupOutcome] = []
        for (index, target) in plan.targets.enumerated() {
            let outcome: CleanupOutcome
            if isUninstall && index > 0 && outcomes.first?.status != .succeeded {
                outcome = CleanupOutcome(target: target, status: .skipped, detail: "应用未移入废纸篓，已保留关联数据。")
            } else if !seen.insert(target.path).inserted || overlapping.contains(target.path) {
                outcome = CleanupOutcome(target: target, status: .skipped, detail: "复核清单存在重复或包含关系，请重新选择。")
            } else if let reason = exclusions[target.path] {
                outcome = CleanupOutcome(target: target, status: .skipped, detail: reason)
            } else if case .appCaches = plan.operation, let reason = await AppCacheScanner.changeSinceScan(target) {
                outcome = CleanupOutcome(target: target, status: .skipped, detail: reason)
            } else {
                outcome = perform(target, operation: plan.operation, requiresApp: isUninstall && index == 0)
            }
            outcomes.append(outcome)
            progress(outcomes.count, plan.targets.count, target.path)
        }
        return CleanupReport(operation: plan.operation, outcomes: outcomes)
    }

    private func perform(_ target: CleanupTarget, operation: CleanupOperation, requiresApp: Bool) -> CleanupOutcome {
        if let reason = validationFailure(target, operation: operation, requiresApp: requiresApp) {
            return CleanupOutcome(target: target, status: .skipped, detail: reason)
        }
        let url = URL(fileURLWithPath: target.path)
        do {
            if operation.isPermanent {
                try fileManager.removeItem(at: url)
                return CleanupOutcome(target: target, status: .succeeded)
            }
            var trashURL: NSURL?
            try fileManager.trashItem(at: url, resultingItemURL: &trashURL)
            return CleanupOutcome(target: target, status: .succeeded, trashPath: trashURL?.path)
        } catch {
            return CleanupOutcome(target: target, status: .failed, detail: error.localizedDescription)
        }
    }

    private func validationFailure(_ target: CleanupTarget, operation: CleanupOperation, requiresApp: Bool) -> String? {
        let path = target.path
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              URL(fileURLWithPath: path).standardizedFileURL.path == path else {
            return "路径格式无效。"
        }
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent()
        guard parent.resolvingSymlinksInPath().standardizedFileURL.path == parent.path else {
            return "父路径经过符号链接，已保留此项。"
        }
        let trash = home + "/.Trash"
        if operation.isPermanent {
            guard parent.path == trash,
                  let trashIdentity = CleanupFileIdentity.capture(at: trash), !trashIdentity.isSymbolicLink else {
                return "仅可永久删除个人废纸篓的直接项目。"
            }
        } else {
            guard !Self.isProtectedPath(path, home: home), !path.lowercased().hasPrefix(trash.lowercased() + "/"),
                  !Self.isProtectedPath(url.resolvingSymlinksInPath().standardizedFileURL.path, home: home) else {
                return "路径受保护，已保留此项。"
            }
        }
        guard let expected = target.identity else { return "此扫描记录没有文件标识，请刷新后重试。" }
        if requiresApp, url.pathExtension.lowercased() != "app" || !expected.isDirectory {
            return "卸载清单的第一项必须是应用。"
        }
        guard operation.isPermanent || !expected.isSymbolicLink else { return "此路径是符号链接，已保留此项。" }
        guard let current = CleanupFileIdentity.capture(at: path), current == expected else {
            return "路径已消失或其对象与扫描时不同，请刷新后重试。"
        }
        return nil
    }
}
