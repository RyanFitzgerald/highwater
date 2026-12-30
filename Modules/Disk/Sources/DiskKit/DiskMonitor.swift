import Foundation
import CoreServices
import IOKit.ps

public final class DiskMonitor: Sendable {
    private let worker: Worker

    public init(databaseURL: URL? = nil, onSnapshot: @escaping @Sendable (DiskSnapshot) -> Void) {
        worker = Worker(url: databaseURL, send: onSnapshot)
    }

    public func setRoots(_ roots: [DiskRoot]) {
        worker.queue.async { [worker] in worker.configure(roots) }
    }

    public func pause() {
        worker.queue.async { [worker] in worker.pause() }
    }

    public func resume() {
        worker.queue.async { [worker] in worker.configure(worker.selection, restart: true) }
    }

    public func refreshActiveDirectories() {
        worker.queue.async { [worker] in worker.refresh() }
    }

    public func stop(completion: @escaping @Sendable () -> Void = {}) {
        worker.queue.async { [worker] in worker.close(reset: false); completion() }
    }

    public func reset(completion: @escaping @Sendable () -> Void = {}) {
        worker.queue.async { [worker] in worker.close(reset: true); completion() }
    }

    deinit { stop() }

    // Exercise the same loss and replay paths with deterministic event fixtures.
    func inject(id: String, event: Event) {
        worker.queue.async { [worker] in
            if let watch = worker.watches[id] { worker.receive(event, for: watch) }
        }
    }
}

private final class Watch {
    let root: DiskRoot
    let location: Location
    let exclusions: Set<String>
    let nested: Set<String>
    let scope: String
    var traversal: Traversal
    var stream: Stream?
    var cursor: UInt64 = 0
    var batchCursor: UInt64 = 0
    var historyDeadline: Double?
    var loading = false
    var loadAfter: String?
    var clearing = false
    var pending = [String: Bool]()
    var batch = [String: Bool]()
    var due = Double.infinity
    var blockedUntil: Double?
    var retryAt: Double?
    var active = false
    var started = uptime()
    var settle: Double?
    var recovery: String?
    var epoch = UUID()
    var published: Int64 = 0
    var updated: Date?
    var health = DiskHealth.warming
    var reason: String?
    var lastProgress = -Double.infinity
    var diagnostics = DiskDiagnostics()
    var depth: Int { pending.count + batch.count }

    init(_ root: DiskRoot, location: Location, exclusions: Set<String>, nested: Set<String>, limit: Int) {
        self.root = root
        self.location = location
        self.exclusions = exclusions
        self.nested = nested
        scope = ([location.relative] + exclusions.sorted()).map(\.debugDescription).joined(separator: ",")
        traversal = Traversal(location: location, exclusions: exclusions, limit: limit)
    }

    func excluded(_ path: String) -> Bool {
        if exclusions.isEmpty { return false }
        var key = location.key(path)
        while !key.isEmpty {
            if exclusions.contains(key) { return true }
            key = parentPath(key)
        }
        return false
    }
}

// All state, blocking system calls and stream callbacks are confined to one serial utility queue.
private final class Worker: @unchecked Sendable {
    let queue = DispatchQueue(label: "Highwater.DiskKit", qos: .utility)
    let url: URL?
    let send: @Sendable (DiskSnapshot) -> Void
    var selection = [DiskRoot]()
    var watches = [String: Watch]()
    private var identities = [String: String]()
    private var order = [String]()
    private var turn = 0
    private var index: Index?
    private var hot = HotFiles()
    private var timer: DispatchSourceTimer?
    private var nextCheck = uptime() + 5
    private var nextAudit = uptime() + 3600
    private var lastActivity = uptime()
    private var scheduled = false
    private var storageFailed = false
    private var pendingCount: Int { watches.values.reduce(0) { $0 + $1.depth } }
    private var peakQueueDepth = 0
    // One shared ceiling. Small watches leave their unused room to larger projects.
    private let capacity = 180_000

    init(url: URL?, send: @escaping @Sendable (DiskSnapshot) -> Void) {
        self.url = url
        self.send = send
    }

    private func storageFailure() {
        index = nil
        storageFailed = true
    }

    func close(reset: Bool) {
        timer?.cancel()
        timer = nil
        watches.removeAll()
        peakQueueDepth = 0
        selection.removeAll()
        order.removeAll()
        hot = HotFiles()
        if reset {
            identities.removeAll()
            if index == nil, let url { index = try? Index(url) }
            try? index?.purge(except: [])
        }
        index = nil
        storageFailed = false
    }

