import Foundation

/// File names in one explicitly selected directory. This says nothing about approval or activity.
public struct ServiceInventory: Sendable, Equatable {
    public let names: [String]
    public let partial: Bool
    public enum Failure: Error { case unsupportedFolder, inaccessible }

    static let queue = DispatchQueue(label: "Highwater.inventory", qos: .utility)

    public static func load(from folder: URL) async throws -> Self {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try inspect(folder) }) }
        }
    }

    private static func inspect(_ folder: URL) throws -> Self {
        let loginItems = folder.lastPathComponent == "LoginItems"
        guard folder.isFileURL,
              loginItems || ["LaunchAgents", "LaunchDaemons"].contains(folder.lastPathComponent)
        else { throw Failure.unsupportedFolder }

        let fd = open(folder.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.inaccessible }
        guard let directory = fdopendir(fd) else {
            close(fd)
            throw Failure.inaccessible
        }
        defer { closedir(directory) }
        var info = statfs()
        guard fstatfs(fd, &info) == 0, info.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw Failure.unsupportedFolder
        }

        var names = [String]()
        var partial = false
        var visited = 0
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw Failure.inaccessible }
                break
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            guard visited < 512 else { partial = true; break }
            visited += 1
            guard name.lowercased().hasSuffix(loginItems ? ".app" : ".plist") else { continue }
            var metadata = stat()
            guard fstatat(fd, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
                partial = true
                continue
            }
            let kind = metadata.st_mode & S_IFMT
            guard kind == (loginItems ? S_IFDIR : S_IFREG) else { continue }
            names.append(name.components(separatedBy: .controlCharacters).joined(separator: " "))
        }
        return Self(names: names.sorted(), partial: partial)
    }
}
