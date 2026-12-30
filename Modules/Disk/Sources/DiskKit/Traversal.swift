import Foundation

struct PendingChange {
    var bytes: Int64
    var added: Bool
    var largest: [DiskFile]
    var files: Int
}

private final class Comparison {
    let path: String
    let recursive: Bool
    let found: [String: ino_t]
    var old: Set<String>.Iterator
    var new: Dictionary<String, ino_t>.Iterator
    var removing = true

    init(path: String, recursive: Bool, old: Set<String>, found: [String: ino_t]) {
        self.path = path
        self.recursive = recursive
        self.found = found
        self.old = old.makeIterator()
        self.new = found.makeIterator()
    }
}

// The stack holds iterators, not a pending job for every directory in a wide tree.
final class Traversal {
    let location: Location
    let exclusions: Set<String>
    var limit: Int
    var rows = [String: Directory]()
    var identities = [ino_t: String]()
    var dirty = Set<String>()
    var changes = [String: PendingChange]()
    var truncated = false
    var files = 0
    var directories = 0
    private var indexedFiles = 0
    private var unknownCounts = 0
    var fileCount: Int? { unknownCounts == 0 ? indexedFiles : nil }

    func largestFolders() -> [DiskFolder] {
        guard let root = rows[""], root.children.count <= 4096 else { return [] }
        var entries = root.children.compactMap { path -> DiskFolder? in
            guard let node = rows[path], node.total > 0 else { return nil }
            return DiskFolder(path: path, bytes: node.total)
        }
        if root.direct > 0 { entries.append(DiskFolder(path: "", bytes: root.direct)) }
        entries.sort { $0.bytes == $1.bytes ? $0.path < $1.path : $0.bytes > $1.bytes }
        return Array(entries.prefix(6))
    }
    var expensive = [String: Double]()
    private var wide = [String: Double]()
    private var removed = [ino_t: (path: String, bytes: Int64)]()
    private var added = [ino_t: String]()
    private var stack = [Comparison]()
    private var listing: Listing?
    private var next: (String, Bool)?
    var progress: Int { files + (listing?.files ?? 0) }
    var busy: Bool { listing != nil || next != nil || !stack.isEmpty }

    init(location: Location, exclusions: Set<String>, limit: Int) {
        self.location = location
        self.exclusions = exclusions
        self.limit = limit
    }

    func load(_ path: String, _ node: Directory) throws {
        guard rows.count < limit else { throw DiskError.limit }
        if !path.isEmpty {
            guard let parent = rows[parentPath(path)], !path.hasPrefix("/"), !path.hasSuffix("/"),
                  let component = path.split(separator: "/").last, component != ".", component != ".." else {
                throw DiskError.storage
            }
            parent.children.insert(String(component))
        }
        if let count = node.directFiles { indexedFiles += count } else { unknownCounts += 1 }
        rows[path] = node
        identities[node.inode] = path
    }

    func request(_ path: String, recursive: Bool) {
        var known = path
        while !known.isEmpty && rows[known] == nil { known = parentPath(known) }
        if rows[""] == nil { rows[""] = Directory(location.inode) }
        next = (known, recursive)
    }

    func cancel() {
        listing = nil
        next = nil
        stack.removeAll()
    }