    func pause() {
        timer?.cancel()
        timer = nil
        for watch in watches.values {
            watch.stream = nil
            watch.traversal.cancel()
            watch.health = .paused
            watch.reason = "Monitoring paused."
            publish(watch)
        }
    }

    func configure(_ roots: [DiskRoot], restart: Bool = false) {
        var ids = Set<String>()
        selection = roots.filter { !$0.id.isEmpty && !$0.id.utf8.contains(0) && ids.insert($0.id).inserted }
        ids = Set(selection.map(\.id))
        identities = identities.filter { ids.contains($0.key) }
        if index == nil, let url, !storageFailed {
            do { index = try Index(url) } catch { storageFailure() }
        }
        do { try index?.purge(except: ids) } catch { storageFailure() }
        var locations = [String: Location]()
        var errors = [String: Error]()
        var seen = Set<String>()
        for root in selection {
            do {
                let location = try Location(path: root.path)
                guard seen.insert(location.identity).inserted else { throw DiskError.mapping }
                var saved: Checkpoint?
                do { saved = try index?.checkpoint(root.id) } catch { storageFailure() }
                if let expected = identities[root.id] ?? saved?.identity, expected != location.identity {
                    throw DiskError.changed
                }
                identities[root.id] = location.identity
                locations[root.id] = location
            } catch { errors[root.id] = error }
        }
        for id in Array(watches.keys) where locations[id] == nil || restart {
            watches[id] = nil
            hot.remove(id)
        }
        let support = url.flatMap { try? canonical($0.deletingLastPathComponent().path) }
        let limit = capacity
        for root in selection {
            guard let location = locations[root.id] else {
                send(DiskSnapshot(id: root.id, totalBytes: 0, inclusiveBytes: 0, health: .unavailable,
                                  reason: reason(errors[root.id]), lastUpdate: nil, epoch: UUID(),
                                  filesVisited: 0, directoriesVisited: 0, diagnostics: DiskDiagnostics(),
                                  deltaBytes: 0, changes: [], relocations: []))
                continue
            }
            var exclusions = Set(root.exclusions.compactMap { item -> String? in
                let parts = item.split(separator: "/").filter { $0 != "." }
                guard !parts.isEmpty, !parts.contains("..") else { return nil }
                return location.key(parts.joined(separator: "/"))
            })
            if let support, support.hasPrefix(joined(location.path, "")) && support != location.path {
                exclusions.insert(location.key(String(support.dropFirst(joined(location.path, "").count))))
            }
            if support == location.path, let name = url?.lastPathComponent {
                for suffix in ["", "-wal", "-shm", "-journal"] {
                    exclusions.insert(location.key(name + suffix))
                }
            }
            var nested = Set<String>()
            for (id, other) in locations where id != root.id && other.device == location.device {
                if let relative = location.suffix(of: other.relative), !relative.isEmpty {
                    exclusions.insert(location.key(relative))
                    nested.insert(id)
                }
            }
            if let current = watches[root.id], current.root == root, current.exclusions == exclusions,
               current.nested == nested, current.stream != nil {
                current.traversal.limit = limit
                continue
            }
            hot.remove(root.id)
            let watch = Watch(root, location: location, exclusions: exclusions, nested: nested, limit: limit)
            watches[root.id] = watch
            begin(watch, replay: !restart)
        }
        order = selection.map(\.id).filter { watches[$0] != nil }
        timer?.cancel()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.setEventHandler { [weak self] in self?.pump() }
        timer = source
        source.activate()
        schedule()
    }

    private func begin(_ watch: Watch, replay: Bool) {
        let id = watch.root.id
        var saved: Checkpoint?
        do { saved = try index?.checkpoint(id) } catch { storageFailure() }
        let current = FSEventsGetCurrentEventId()
        let valid = replay && saved?.scope == watch.scope && saved?.stream == watch.location.uuid &&
            !watch.location.uuid.isEmpty && saved?.complete == true &&
            (saved?.cursor ?? 0) > 0 && (saved?.cursor ?? UInt64.max) <= current
        // This API takes Unix seconds even though its argument is named CFAbsoluteTime.
        let prior = FSEventsGetLastEventIdForDeviceBeforeTime(watch.location.device, Date().timeIntervalSince1970)
        watch.cursor = valid ? saved!.cursor : min(current, prior)
        watch.batchCursor = watch.cursor
        watch.started = uptime()
        watch.loading = valid
        watch.historyDeadline = valid ? uptime() + 5 : nil
        watch.diagnostics.resumedFromCursor = valid
        watch.active = true
        do {
            watch.stream = try Stream(location: watch.location, since: valid ? watch.cursor : nil,
                                      queue: queue) { [weak self, weak watch] event in
                if let watch { self?.receive(event, for: watch) }
            }
            if !valid {
                do { try index?.invalidate(id, location: watch.location, scope: watch.scope) }
                catch { storageFailure() }
                watch.clearing = index != nil
                watch.traversal.request("", recursive: true)
            }
            publish(watch)
        } catch { fail(watch, error) }
    }

