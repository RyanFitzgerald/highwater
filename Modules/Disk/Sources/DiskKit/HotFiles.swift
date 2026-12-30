import Foundation

struct FolderKey: Hashable {
    let id: String
    let path: String
}

private struct Probe {
    let folder: FolderKey
    let file: FileSample
    let since: Double
    let growing: Bool
}

// This cache contains file names only in memory. Probes never alter the index.
final class HotFiles {
    private var top = [FolderKey: [FileSample]]()
    private var activity = [FolderKey]()
    private var probes = [Probe]()
    var active: [FolderKey] { activity }
    var count: Int { probes.count }

    func remove(_ id: String) {
        top = top.filter { $0.key.id != id }
        activity.removeAll { $0.id == id }
        probes.removeAll { $0.folder.id == id }
    }

    func observe(_ scan: Listing, id: String, now: Double) -> [DiskFile] {
        let key = FolderKey(id: id, path: scan.path)
        let previous = top[key] ?? []
        activity.removeAll { $0 == key }
        activity.insert(key, at: 0)
        if activity.count > 64 { top[activity.removeLast()] = nil }
        top[key] = scan.largest
        let old = probes.filter { $0.folder == key }
        probes.removeAll { $0.folder == key }
        let result = scan.largest.map { file in
            let prior = previous.first { $0.inode == file.inode && $0.name == file.name }
            return DiskFile(name: file.name, bytes: file.bytes, deltaBytes: prior.map { file.bytes - $0.bytes })
        }
        // Seed recently modified files too. A writer may have opened a log before the stream began.
        for file in scan.recent + scan.largest where !probes.contains(where: {
            $0.folder == key && $0.file.name == file.name
        }) {
            let prior = old.first { $0.file.inode == file.inode && $0.file.name == file.name }
            let grew = prior.map { file.bytes > $0.file.bytes } ?? result.contains {
                $0.name == file.name && ($0.deltaBytes ?? 0) > 0
            }
            let candidate = Probe(folder: key, file: file, since: grew ? now : prior?.since ?? now,
                                  growing: grew || prior?.growing == true)
            if probes.count == 32, let last = probes.last, !preferred(candidate, last) { continue }
            probes.insert(candidate, at: probes.firstIndex { preferred(candidate, $0) } ?? probes.count)
            if probes.count > 32 { probes.removeLast() }
        }
        return result
    }

    private func preferred(_ lhs: Probe, _ rhs: Probe) -> Bool {
        if lhs.growing != rhs.growing { return lhs.growing }
        if lhs.file.newer(than: rhs.file) { return true }
        if rhs.file.newer(than: lhs.file) { return false }
        return lhs.since > rhs.since
    }

    func check(now: Double, location: (String) -> Location?) -> Set<FolderKey> {
        probes.removeAll { now - $0.since >= 60 }
        var dirty = Set<FolderKey>()
        for probe in probes {
            guard let root = location(probe.folder.id) else { continue }
            let path = joined(joined(root.path, probe.folder.path), probe.file.name)
            var info = stat()
            if fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) != 0 ||
                info.st_dev != root.device || info.st_ino != probe.file.inode ||
                (try? allocated(info)) != probe.file.bytes {
                dirty.insert(probe.folder)
            }
        }
        return dirty
    }
}
