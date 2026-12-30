import Foundation
import Darwin

/// Paths are canonical local roots that the user has selected in the app.
public struct StorageRoot: Identifiable, Sendable, Equatable {
    public let id: String
    public let path: String
    public let bytes: Int64?
    public let shared: Bool
    public let exclusions: [String]

    public init(id: String, path: String, bytes: Int64? = nil, shared: Bool = false, exclusions: [String] = []) {
        self.id = id
        self.path = path
        self.bytes = bytes
        self.shared = shared
        self.exclusions = exclusions
    }
}

public struct StorageFinding: Sendable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        case worktree = "Git checkouts"
        case dependency = "Repeated dependencies"
        case model = "Local AI models"
        case docker = "Local Docker storage"
    }

    public let kind: Kind
    public let rootID: String
    public let relativePath: String
    public let bytes: Int64?
    public let detail: String
    public let staleCandidate: Bool
    public var id: String { "\(kind.rawValue)/\(rootID.utf8.count)/\(rootID)/\(relativePath)" }
}

public struct StorageInventory: Sendable {
    public let findings: [StorageFinding]
    public let partial: Bool
    public let entriesChecked: Int
    /// Only complete counts are useful as per-folder size estimates.
    public let allocatedByRoot: [String: Int64]

    /// A one-shot metadata check. Never runs git, reads gitdir, or opens a Docker socket.
    public static func inspect(roots: [StorageRoot], includeDocker: Bool = false,
                               now: Date = Date(), entryLimit: Int = 250_000) async throws -> Self {
        try Task.checkCancellation()
        let scan = InventoryScan(docker: includeDocker, now: now, limit: entryLimit)
        return try scan.run(roots)
    }
}

private struct Identity: Hashable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }
}

private struct Subtree {
    var bytes: Int64 = 0
    var modified: Int
    var complete = true
    var omitted = false
    var gitMarker: mode_t?
    var gitPointer = false
    var locked = false

    mutating func add(_ amount: Int64) {
        let (sum, overflow) = bytes.addingReportingOverflow(amount)
        if overflow || amount < 0 { complete = false } else { bytes = sum }
    }
}

private struct Checkout: Hashable {
    let rootID: String
    let path: String
}

private final class InventoryScan {
    let docker: Bool
    let now: Date
    let limit: Int
    var entries = 0
    var partial = false
    var selected = Set<Identity>()
    var findings = [StorageFinding]()
    var checkouts = Set<Checkout>()
    var dependencies = [String: [(root: String, path: String, bytes: Int64?)]]()
    var candidateCount = 0
    let dependencyNames: Set<String> = ["node_modules", ".venv", "venv", "vendor", "Pods", "Carthage", ".build"]
    let dockerFolders: Set<String> = ["com.docker.docker", "group.com.docker", ".docker", "docker", "docker-desktop"]
    let dockerImages: Set<String> = ["docker.raw", "docker.qcow2", "docker.img"]

    init(docker: Bool, now: Date, limit: Int) {
        self.docker = docker
        self.now = now
        self.limit = min(max(1, limit), 1_000_000)
    }

