import Foundation
import CoreServices

enum DiskError: Error {
    case access, changed, mapping, remote, limit, storage, transient, stream
}

func joined(_ parent: String, _ name: String) -> String {
    if parent.isEmpty { return name }
    return parent == "/" ? "/" + name : parent + "/" + name
}

func parentPath(_ path: String) -> String {
    guard let slash = path.lastIndex(of: "/") else { return "" }
    return String(path[..<slash])
}

func canonical(_ path: String) throws -> String {
    guard path.hasPrefix("/"), !path.utf8.contains(0), let bytes = realpath(path, nil) else {
        throw DiskError.access
    }
    defer { free(bytes) }
    guard let result = String(validatingCString: bytes) else { throw DiskError.mapping }
    return result
}

struct Location {
    let path: String
    let relative: String
    let device: dev_t
    let inode: ino_t
    let identity: String
    let uuid: String
    let caseSensitive: Bool

    init(path selected: String) throws {
        let absolute = try canonical(selected)
        var info = stat()
        var fs = statfs()
        guard lstat(absolute, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_flags & UInt32(SF_DATALESS) == 0, statfs(absolute, &fs) == 0 else { throw DiskError.access }
        guard fs.f_flags & UInt32(MNT_LOCAL) != 0 else { throw DiskError.remote }
        let mount = withUnsafeBytes(of: fs.f_mntonname) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        let suffix: String
        if mount == absolute {
            suffix = ""
        } else if mount == "/" || (mount == "/System/Volumes/Data" && !absolute.hasPrefix(mount + "/")) {
            suffix = String(absolute.dropFirst())
        } else if absolute.hasPrefix(mount + "/") {
            suffix = String(absolute.dropFirst(mount.count + 1))
        } else {
            throw DiskError.mapping
        }
        // Firmlinks can give a Data volume directory two names. Verify the device path.
        var mapped = stat()
        guard lstat(joined(mount, suffix), &mapped) == 0, mapped.st_ino == info.st_ino,
              mapped.st_dev == info.st_dev else { throw DiskError.mapping }
        let metadata = try URL(fileURLWithPath: absolute).resourceValues(forKeys: [
            .volumeSupportsCaseSensitiveNamesKey, .volumeUUIDStringKey
        ])
        caseSensitive = metadata.volumeSupportsCaseSensitiveNames ?? true
        device = fs.f_fsid.val.0
        inode = info.st_ino
        relative = suffix
        path = absolute
        let birth = info.st_birthtimespec
        identity = "\(metadata.volumeUUIDString ?? String(device))/\(inode)/\(birth.tv_sec)/\(birth.tv_nsec)"
        uuid = Self.streamUUID(device)
    }

    static func streamUUID(_ device: dev_t) -> String {
        guard let value = FSEventsCopyUUIDForDevice(device) else { return "" }
        return CFUUIDCreateString(nil, value) as String
    }

    func key(_ path: String) -> String {
        caseSensitive ? path : path.lowercased()
    }

    func suffix(of candidate: String) -> String? {
        let path = String(candidate.drop(while: { $0 == "/" }))
        if relative.isEmpty { return path }
        if key(path) == key(relative) { return "" }
        guard key(path).hasPrefix(key(relative) + "/") else { return nil }
        return String(path.dropFirst(relative.count + 1))
    }

    func verify() throws {
        var info = stat()
        guard fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              info.st_ino == inode, info.st_dev == device else { throw DiskError.changed }
    }
}

struct FileSample {
    let name: String
    let inode: ino_t
    let bytes: Int64
    let modified: timespec