    // No mutation of totals or children until readdir reaches a successful EOF.
    func slice(record: Bool, samples: (Listing) -> [DiskFile], moved: (String) -> Void) throws {
        let deadline = uptime() + 0.020
        for _ in 0..<1024 {
            if dirty.count >= 512 || uptime() >= deadline { break }
            if let scan = listing {
                if try scan.next(location: location, exclusions: exclusions, limit: limit) { continue }
                guard let node = rows[scan.path] else { throw DiskError.transient }
                listing = nil
                files += scan.files
                directories += 1
                if scan.entries > 16_384 || uptime() - scan.started > 0.5 {
                    let now = uptime()
                    if let last = wide[scan.path], now - last < 30 { expensive[scan.path] = now }
                    if wide.count >= 64, let first = wide.keys.first {
                        wide[first] = nil
                        expensive[first] = nil
                    }
                    wide[scan.path] = now
                }
                let largest = samples(scan)
                let difference = scan.bytes - node.direct
                if record {
                    if node.scanned == 0 && added.count < 4096 { added[node.inode] = scan.path }
                    let files = node.directFiles.map { scan.files - $0 } ?? 0
                    try change(scan.path, difference, added: node.scanned == 0, largest: largest, files: files)
                }
                indexedFiles += scan.files - (node.directFiles ?? 0)
                if node.directFiles == nil && node.scanned > 0 { unknownCounts -= 1 }
                node.directFiles = scan.files
                node.direct = scan.bytes
                node.scanned = Date().timeIntervalSince1970
                try propagate(scan.path, difference)
                dirty.insert(scan.path)
                stack.append(Comparison(path: scan.path, recursive: scan.recursive,
                                        old: node.children, found: scan.children))
            } else if let (path, recursive) = next, let node = rows[path] {
                next = nil
                do {
                    listing = try Listing(location, path: path, recursive: recursive, inode: node.inode)
                } catch DiskError.transient where !path.isEmpty {
                    // A missing child is a hint. Only its parent can confirm removal.
                    moved(parentPath(path))
                }
            } else if let frame = stack.last {
                if frame.removing {
                    if let name = frame.old.next() {
                        let path = joined(frame.path, name)
                        guard let node = rows[path], frame.found[name] != node.inode else { continue }
                        if record {
                            if removed.count < 4096 { removed[node.inode] = (path, node.direct) }
                            try change(path, -node.direct, added: false, largest: [])
                        }
                        try propagate(path, -node.direct)
                        if let count = node.directFiles { indexedFiles -= count }
                        else if node.scanned > 0 { unknownCounts -= 1 }
                        rows[path] = nil
                        if identities[node.inode] == path { identities[node.inode] = nil }
                        dirty.insert(path)
                        stack.append(Comparison(path: path, recursive: false, old: node.children, found: [:]))
                    } else {
                        frame.removing = false
                        rows[frame.path]?.children.removeAll(keepingCapacity: true)
                    }
                } else if let (name, inode) = frame.new.next() {
                    let path = joined(frame.path, name)
                    rows[frame.path]?.children.insert(name)
                    if rows[path] == nil {
                        guard rows.count < limit else { throw DiskError.limit }
                        if let source = identities[inode], source != path { moved(parentPath(source)) }
                        identities[inode] = path
                        rows[path] = Directory(inode)
                        next = (path, true)
                    } else if frame.recursive {
                        next = (path, true)
                    }
                } else {
                    stack.removeLast()
                }
            } else { return }
        }
    }

    // Pair identities only within one generation. Attribute any real size change at the destination.
    func relocations() throws -> [DiskRelocation] {
        defer {
            removed.removeAll()
            added.removeAll()
        }
        var moves = [DiskRelocation]()
        for (inode, source) in removed {
            guard let destination = added[inode], destination != source.path else { continue }
            moves.append(DiskRelocation(from: source.path, to: destination))
            try change(source.path, source.bytes, added: false, largest: [])
            try change(destination, -source.bytes, added: false, largest: changes[destination]?.largest ?? [])
            changes[destination]?.added = false
        }
        return moves
    }

    private func propagate(_ path: String, _ delta: Int64) throws {
        guard delta != 0 else { return }
        var current = path
        while true {
            if let row = rows[current] {
                row.total = try adding(row.total, delta)
                dirty.insert(current)
            }
            if current.isEmpty { return }
            current = parentPath(current)
        }
    }

    private func change(_ path: String, _ delta: Int64, added: Bool, largest: [DiskFile], files: Int = 0) throws {
        guard delta != 0 || files != 0 else { return }
        if changes.count >= 4096 && changes[path] == nil {
            truncated = true
            return
        }
        let old = changes[path]
        changes[path] = PendingChange(bytes: try adding(old?.bytes ?? 0, delta),
                                      added: added || old?.added == true,
                                      largest: changes.count < 64 ? largest : [], files: (old?.files ?? 0) + files)
    }
}

func uptime() -> Double { ProcessInfo.processInfo.systemUptime }
