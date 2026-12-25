import Foundation
import Darwin

/// 磁盘卷信息：总量 / 已用 / 可用。
nonisolated struct VolumeScanner {
    private let fileManager = FileManager.default

    func volumes() -> [VolumeInfo] {
        let keys: [URLResourceKey] = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeNameKey]
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        let mounted = fileManager.mountedVolumeURLs(includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]) ?? []
        var result: [VolumeInfo] = []
        var seen = Set<dev_t>()
        for url in [root] + mounted {
            let path = url.standardizedFileURL.path
            if path.hasPrefix("/System/Volumes/") { continue }
            var metadata = stat()
            guard path.withCString({ fstatat(AT_FDCWD, $0, &metadata, 0) }) == 0,
                  !seen.contains(metadata.st_dev),
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  let total = values.volumeTotalCapacity, total > 0,
                  let free = values.volumeAvailableCapacity else { continue }
            seen.insert(metadata.st_dev)
            let available = Int64(max(0, min(total, free)))
            let used = Int64(total) - available
            let name = values.volumeName ?? (path == "/" ? fileManager.displayName(atPath: path) : url.lastPathComponent)
            result.append(VolumeInfo(id: path, name: name, path: path, total: Int64(total), used: used, free: available))
        }
        return result.sorted { $0.path < $1.path }
    }
}
