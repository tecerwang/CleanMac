import SwiftUI

/// 应用内导航路由（纯 UI 层概念，模型层不感知）。
nonisolated enum ScanSection: String, CaseIterable, Identifiable, Sendable {
    case overview = "总览"
    case space = "空间浏览"
    case cleanup = "智能清理"
    case uninstaller = "应用管理"
    case reports = "报告"

    var id: Self { self }

    var icon: String {
        switch self {
        case .overview: "gauge.with.dots.needle.33percent"
        case .space: "internaldrive"
        case .cleanup: "sparkles"
        case .uninstaller: "square.grid.2x2"
        case .reports: "doc.text.magnifyingglass"
        }
    }
}

nonisolated enum SpacePage: Hashable, Sendable {
    case volumes, files, folders, residues, libraries, directory(String)
}

private struct FindInWindowKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var cleanMacFind: (() -> Void)? {
        get { self[FindInWindowKey.self] }
        set { self[FindInWindowKey.self] = newValue }
    }
}

struct CleanMacCommands: Commands {
    @FocusedValue(\.cleanMacFind) private var find

    var body: some Commands {
        CommandGroup(after: .textEditing) {
            Button("查找…") { find?() }
                .keyboardShortcut("f")
                .disabled(find == nil)
        }
    }
}

/// SF Symbol 图标映射（UI 层职责，避免模型层依赖 SwiftUI）。
nonisolated extension LibrarySource {
    var icon: String {
        switch self {
        case .npm: return "shippingbox"
        case .python: return "terminal"
        case .homebrew: return "mug"
        case .cocoapods: return "cylinder.split.1x2"
        case .rubyGems: return "diamond"
        case .cargo: return "hammer"
        case .go: return "arrow.triangle.2.circlepath"
        case .maven: return "building.columns"
        case .gradle: return "gearshape.2"
        case .nuget: return "shippingbox.fill"
        case .composer: return "music.note.list"
        case .dart: return "circle.hexagongrid"
        case .swiftPM: return "swift"
        case .carthage: return "shippingbox.and.arrow.backward"
        case .conan: return "cube.transparent"
        case .vcpkg: return "wrench.and.screwdriver"
        case .bazel: return "scope"
        }
    }
}