    private func reason(_ error: Error?) -> String {
        switch error as? DiskError {
        case .changed: "Folder moved, disconnected or replaced. Relink the folder."
        case .remote: "Network volumes are unsupported."
        case .mapping: "Cannot verify a unique local folder. Check the selection."
        case .limit: "The disk index reached its limit. Select a smaller folder."
        case .stream: "Cannot start file events. Check folder access."
        case .storage: "Cannot read the disk index."
        default: "Cannot read this folder. Check access and reconnect the volume."
        }
    }

    private func fail(_ watch: Watch, _ error: Error) {
        watch.stream = nil
        watch.traversal.cancel()
        watch.pending.removeAll()
        watch.batch.removeAll()
        watch.active = false
        watch.due = .infinity
        switch error as? DiskError {
        case .access, .changed, .transient, .stream:
            watch.retryAt = uptime() + 30
        default:
            watch.retryAt = nil
        }
        watch.health = (error as? DiskError) == .access ? .partial : .unavailable
        watch.reason = reason(error)
        publish(watch)
    }

    private func publish(_ watch: Watch, delta: Int64 = 0, changes: [DiskChange] = [],
                         relocations: [DiskRelocation] = []) {
        watch.lastProgress = uptime()
        let tree = watch.traversal
        watch.diagnostics.indexedDirectories = tree.rows.count
        watch.diagnostics.indexedFiles = tree.fileCount
        watch.diagnostics.scannedBytes = watch.health == .warming && !watch.loading && tree.directories > 0
            ? tree.rows[""]?.total : nil
        if watch.health == .live { watch.diagnostics.largestFolders = tree.largestFolders() }
        watch.diagnostics.queueDepth = pendingCount
        watch.diagnostics.peakQueueDepth = peakQueueDepth
        watch.diagnostics.memoryOnly = index == nil
        if let url, index != nil {
            var info = stat()
            watch.diagnostics.databaseBytes = lstat(url.path, &info) == 0 ? info.st_size : 0
            watch.diagnostics.walBytes = lstat(url.path + "-wal", &info) == 0 ? info.st_size : 0
        }
        let inclusive = watch.nested.reduce(watch.published) { sum, id in
            (try? adding(sum, watches[id]?.published ?? 0)) ?? Int64.max
        }
        send(DiskSnapshot(id: watch.root.id, totalBytes: watch.published, inclusiveBytes: inclusive,
                          health: watch.health, reason: watch.reason ?? (storageFailed ?
                          "Index storage unavailable. Monitoring in memory." : nil),
                          lastUpdate: watch.updated, epoch: watch.epoch,
                          filesVisited: watch.traversal.progress, directoriesVisited: watch.traversal.directories,
                          diagnostics: watch.diagnostics, deltaBytes: delta, changes: changes, relocations: relocations))
    }
}

private extension Worker {
    func receive(_ event: Event, for watch: Watch) {
        guard watch.stream != nil, watch.recovery == nil else { return }
        if event.has(kFSEventStreamEventFlagHistoryDone) {
            watch.historyDeadline = nil
            schedule()
            return
        }
        if event.dropped || event.has(kFSEventStreamEventFlagEventIdsWrapped) ||
            event.has(kFSEventStreamEventFlagUnmount) || event.has(kFSEventStreamEventFlagRootChanged) ||
            (event.cursor != 0 && event.cursor < watch.cursor) {
            recover(watch, "Checking coverage after an event gap.")
            return
        }
        let path: String
        if let relative = watch.location.suffix(of: event.path) {
            path = relative
        } else {
            // Replayed directory events can name an ancestor, for example when the root was created.
            // Recheck the root itself and verify its identity before committing the generation.
            let ancestor = event.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !ancestor.isEmpty,
                  watch.location.key(watch.location.relative).hasPrefix(watch.location.key(ancestor) + "/") else {
                recover(watch, "Verifying event paths.")
                return
            }
            path = ""
        }
        watch.cursor = max(watch.cursor, event.cursor)
        if watch.excluded(path) { return }
        lastActivity = uptime()
        let recursive = event.has(kFSEventStreamEventFlagMustScanSubDirs)
        enqueue(watch, path, recursive: recursive)
    }