    func run(_ roots: [StorageRoot]) throws -> StorageInventory {
        var allocated = [String: Int64]()
        var valid: [(StorageRoot, stat)] = []
        for root in roots {
            try Task.checkCancellation()
            var info = stat()
            guard root.path.hasPrefix("/"), root.path != "/", !root.path.utf8.contains(0),
                  !root.path.split(separator: "/").isEmpty,
                  root.path.split(separator: "/").allSatisfy({ $0 != ".." && $0 != "." }),
                  fstatat(AT_FDCWD, root.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0
            else { partial = true; continue }
            if selected.insert(Identity(info)).inserted { valid.append((root, info)) }
        }
        for (root, info) in valid {
            try Task.checkCancellation()
            if entries >= limit { partial = true; break }
            let path = root.path.lowercased().split(separator: "/").map(String.init)
            if !docker && path.contains(where: dockerFolders.contains) { continue }
            let exclusions = Set(root.exclusions.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")) })
            let summary = try walk(root: root, parent: AT_FDCWD, name: root.path, info: info, path: "",
                                   depth: 0, exclusions: exclusions, classify: true)
            if !summary.complete { partial = true }
            if summary.complete && !summary.omitted { allocated[root.id] = summary.bytes }
        }
        for (name, matches) in dependencies {
            // A selected workspace can include several checkouts. A monorepo
            // can also contain several packages in just one checkout.
            let count = Set(matches.map { match in
                var parent = match.path.split(separator: "/").dropLast()
                while !parent.isEmpty {
                    let candidate = Checkout(rootID: match.root, path: parent.joined(separator: "/"))
                    if checkouts.contains(candidate) { return candidate }
                    parent = parent.dropLast()
                }
                return Checkout(rootID: match.root, path: "")
            }).count
            guard count > 1 else { continue }
            for (id, path, bytes) in matches {
                findings.append(.init(kind: .dependency, rootID: id, relativePath: path, bytes: bytes,
                                      detail: "\(name) in \(count) projects or checkouts", staleCandidate: false))
            }
        }
        let ranked = findings.sorted { ($0.bytes ?? -1) > ($1.bytes ?? -1) }
        return StorageInventory(findings: ranked, partial: partial, entriesChecked: entries, allocatedByRoot: allocated)
    }

    private func walk(root: StorageRoot, parent: Int32, name: String, info: stat, path: String,
                      depth: Int, exclusions: Set<String>, classify: Bool) throws -> Subtree {
        var result = Subtree(modified: info.st_mtimespec.tv_sec)
        guard depth < 48 else { result.complete = false; return result }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { result.complete = false; return result }
        var actual = stat()
        var fs = statfs()
        guard fstat(fd, &actual) == 0, Identity(actual) == Identity(info),
              actual.st_flags & UInt32(SF_DATALESS) == 0,
              depth > 0 || (fstatfs(fd, &fs) == 0 && fs.f_flags & UInt32(MNT_LOCAL) != 0),
              let stream = fdopendir(fd) else {
            close(fd)
            result.complete = false
            return result
        }
        defer { closedir(stream) }

        let component = depth == 0 ? String(root.path.split(separator: "/").last ?? "") : name
        let full = depth == 0 ? root.path : root.path + "/" + path
        let dependency = !root.shared && dependencyNames.contains(component)
        let model = isModelFolder(full)
        let inspectChildren = classify && !dependency && !model
        while true {
            try Task.checkCancellation()
            if entries >= limit { result.complete = false; break }
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { result.complete = false }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            guard let item = withUnsafeBytes(of: entry.pointee.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) })
            else { result.complete = false; continue }
            if item == "." || item == ".." { continue }
            entries += 1
            let relative = path.isEmpty ? item : path + "/" + item
            if !exclusions.isEmpty && exclusions.contains(relative.lowercased()) { result.omitted = true; continue }
            let lower = item.lowercased()
            if !docker && (dockerFolders.contains(lower) || dockerImages.contains(lower)) { result.omitted = true; continue }
            var child = stat()
            guard fstatat(fd, item, &child, AT_SYMLINK_NOFOLLOW) == 0, child.st_dev == info.st_dev,
                  child.st_flags & UInt32(SF_DATALESS) == 0 else { result.complete = false; continue }
            let type = child.st_mode & S_IFMT
            guard type == S_IFDIR || type == S_IFREG else { continue }
            if item == ".git" { result.gitMarker = type }
            if item == "gitdir" && type == S_IFREG { result.gitPointer = true }
            if item == "locked" { result.locked = true }
            result.modified = max(result.modified, child.st_mtimespec.tv_sec)
            if type == S_IFDIR {
                if selected.contains(Identity(child)) { result.omitted = true; continue }
                let subtree = try walk(root: root, parent: fd, name: item, info: child, path: relative,
                                       depth: depth + 1, exclusions: exclusions, classify: inspectChildren)
                result.add(subtree.bytes)
                result.modified = max(result.modified, subtree.modified)
                if !subtree.complete { result.complete = false }
                if subtree.omitted { result.omitted = true }
            } else {
                let (bytes, overflow) = child.st_blocks.multipliedReportingOverflow(by: 512)
                guard !overflow, bytes >= 0 else { result.complete = false; continue }
                result.add(bytes)
                if docker && dockerImages.contains(lower) {
                    record(.docker, root, relative, bytes, "Virtual disk image · allocated blocks")
                } else if inspectChildren && (lower.hasSuffix(".gguf") || lower.hasSuffix(".safetensors")) {
                    record(.model, root, relative, bytes, "Model weights")
                }
            }
        }
        guard classify else { return result }
        let bytes = result.complete ? result.bytes : nil
        if let marker = result.gitMarker {
            if checkouts.count < 1024 { checkouts.insert(Checkout(rootID: root.id, path: path)) }
            let linked = marker == S_IFREG
            let stale = linked && result.complete && !result.omitted && now.timeIntervalSince1970 - Double(result.modified) >= 30 * 86400
            let reason = linked ? "Git file · possible worktree or submodule" : "Git directory"
            record(.worktree, root, path, bytes, reason + (stale ? " · Latest modification at least 30 days ago" : ""), stale)
        } else if full.contains("/.git/worktrees/") && full.split(separator: "/").dropLast().suffix(2) == [".git", "worktrees"] {
            let incomplete = !result.gitPointer && !result.locked && result.complete && exclusions.isEmpty
            let reason = incomplete ? "Worktree record has no gitdir file" : "Worktree record · target not inspected"
            record(.worktree, root, path, bytes, reason, incomplete)
        }
        if dependency && reserveCandidate() {
            dependencies[component, default: []].append((root.id, path, bytes))
        }
        if model { record(.model, root, path, bytes, "Model cache") }
        let dockerData = ["/docker/volumes", "/docker/overlay2", "/docker/buildkit", "/.docker/buildx"]
        if docker && dockerData.contains(where: { full.lowercased().hasSuffix($0) }) {
            record(.docker, root, path, bytes, "Local Docker data directory")
        }
        return result
    }

    private func isModelFolder(_ full: String) -> Bool {
        let path = full.lowercased()
        return ["/.ollama/models", "/ollama/models", "/.lmstudio/models", "/lm studio/models",
                "/huggingface/hub", "/huggingface/transformers", "/.cache/lm-studio/models",
                "/com.nomic-ai.gpt4all"].contains { path.hasSuffix($0) }
            || path.split(separator: "/").last?.hasPrefix("models--") == true
    }

    private func reserveCandidate() -> Bool {
        guard candidateCount < 1024 else { partial = true; return false }
        candidateCount += 1
        return true
    }

    private func record(_ kind: StorageFinding.Kind, _ root: StorageRoot, _ path: String, _ bytes: Int64?,
                        _ detail: String, _ stale: Bool = false) {
        guard reserveCandidate() else { return }
        findings.append(.init(kind: kind, rootID: root.id, relativePath: path, bytes: bytes,
                              detail: detail, staleCandidate: stale))
    }
}
