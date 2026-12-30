import Darwin
import Foundation

/// A preview of a local client configuration. Call save only after the user approves the change.
struct ConfigFile: Sendable {
  let url: URL
  let data: Data?
  private let version: Version?
  private static let limit = 16 * 1024 * 1024

  static func read(_ url: URL) throws -> ConfigFile {
    let missing = ConfigFile(url: url, data: nil, version: nil)
    guard let directory = try parent(of: url, create: false) else { return missing }
    defer { close(directory) }
    let name = url.lastPathComponent
    guard let before = try version(of: name, in: directory) else { return missing }
    let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw Failure.read }
    let file = FileHandle(fileDescriptor: fd)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, try Version(info) == before else { throw Failure.changed }
    let bytes: Data
    do {
      bytes = try file.read(upToCount: Int(before.size) + 1) ?? Data()
    } catch { throw Failure.read }
    guard bytes.count == before.size, try version(of: name, in: directory) == before else {
      throw Failure.changed
    }
    return ConfigFile(url: url, data: bytes, version: before)
  }

  func save(_ updated: Data) throws -> URL? {
    guard updated.count <= Self.limit else { throw Failure.size }
    guard let directory = try Self.parent(of: url, create: data == nil) else {
      throw Failure.changed
    }
    defer { close(directory) }
    let name = url.lastPathComponent
    // Serialize Highwater saves. Other editors may ignore advisory locks.
    guard flock(directory, LOCK_EX | LOCK_NB) == 0,
      try Self.version(of: name, in: directory) == version
    else { throw Failure.changed }

    let id = UUID().uuidString
    let temporary = ".highwater-\(id).tmp"
    try Self.write(updated, to: temporary, in: directory)
    var backup: String?
    do {
      if let data {
        let filename = "\(name).highwater-\(id).bak"
        try Self.write(data, to: filename, in: directory)
        backup = filename
      }
      let current = try Self.read(url)
      guard current.version == version, current.data == data,
        try Self.version(of: name, in: directory) == version
      else { throw Failure.changed }
      let flags = data == nil ? UInt32(RENAME_EXCL) : 0
      guard renameatx_np(directory, temporary, directory, name, flags) == 0 else {
        throw errno == EEXIST ? Failure.changed : Failure.write
      }
    } catch {
      unlinkat(directory, temporary, 0)
      if let backup { unlinkat(directory, backup, 0) }
      throw error
    }
    return backup.map {
      url.deletingLastPathComponent().appendingPathComponent($0, isDirectory: false)
    }
  }

  // Open one component at a time. Keep all file operations relative to the directory descriptor.
  private static func parent(of url: URL, create: Bool) throws -> Int32? {
    let path = url.path(percentEncoded: false)
    let parts = path.split(separator: "/")
    guard url.isFileURL, (url.host ?? "").isEmpty, path.hasPrefix("/"), !path.hasSuffix("/"),
      !path.utf8.contains(0), !parts.contains(".."), !parts.contains("."),
      parts.last.map(String.init) == url.lastPathComponent
    else { throw Failure.path }

    let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    var fd = open("/", flags)
    guard fd >= 0 else { throw Failure.path }
    var keep = false
    defer { if !keep { close(fd) } }
    var info = stat()
    for part in parts.dropLast() {
      let name = String(part)
      var child = openat(fd, name, flags)
      if child < 0 && errno == ENOENT {
        guard create else { return nil }
        guard mkdirat(fd, name, 0o700) == 0 || errno == EEXIST else { throw Failure.write }
        child = openat(fd, name, flags)
      }
      guard child >= 0 else { throw Failure.path }
      close(fd)
      fd = child
      guard fstat(fd, &info) == 0, info.st_uid == getuid() || info.st_uid == 0,
        info.st_mode & 0o022 == 0 || (info.st_uid == 0 && info.st_mode & S_ISVTX != 0)
      else { throw Failure.path }
    }
    guard info.st_uid == getuid(), info.st_mode & 0o022 == 0 else { throw Failure.path }
    keep = true
    return fd
  }

  private struct Version: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let seconds: time_t
    let nanoseconds: Int

    init(_ info: stat) throws {
      guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
        info.st_uid == getuid(), info.st_mode & 0o022 == 0
      else { throw Failure.file }
      guard info.st_size <= limit else { throw Failure.size }
      device = info.st_dev
      inode = info.st_ino
      size = info.st_size
      seconds = info.st_ctimespec.tv_sec
      nanoseconds = info.st_ctimespec.tv_nsec
    }
  }

  private static func version(of name: String, in directory: Int32) throws -> Version? {
    var info = stat()
    guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return nil }
      throw Failure.read
    }
    return try Version(info)
  }

  private static func write(_ bytes: Data, to name: String, in directory: Int32) throws {
    let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure.write }
    let file = FileHandle(fileDescriptor: fd)
    do {
      // Remove inherited access rules before writing any client data.
      guard let acl = acl_init(0) else { throw Failure.write }
      defer { acl_free(UnsafeMutableRawPointer(acl)) }
      guard acl_set_fd(fd, acl) == 0 else { throw Failure.write }
      try file.write(contentsOf: bytes)
      try file.synchronize()
      try file.close()
    } catch {
      try? file.close()
      unlinkat(directory, name, 0)
      throw Failure.write
    }
  }

  private enum Failure: String, LocalizedError {
    case path = "Check the configuration folder. Use a folder you own with no symbolic links."
    case file =
      "Use a regular file that you own. Highwater cannot update links or files that others can edit."
    case size = "The configuration file exceeds the 16 MiB limit."
    case read = "Highwater cannot read the configuration file. Check the file permissions."
    case changed = "The configuration file changed or is in use. Review the change again."
    case write =
      "Highwater cannot save the configuration or its backup. Check permissions and free space."

    var errorDescription: String? { rawValue }
  }
}