    func recover(_ watch: Watch, _ reason: String) {
        watch.recovery = reason
        watch.diagnostics.lost += 1
        schedule()
    }

    func restart(_ old: Watch) throws {
        try old.location.verify()
        let location = try Location(path: old.root.path)
        guard location.identity == old.location.identity else { throw DiskError.changed }
        old.stream = nil
        let watch = Watch(old.root, location: location, exclusions: old.exclusions, nested: old.nested,
                          limit: old.traversal.limit)
        watch.diagnostics = old.diagnostics
        watch.diagnostics.reconciliations += 1
        watch.reason = old.recovery
        watch.health = .stale
        watch.published = old.published
        watch.updated = old.updated
        watches[watch.root.id] = watch
        hot.remove(watch.root.id)
        begin(watch, replay: false)
    }

    func enqueue(_ watch: Watch, _ path: String, recursive: Bool = false, immediate: Bool = false) {
        guard watch.stream != nil, watch.recovery == nil else { return }
        if let previous = watch.batch[path] {
            watch.batch[path] = recursive || previous
            watch.diagnostics.coalesced += 1
            return
        }
        if let previous = watch.pending[path] {
            watch.pending[path] = recursive || previous
            watch.diagnostics.coalesced += 1
        } else {
            let depth = pendingCount
            guard depth < 4096 else {
                recover(watch, "Too many changes. Checking the folder again.")
                return
            }
            watch.pending[path] = recursive
            peakQueueDepth = max(peakQueueDepth, depth + 1)
        }
        let delay = immediate || watch.health == .warming ? 0.0 : 1.5
        watch.due = min(watch.due, uptime() + delay)
        schedule()
    }

    func refresh() {
        for key in hot.active.prefix(32) {
            if let watch = watches[key.id] { enqueue(watch, key.path, immediate: true) }
        }
    }

    func schedule() {
        guard timer != nil, !scheduled else { return }
        scheduled = true
        // A cold index can otherwise spend minutes waiting for background disk I/O.
        let warming = watches.values.contains { $0.health == .warming && $0.stream != nil }
        queue.async(qos: warming ? .default : .utility, flags: .enforceQoS) { [weak self] in
            self?.scheduled = false
            self?.pump()
        }
    }

    func ready(_ watch: Watch, at now: Double) -> Double {
        guard watch.stream != nil else { return watch.retryAt ?? .infinity }
        if watch.recovery != nil { return now }
        if !watch.active { return watch.due }
        if let deadline = watch.blockedUntil, deadline > now { return deadline }
        if watch.loading || watch.clearing || watch.traversal.busy || !watch.batch.isEmpty { return now }
        if let deadline = watch.historyDeadline { return deadline }
        return watch.settle ?? now
    }