    func newer(than other: FileSample) -> Bool {
        (modified.tv_sec, modified.tv_nsec) > (other.modified.tv_sec, other.modified.tv_nsec)
    }
}

func allocated(_ info: stat) throws -> Int64 {
    let (value, overflow) = info.st_blocks.multipliedReportingOverflow(by: 512)
    guard value >= 0, !overflow else { throw DiskError.limit }
    return value
}

func adding(_ lhs: Int64, _ rhs: Int64) throws -> Int64 {
    let (result, overflow) = lhs.addingReportingOverflow(rhs)
    guard !overflow else { throw DiskError.limit }
    return result
}

final class Listing {
    let path: String
    let recursive: Bool
    let started = ProcessInfo.processInfo.systemUptime
    let inode: ino_t
    private let stream: DirectoryStream
    private let device: dev_t
    private(set) var largest = [FileSample]()
    private(set) var recent = [FileSample]()
    private(set) var children = [String: ino_t]()
    private(set) var bytes: Int64 = 0
    private(set) var entries = 0
    private(set) var files = 0

    init(_ location: Location, path: String, recursive: Bool, inode: ino_t) throws {
        self.path = path
        self.recursive = recursive
        self.inode = inode
        device = location.device
        let descriptor = open(joined(location.path, path), O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        if descriptor < 0 {
            if errno == ENOENT || errno == ENOTDIR || errno == ELOOP { throw DiskError.transient }
            throw DiskError.access
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_ino == inode, info.st_dev == device,
              info.st_flags & UInt32(SF_DATALESS) == 0 else {
            close(descriptor)
            throw DiskError.transient
        }
        stream = try DirectoryStream(descriptor)
    }

    func next(location: Location, exclusions: Set<String>, limit: Int) throws -> Bool {
        let name: String, info: stat
        switch try stream.next() {
        case .end: return false
        case .skip: return true
        case let .entry(filename, metadata): (name, info) = (filename, metadata)
        }
        entries += 1
        if !exclusions.isEmpty && exclusions.contains(location.key(joined(path, name))) { return true }
        if info.st_dev != device || info.st_flags & UInt32(SF_DATALESS) != 0 { return true }
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            files += 1
            let size = try allocated(info)
            bytes = try adding(bytes, size)
            let file = FileSample(name: name, inode: info.st_ino, bytes: size, modified: info.st_mtimespec)
            if largest.count < 8 || size > largest.last!.bytes {
                largest.insert(file, at: largest.firstIndex { $0.bytes < size } ?? largest.count)
                if largest.count > 8 { largest.removeLast() }
            }
            if recent.count < 32 || file.newer(than: recent.last!) {
                recent.insert(file, at: recent.firstIndex { file.newer(than: $0) } ?? recent.count)
                if recent.count > 32 { recent.removeLast() }
            }
        case S_IFDIR:
            guard children.count < limit else { throw DiskError.limit }
            children[name] = info.st_ino
        default: break
        }
        return true
    }
}

/// Owns the descriptor and streams one metadata entry at a time for both types of scan.
final class DirectoryStream {
    private let directory: UnsafeMutablePointer<DIR>
    private var bulk: BulkListing?
    var descriptor: Int32 { dirfd(directory) }

    init(_ descriptor: Int32, countLinks: Bool = false) throws {
        guard let stream = fdopendir(descriptor) else {
            close(descriptor)
            throw DiskError.access
        }
        directory = stream
        bulk = BulkListing(countLinks: countLinks)
    }

    deinit { closedir(directory) }

    // Return after one entry, including skipped links, to preserve the worker's slice budget.
    func next() throws -> BulkListing.Result {
        if let bulk {
            if let result = try bulk.next(descriptor) { return result }
            self.bulk = nil
        }
        errno = 0
        guard let entry = readdir(directory) else {
            if errno != 0 { throw DiskError.access }
            return .end
        }
        let length = Int(entry.pointee.d_namlen)
        let name = withUnsafeBytes(of: &entry.pointee.d_name) {
            String(bytes: $0.prefix(length), encoding: .utf8)
        }
        guard let name else { throw DiskError.mapping }
        if name == "." || name == ".." { return .skip }
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return .skip }
            throw DiskError.access
        }
        return .entry(name, info)
    }
}
