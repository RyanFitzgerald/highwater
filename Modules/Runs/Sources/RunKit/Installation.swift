import Foundation

extension RunCLI {
    public enum InstallError: Error { case unavailable, unsafeDirectory, nameInUse }

    /// Call only from an explicit install action in the app.
    public static func install(from bundledHelper: URL) throws -> URL {
        try install(from: bundledHelper, home: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func install(from helper: URL, home: URL) throws -> URL {
        var info = stat()
        guard helper.isFileURL, helper.lastPathComponent == "highwater",
              lstat(helper.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              access(helper.path, X_OK) == 0 else { throw InstallError.unavailable }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let root = open(home.path, flags)
        guard root >= 0 else { throw InstallError.unsafeDirectory }
        defer { close(root) }
        func directory(_ name: String, in parent: Int32) throws -> Int32 {
            guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw InstallError.unsafeDirectory }
            let fd = openat(parent, name, flags)
            guard fd >= 0 else { throw InstallError.unsafeDirectory }
            guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
                close(fd)
                throw InstallError.unsafeDirectory
            }
            return fd
        }
        let local = try directory(".local", in: root)
        defer { close(local) }
        let bin = try directory("bin", in: local)
        defer { close(bin) }
        // Create the link atomically. Never replace a file or change a shell profile.
        guard symlinkat(helper.path, bin, "highwater") == 0 else {
            throw errno == EEXIST ? InstallError.nameInUse : InstallError.unavailable
        }
        return home.appendingPathComponent(".local/bin/highwater")
    }
}