    var onACPower: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return source as String == kIOPSACPowerValue
    }

    func pump() {
        guard let timer, !order.isEmpty else { return }
        let now = uptime()
        if now >= nextCheck {
            nextCheck = now + 5
            for watch in watches.values where watch.stream != nil {
                do {
                    try watch.location.verify()
                    if Location.streamUUID(watch.location.device) != watch.location.uuid {
                        recover(watch, "Verifying event history.")
                    }
                } catch { fail(watch, error) }
            }
            for key in hot.check(now: now, location: { watches[$0]?.location }) {
                if let watch = watches[key.id] { enqueue(watch, key.path, immediate: true) }
            }
            if now >= nextAudit && now - lastActivity > 60 && !watches.values.contains(where: { $0.active }) &&
                !ProcessInfo.processInfo.isLowPowerModeEnabled && ProcessInfo.processInfo.thermalState == .nominal &&
                onACPower {
                nextAudit = now + 3600
                refresh()
            }
        }
        for _ in order.indices {
            turn = (turn + 1) % order.count
            guard let watch = watches[order[turn]], ready(watch, at: now) <= now else { continue }
            do { try step(watch, now: now) } catch { fail(watch, error) }
            break
        }
        var deadline = nextCheck
        for watch in watches.values { deadline = min(deadline, ready(watch, at: now)) }
        let delay = deadline - uptime()
        if delay <= 0 {
            schedule()
        } else {
            timer.schedule(deadline: .now() + delay, leeway: .milliseconds(100))
        }
    }

    func step(_ watch: Watch, now: Double) throws {
        let tree = watch.traversal
        let otherRows = watches.values.reduce(0) { $0 + ($1 === watch ? 0 : $1.traversal.rows.count) }
        tree.limit = max(1, capacity - otherRows)
        let id = watch.root.id
        if watch.retryAt != nil { watch.recovery = "Checking folder access again." }
        if watch.recovery != nil {
            try restart(watch)
            return
        }
        if !watch.active {
            try watch.location.verify()
            watch.active = true
            watch.started = now
            takeBatch(watch)
        }
        if now - watch.started > 5 && watch.health == .live {
            watch.health = .stale
            watch.reason = "Checking changes. Last measured total shown."
            watch.epoch = UUID()
        }
        if watch.health != .live && now - watch.lastProgress >= 0.5 { publish(watch) }
        if watch.clearing {
            do { watch.clearing = try index?.clearPage(id) == true }
            catch { storageFailure(); watch.clearing = false }
            return
        }
        if watch.loading {
            do {
                guard let index else { throw DiskError.storage }
                watch.loadAfter = try index.loadPage(id, after: watch.loadAfter) { try tree.load($0, $1) }
                watch.loading = watch.loadAfter != nil
                if !watch.loading && tree.rows[""]?.inode != watch.location.inode { throw DiskError.storage }
            } catch DiskError.limit {
                throw DiskError.limit
            } catch {
                recover(watch, "Rebuilding the disk index.")
            }
            return
        }
        if !tree.busy, let (path, recursive) = watch.batch.popFirst() {
            if let last = tree.expensive[path], now - last < 30 && !recursive {
                watch.batch[path] = false
                watch.blockedUntil = last + 30
                watch.health = .stale
                watch.reason = "This folder is changing rapidly. Waiting to check it again."
                watch.epoch = UUID()
                publish(watch)
                return
            }
            tree.request(path, recursive: recursive)
        }
        if tree.busy {
            try tree.slice(record: watch.health == .live, samples: {
                hot.observe($0, id: id, now: now)
            }, moved: { path in
                if watch.batch[path] != nil {
                    return
                } else if self.pendingCount < 4096 {
                    watch.batch[path] = false
                    self.peakQueueDepth = max(self.peakQueueDepth, self.pendingCount)
                } else {
                    self.recover(watch, "Reconciling a large move.")
                }
            })
            if tree.dirty.count >= 512 { save(watch, cursor: nil) }
            return
        }
        if watch.historyDeadline != nil {
            recover(watch, "Event history unavailable. Checking the folder again.")
            return
        }
        if watch.health != .live {
            if !watch.pending.isEmpty {
                takeBatch(watch)
                watch.settle = nil
                return
            }
            if watch.settle == nil {
                watch.stream?.flush()
                watch.settle = now + 0.5
                return
            }
        }
        try watch.location.verify()
        guard let total = tree.rows[""]?.total, total >= 0 else { throw DiskError.transient }
        let relocations = try tree.relocations()
        save(watch, cursor: watch.batchCursor)
        let time = Date()
        let live = watch.health == .live
        let delta = live ? total - watch.published : 0
        let changes: [DiskChange] = live ? tree.changes.compactMap { path, entry in
            guard entry.bytes != 0 || entry.files != 0 else { return nil }
            return DiskChange(relativePath: path, deltaBytes: entry.bytes, time: time,
                              movedOrAdded: entry.added, directBytes: tree.rows[path]?.direct,
                              fileCountDelta: entry.files, largestFiles: entry.largest)
        } : []
        watch.published = total
        watch.updated = time
        watch.active = false
        watch.settle = nil
        watch.health = .live
        watch.reason = nil
        watch.diagnostics.scanSeconds = now - watch.started
        watch.diagnostics.detailTruncated = tree.truncated
        tree.changes.removeAll()
        tree.truncated = false
        publish(watch, delta: delta, changes: changes, relocations: live ? relocations : [])
        for ancestor in watches.values where ancestor.nested.contains(id) && ancestor.health == .live {
            publish(ancestor)
        }
    }

    func takeBatch(_ watch: Watch) {
        watch.batch = watch.pending
        watch.pending = [:]
        watch.due = .infinity
        watch.batchCursor = watch.cursor
        if watch.batch.values.contains(true) && watch.health == .live {
            watch.health = .stale
            watch.reason = "Checking a subtree after a combined event."
            watch.diagnostics.reconciliations += 1
            watch.epoch = UUID()
            publish(watch)
        }
    }

    func save(_ watch: Watch, cursor: UInt64?) {
        let tree = watch.traversal
        do { try index?.save(watch.root.id, dirty: tree.dirty, rows: tree.rows, cursor: cursor) }
        catch { storageFailure() }
        tree.dirty.removeAll(keepingCapacity: true)
    }
}
