import Darwin
import Foundation

/// A frozen, metadata-only review. A directory name alone is never evidence that
/// all its contents are disposable. Limit moves to flat SwiftPM module output.
public struct BuildReview: Equatable, Sendable {
    public let root: DiskRoot
    public let path: String
    public let bytes: Int64
    public let modified: Date
    private let entries: [String: Stamp]

    private struct Stamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let changed: Int
        let nanos: Int
        let size: Int64

        init(_ path: String, directory: Bool) throws {
            var info = stat()
            guard fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
                  directory || info.st_nlink == 1, info.st_uid == geteuid(),
                  info.st_mode & 0o022 == 0, info.st_flags & UInt32(SF_DATALESS) == 0
            else { throw DiskError.access }
            device = info.st_dev
            inode = info.st_ino
            changed = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
            size = try allocated(info)
        }
    }

    public static func inspect(_ root: DiskRoot) -> [Self] {
        ["arm64-apple-macosx", "x86_64-apple-macosx"].flatMap { architecture in
            ["debug", "release"].compactMap { configuration in
                try? Self(root: root, path: joined(root.path, ".build/\(architecture)/\(configuration)/Modules"))
            }
        }
    }

    private init(root: DiskRoot, path: String) throws {
        guard root.path != "/", root.path.hasPrefix("/"), !root.path.utf8.contains(0),
              root.exclusions.allSatisfy({ exclusion in
                  let component = exclusion.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
                  return !component.isEmpty && component != "package.swift"
                      && component != ".build" && !component.hasPrefix(".build/")
              }),
              try canonical(path) == path, try canonical(root.path) == root.path
        else { throw DiskError.mapping }

        let project = try Stamp(root.path, directory: true)
        var entries = [root.path: project]
        var directory = path
        while directory != root.path {
            guard directory.hasPrefix(root.path + "/") else { throw DiskError.mapping }
            entries[directory] = try Stamp(directory, directory: true)
            directory = parentPath(directory)
        }
        for marker in ["Package.swift", ".build/build.db", ".build/workspace-state.json"] {
            let file = joined(root.path, marker)
            entries[file] = try Stamp(file, directory: false)
        }
        let fd = open(path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw DiskError.access }
        var fs = statfs()
        var info = stat()
        guard fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0,
              fstat(fd, &info) == 0, info.st_ino == entries[path]?.inode,
              let stream = fdopendir(fd) else { close(fd); throw DiskError.access }
        defer { closedir(stream) }

        var total: Int64 = 0
        var latest = info.st_mtimespec.tv_sec
        var modules = Set<String>()
        var names = Set<String>()
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw DiskError.access }
                break
            }
            let length = Int(item.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: item.pointee.d_name, {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }) else { throw DiskError.mapping }
            if name == "." || name == ".." { continue }
            let parts = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
            guard entries.count < 256, parts.count == 2, !parts[0].isEmpty,
                  parts[0].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }),
                  ["swiftmodule", "swiftdoc", "swiftsourceinfo", "abi.json"].contains(parts[1])
            else { throw DiskError.mapping }
            names.insert(String(parts[0]))
            if parts[1] == "swiftmodule" { modules.insert(String(parts[0])) }
            let file = joined(path, name)
            let stamp = try Stamp(file, directory: false)
            guard stamp.inode == item.pointee.d_ino, entries[file] == nil else { throw DiskError.changed }
            entries[file] = stamp
            total = try adding(total, stamp.size)
            latest = max(latest, stamp.changed)
        }
        guard !modules.isEmpty, names == modules, entries.values.allSatisfy({ $0.device == project.device }),
              try Stamp(path, directory: true) == entries[path] else { throw DiskError.changed }
        self.root = root
        self.path = path
        self.entries = entries
        bytes = total
        modified = Date(timeIntervalSince1970: Double(latest))
    }

    public struct Result: Sendable {
        public let before: Int64?
        public let after: Int64?
    }

    /// The caller must obtain local confirmation and verify the watched scope
    /// and live project activity for each move. There is no permanent-delete path.
    public func moveToTrash(ifStillIdle validate: @MainActor @Sendable () async -> Bool) async throws -> Result {
        try await move(validate: validate) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    func move(validate: @MainActor @Sendable () async -> Bool, trash: @Sendable (URL) throws -> Void) async throws -> Result {
        guard await validate(), try Self(root: root, path: path) == self else {
            throw DiskError.changed
        }
        for file in entries.keys where file.hasPrefix(path + "/") || file == path || file.hasSuffix("/build.db") {
            try Task.checkCancellation()
            var pid: Int32 = 0
            guard proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, file, UInt32(PROC_LISTPIDSPATH_EXCLUDE_EVTONLY),
                                    &pid, Int32(MemoryLayout.size(ofValue: pid))) == 0 else { throw DiskError.access }
        }
        // The open-file check can take seconds. Refresh run and project state
        // before the last metadata comparison, even for a single selection.
        guard await validate() else { throw DiskError.changed }
        let parent = URL(fileURLWithPath: root.path, isDirectory: true)
        func available() -> Int64? {
            (try? parent.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init)
        }
        let before = available()
        guard try Self(root: root, path: path) == self else { throw DiskError.changed }
        try Task.checkCancellation()
        try trash(URL(fileURLWithPath: path, isDirectory: true))
        return Result(before: before, after: available())
    }
}
