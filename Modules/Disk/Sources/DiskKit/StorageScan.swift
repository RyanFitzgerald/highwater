import Foundation

public struct StorageItem: Sendable, Identifiable, Equatable {
    public let path: String
    public let bytes: Int64
    public let folder: Bool
    public var id: String { path }
}

public struct StorageDirectory: Sendable {
    public let bytes: Int64
    public let items: [StorageItem]
}

public struct StorageProgress: Sendable {
    public fileprivate(set) var files = 0
    public fileprivate(set) var folders = 0
    public fileprivate(set) var bytes: Int64 = 0
    public fileprivate(set) var skipped = 0
    public fileprivate(set) var path = ""
    public fileprivate(set) var categories = [StorageCategory: Int64]()
}

/// A single in-memory observation. Category contributions are disjoint. The folder
/// tree instead includes everything under each folder, regardless of category.
public struct StorageReport: Sendable {
    public let root: String
    public let completed: Date
    public let totals: StorageProgress
    public let sources: [StorageCategory: [StorageItem]]
    public let largestFiles: [StorageItem]
    public let children: [String: StorageDirectory]
    public let skippedPaths: [String]
    public let linkLimitReached: Bool

    /// Call on a background task. This never opens file contents or starts a watch.
    public static func scan(_ url: URL, progress: @escaping @Sendable (StorageProgress) -> Void = { _ in }) throws -> Self {
        try Task.checkCancellation()
        let location = try Location(path: url.path)
        let scan = StorageScan(root: location, progress: progress)
        return try scan.run()
    }
}

private struct Largest {
    let limit: Int
    var rows = [StorageItem]()

    mutating func add(_ bytes: Int64, folder: Bool, path: @autoclosure () -> String) {
        guard bytes > 0, rows.count < limit || bytes >= rows[limit - 1].bytes else { return }
        let key = path()
        let at = rows.firstIndex { bytes > $0.bytes || (bytes == $0.bytes && key < $0.path) } ?? rows.count
        guard at < limit else { return }
        if rows.count == limit { rows.removeLast() }
        rows.insert(StorageItem(path: key, bytes: bytes, folder: folder), at: at)
    }
}

private final class StorageScan {
    let root: Location
    let progress: @Sendable (StorageProgress) -> Void
    private let home = FileManager.default.homeDirectoryForCurrentUser.path
    private var totals = StorageProgress()
    private var sources = [StorageCategory: Largest]()
    private var files = Largest(limit: 100)
    private var tree = [String: StorageDirectory]()
    private var treeThreshold: Int64 = 16 << 20
    private var volume: dev_t = 0
    private var links = Set<ino_t>()
    private var linkLimitReached = false
    private var skippedPaths = [String]()
    private var nextProgress = 0.0
    private var visited = 0

    init(root: Location, progress: @escaping @Sendable (StorageProgress) -> Void) {
        self.root = root
        self.progress = progress
    }

    func run() throws -> StorageReport {
        // The FSEvents device in Location can differ from the unified stat device.
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_ino == root.inode else { throw DiskError.changed }
        volume = info.st_dev
        let directory = try openDirectory(AT_FDCWD, root.path, inode: root.inode)
        _ = try visit(directory, path: root.path, depth: 0, inherited: .other, boundary: true)
        try Task.checkCancellation()
        return StorageReport(root: root.path, completed: Date(), totals: totals, sources: sources.mapValues(\.rows),
                             largestFiles: files.rows, children: tree, skippedPaths: skippedPaths,
                             linkLimitReached: linkLimitReached)
    }

    private func openDirectory(_ parent: Int32, _ name: String, inode: ino_t) throws -> DirectoryStream {
        let fd = openat(parent, name, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw DiskError.access }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == volume,
              info.st_flags & UInt32(SF_DATALESS) == 0 else {
            close(fd)
            throw DiskError.changed
        }
        // Bulk reads of a firmlink can return the system stub's inode. Check the
        // visible directory instead. Never traverse a replacement symbolic link.
        if info.st_ino != inode {
            var visible = stat()
            guard parent != AT_FDCWD, root.device != volume,
                  fstatat(parent, name, &visible, AT_SYMLINK_NOFOLLOW) == 0,
                  visible.st_dev == volume, visible.st_ino == info.st_ino else {
                close(fd)
                throw DiskError.changed
            }
        }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            close(fd)
            throw DiskError.changed
        }
        return try DirectoryStream(fd, countLinks: true)
    }

    private func skip(_ path: String) {
        totals.skipped += 1
        if skippedPaths.count < 8 { skippedPaths.append(path) }
    }

    // Firmlinks already expose the Data volume under /. Walking the raw mount
    // would count the same files twice. Do not trigger automounts.
    private static let excluded: Set<String> = [
        "/System/Volumes", "/Volumes", "/Network", "/net", "/home", "/dev", "/.vol"
    ]

    private func visit(_ stream: DirectoryStream, path: String, depth: Int, inherited: StorageCategory,
                       boundary: Bool) throws -> (bytes: Int64, contribution: Int64) {
        try Task.checkCancellation()
        totals.folders += 1
        let category = StorageCategory.classify(directory: path, home: home, parent: inherited)
        let newSource = boundary || category != inherited
        let splitChildren = depth == 0 || path == home || path == "/Users" || path == "/Library"
            || path == home + "/Library" || path.hasSuffix("/Applications")
            || path.hasSuffix("/Library/Caches") || path.hasSuffix("/Library/Application Support")
            || path.hasSuffix("/Library/Containers") || path.hasSuffix("/Library/Group Containers")
            || (category != inherited && [.downloads, .media, .documents, .cloud, .xcode].contains(category))
            || (category == .other && parentPath(path) == home)
        var children = Largest(limit: 30)
        var bytes: Int64 = 0
        var contribution: Int64 = 0
        while true {
            visited += 1
            if visited % 512 == 1 {
                try Task.checkCancellation()
                let now = uptime()
                if now >= nextProgress {
                    totals.path = path
                    progress(totals)
                    nextProgress = now + 0.5
                }
            }
            let next: BulkListing.Result
            do { next = try stream.next() }
            catch {
                if depth == 0 { throw error }
                skip(path)
                break
            }
            if case .end = next { break }
            guard case let .entry(name, info) = next else { continue }
            guard info.st_dev == volume, info.st_flags & UInt32(SF_DATALESS) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                let child = joined(path, name)
                guard !Self.excluded.contains(child) else { continue }
                guard depth < 80 else { skip(child); continue }
                let sub: DirectoryStream
                do { sub = try openDirectory(stream.descriptor, name, inode: info.st_ino) }
                catch { skip(child); continue }
                let result = try visit(sub, path: child, depth: depth + 1, inherited: category,
                                       boundary: splitChildren)
                bytes = try adding(bytes, result.bytes)
                contribution = try adding(contribution, result.contribution)
                children.add(result.bytes, folder: true, path: child)
            case S_IFREG:
                if info.st_nlink > 1 {
                    let key = info.st_ino
                    if links.contains(key) { continue }
                    if links.count < 250_000 { links.insert(key) }
                    else { linkLimitReached = true }
                }
                let size = try allocated(info)
                totals.files += 1
                totals.bytes = try adding(totals.bytes, size)
                totals.categories[category, default: 0] += size
                contribution += size
                bytes += size
                children.add(size, folder: false, path: joined(path, name))
                files.add(size, folder: false, path: joined(path, name))
            default: continue
            }
        }
        // Retain the largest children of substantial directories, never a full file index.
        if !children.rows.isEmpty && (depth < 2 || bytes >= treeThreshold) {
            tree[path] = StorageDirectory(bytes: bytes, items: children.rows)
            if tree.count > 4_096 {
                // Prefer large subtrees even if they occur late in the scan.
                let ranked = tree.sorted { $0.value.bytes > $1.value.bytes }
                treeThreshold = max(treeThreshold, ranked[3_071].value.bytes)
                for entry in ranked.dropFirst(3_072) where entry.key != root.path {
                    tree.removeValue(forKey: entry.key)
                }
            }
        }
        if newSource && contribution > 0 {
            sources[category, default: Largest(limit: 50)].add(contribution, folder: true, path: path)
        }
        return (bytes, newSource ? 0 : contribution)
    }
}
