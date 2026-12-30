import Foundation

/// One SQLite writer. Call this synchronous API from a background queue.
/// All access to the connection is serialized, including maintenance and reads.
public final class HistoryStore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Highwater.SafetyKit.History", qos: .utility)
    private let db: SQLite
    private let url: URL
    private let soft: Int64
    private let hard: Int64
    private let day: TimeInterval = 86_400

    public init(url: URL, softLimitBytes: Int64 = 96 << 20, hardLimitBytes: Int64 = 128 << 20) throws {
        guard url.isFileURL, softLimitBytes > 0, hardLimitBytes >= 256 * 1024,
              hardLimitBytes > softLimitBytes else { throw HistoryError.invalidInput }
        self.soft = softLimitBytes
        self.hard = hardLimitBytes
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Foundation can shorten /private/var back to the /var symlink. SQLite NOFOLLOW
        // checks every component, so resolve the existing parent with realpath.
        guard let parent = realpath(directory.path, nil) else { throw HistoryError.sqlite(14) }
        defer { free(parent) }
        self.url = URL(fileURLWithPath: String(cString: parent)).appendingPathComponent(url.lastPathComponent)
        db = try SQLite(url: self.url)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: self.url.path)
        try db.configure(maxBytes: hardLimitBytes)
        // Complete interrupted privacy operations before serving history.
        for job in try db.rows("SELECT name FROM flags WHERE name='clear' OR name LIKE 'purge:%'", read: { $0.string(0) }) {
            try finishRemoval(job)
        }
    }

    /// Commit both resolutions together. On an error no partial metric batch is visible.
    public func record(_ metrics: [Metric]) throws {
        guard !metrics.isEmpty else { return }
        guard metrics.count <= 256 else { throw HistoryError.invalidInput }
        try queue.sync {
            if try status().writesPaused {
                try relievePressure()
                if try status().writesPaused { throw HistoryError.detailLimited }
            }
            try db.transaction {
                for metric in metrics {
                    guard metric.scopeID.utf8.count <= 512, metric.kind.utf8.count <= 64,
                          (metric.projectID?.utf8.count ?? 0) <= 512 else { throw HistoryError.invalidInput }
                    try insert(metric, resolution: 60)
                    if metric.kind != "folderChange" { try insert(metric, resolution: 900) }
                }
            }
            if try status().writesPaused { try relievePressure() }
        }
    }

    private func insert(_ metric: Metric, resolution: Int64) throws {
        let seconds = metric.at.timeIntervalSince1970
        guard seconds.isFinite, abs(seconds) < 1e12 else { throw HistoryError.invalidInput }
        let start = Int64(floor(seconds / Double(resolution))) * resolution
        let parameters: [Parameter] = [
            .text(metric.scopeID), .text(metric.kind), .number(resolution), .number(start),
            .optional(metric.projectID), .number(metric.value), .date(metric.at),
            .number(Int64(metric.epoch)), .text(metric.coverage.rawValue)
        ]
        try db.execute("""
            INSERT INTO metrics VALUES(?1,?2,?3,?4,?5,?6,?6,?6,?7,1,?8,?9)
            ON CONFLICT(scope,kind,resolution,start) DO UPDATE SET
                project=coalesce(excluded.project,project),
                minimum=min(minimum,excluded.minimum), maximum=max(maximum,excluded.maximum),
                last=CASE WHEN kind='folderChange' THEN last+excluded.last
                          WHEN excluded.observed>=observed THEN excluded.last ELSE last END,
                observed=max(observed,excluded.observed), samples=samples+1,
                coverage=CASE WHEN epoch=excluded.epoch AND coverage=excluded.coverage
                              THEN coverage ELSE 'partial' END
            """, parameters)
        if metric.kind == "folderChange" {
            guard try db.scalar("""
                SELECT typeof(last)='integer' FROM metrics
                WHERE scope=? AND kind=? AND resolution=? AND start=?
                """, Array(parameters.prefix(4))) == 1 else { throw HistoryError.invalidInput }
        }
    }

    /// Bucket starts in [from, to]. Fetch coarse data only before the first retained fine bucket.
    public func series(scopeID: String, kind: String, from: Date, to: Date, limit: Int = 600) throws -> [MetricBucket] {
        guard from <= to, limit > 0 else { return [] }
        return try queue.sync {
            let start = max(from, to.addingTimeInterval(-7 * day))
            let params: [Parameter] = [.text(scopeID), .text(kind), .date(start), .date(to)]
            let points = try db.rows("""
                SELECT start,minimum,maximum,last,samples,coverage,resolution,epoch FROM metrics
                WHERE scope=?1 AND kind=?2 AND start BETWEEN ?3 AND ?4 AND
                (resolution=60 OR (resolution=900 AND start+900 <= coalesce((
                    SELECT min(start) FROM metrics WHERE scope=?1 AND kind=?2 AND resolution=60
                ),?4+900)))
                ORDER BY start LIMIT 10081
                """, params) { row -> MetricBucket in
                guard let coverage = Coverage(rawValue: row.string(5)) else { throw HistoryError.corruptRow }
                return MetricBucket(start: Date(timeIntervalSince1970: Double(row.number(0))),
                                    minimum: row.number(1), maximum: row.number(2), last: row.number(3),
                                    count: Int(row.number(4)), coverage: coverage,
                                    resolutionSeconds: Int(row.number(6)), epoch: Int(row.number(7)))
            }
            let width = min(2048, limit)
            guard points.count > width else { return points }
            var output: [MetricBucket] = []
            for i in 0..<width {
                let lower = i * points.count / width
                let upper = (i + 1) * points.count / width
                let group = try points[(lower + 1)..<upper].reduce(points[lower]) {
                    try $0.merging($1, sum: kind == "folderChange")
                }
                output.append(group)
            }
            return output
        }
    }

    public func recordEvents(_ events: [HistoryEvent]) throws {
        guard !events.isEmpty else { return }
        guard events.count <= 256 else { throw HistoryError.invalidInput }
        try queue.sync {
            if try status().writesPaused {
                try relievePressure()
                if try status().writesPaused { throw HistoryError.detailLimited }
            }
            try db.transaction {
                for event in events { try writeEvent(event) }
            }
            if try status().writesPaused { try relievePressure() }
        }
    }

    private func writeEvent(_ event: HistoryEvent) throws {
        guard event.contributors.count <= 5, event.at.timeIntervalSince1970.isFinite,
              event.contributors.allSatisfy({ $0.bytes >= 0 }) else { throw HistoryError.invalidInput }
        let tier: Int64
        switch event.kind {
        case .processObserved, .exitObserved, .footprint: tier = 1
        case .reading, .summary: tier = 2
        default: tier = 0
        }
        try db.execute("""
            INSERT OR REPLACE INTO events(id,observed,expires,project,optional,payload) VALUES(?,?,?,?,?,?)
            """, [.text(event.id.uuidString), .date(event.at), .date(event.expires),
                  .optional(event.project?.uuidString), .number(tier), try payload(event)])
    }

    public func events(from: Date = .distantPast, to: Date = .distantFuture,
                       limit: Int = 256, offset: Int = 0) throws -> [HistoryEvent] {
        guard from <= to, limit > 0, offset >= 0 else { return [] }
        return try queue.sync {
            try db.rows("""
                SELECT payload FROM events WHERE observed BETWEEN ? AND ?
                ORDER BY observed DESC,id LIMIT ? OFFSET ?
                """, [.date(from), .date(to), .number(Int64(min(2048, limit))), .number(Int64(offset))]) {
                try? $0.decode(0, as: HistoryEvent.self)
            }.compactMap { $0 }
        }
    }

    /// Separate points and event tiers so a burst of process activity cannot hide the chart.
    public func timeline(from: Date, to: Date, at now: Date, includeProcesses: Bool)
        throws -> (rows: [HistoryEvent], truncated: Bool) {
        try queue.sync {
            var events = [HistoryEvent]()
            var truncated = false
            for (tier, limit) in [(0, 2048), (2, 2304), (1, includeProcesses ? 1024 : 0)] where limit > 0 {
                let page = try db.rows("""
                    SELECT payload FROM events WHERE optional=? AND expires>? AND observed BETWEEN ? AND ?
                    ORDER BY observed DESC,id LIMIT ?
                    """, [.number(Int64(tier)), .date(now), .date(from), .date(to), .number(Int64(limit + 1))]) {
                    try? $0.decode(0, as: HistoryEvent.self)
                }
                if page.count > limit || page.contains(where: { $0 == nil }) { truncated = true }
                events += page.prefix(limit).compactMap { $0 }
            }
            return (events.sorted { $0.at > $1.at }, truncated)
        }
    }

    /// Keep a busy process census from crowding older alerts and summary samples out of replay.
    public func replay(at now: Date) throws -> [HistoryEvent] {
        try queue.sync {
            // Unresolved alerts use distantFuture. Never apply the replay limit to them.
            var events = try db.rows("SELECT payload FROM events WHERE expires=?", [.date(.distantFuture)]) {
                try? $0.decode(0, as: HistoryEvent.self)
            }.compactMap { $0 }
            for (tier, limit) in [(0, 2048), (1, 1024), (2, 2304)] {
                events += try db.rows("""
                    SELECT payload FROM events WHERE optional=? AND expires>? AND expires<? AND observed<=?
                    ORDER BY observed DESC,id LIMIT ?
                    """, [.number(Int64(tier)), .date(now), .date(.distantFuture), .date(now), .number(Int64(limit))]) {
                    try? $0.decode(0, as: HistoryEvent.self)
                }.compactMap { $0 }
            }
            return events.sorted { $0.at > $1.at }
        }
    }

    public func save(_ incident: Incident) throws {
        try queue.sync {
            try db.execute("""
                INSERT OR REPLACE INTO incidents(id,scope,project,seen,open,payload) VALUES(?,?,?,?,?,?)
                """, [.text(incident.id), .text(incident.scopeID), .optional(incident.projectID),
                      .date(incident.lastSeen), .number(incident.isActive ? 1 : 0), try payload(incident)])
        }
    }

    public func incidents(since: Date = .distantPast, limit: Int = 256) throws -> [Incident] {
        try queue.sync {
            try db.rows("SELECT payload FROM incidents WHERE open=1 OR seen>=? ORDER BY open DESC,seen DESC,id LIMIT ?",
                        [.date(since), .number(Int64(min(max(limit, 0), 1024)))]) {
                try $0.decode(0, as: Incident.self)
            }
        }
    }

    public func incident(id: String) throws -> Incident? {
        try queue.sync {
            try db.rows("SELECT payload FROM incidents WHERE id=?", [.text(id)]) {
                try $0.decode(0, as: Incident.self)
            }.first
        }
    }

    public func save(_ mark: Mark) throws {
        try queue.sync { try writeMark(mark) }
    }

    private func writeMark(_ mark: Mark) throws {
        guard mark.projects.count + mark.volumes.count <= 1024, mark.epochs.count <= 1024,
              mark.projects.values.allSatisfy({ $0 >= 0 }), mark.volumes.values.allSatisfy({ $0 >= 0 })
        else { throw HistoryError.invalidInput }
        try db.execute("INSERT OR REPLACE INTO checkpoint VALUES(1,?,?)", [.date(mark.at), try payload(mark)])
    }

    private func payload<T: Encodable>(_ value: T) throws -> Parameter {
        let data = try JSONEncoder().encode(value)
        guard data.count <= 128 * 1024 else { throw HistoryError.invalidInput }
        return .text(String(decoding: data, as: UTF8.self))
    }

    public func mark(at now: Date = Date()) throws -> Mark? {
        try queue.sync {
            try db.rows("SELECT payload FROM checkpoint WHERE at>? AND at<=?",
                        [.date(now.addingTimeInterval(-7 * day)), .date(now)]) {
                try $0.decode(0, as: Mark.self)
            }.first
        }
    }

    public func purge(projectID: String) throws {
        guard projectID.utf8.count <= 512 else { throw HistoryError.invalidInput }
        try remove("purge:" + projectID)
    }

    public func clearHistory() throws { try remove("clear") }

    private func remove(_ job: String) throws {
        try queue.sync {
            try db.execute("INSERT OR IGNORE INTO flags VALUES(?)", [.text(job)])
            try finishRemoval(job)
        }
    }

    private func finishRemoval(_ job: String) throws {
        let clear = job == "clear"
        let id = String(job.dropFirst("purge:".count))
        let filter = clear ? "" : "WHERE project=? OR scope=?"
        let params: [Parameter] = clear ? [] : [.text(id), .text(id)]
        let owner = UUID(uuidString: id)
        repeat {
            try db.execute("""
                DELETE FROM events WHERE rowid IN (
                    SELECT rowid FROM events \(clear ? "" : "WHERE project=?") LIMIT 64)
                """, clear ? [] : [.text(owner?.uuidString ?? id)])
        } while db.changedRows == 64
        if let owner, !clear {
            // Remove only the linked evidence from system-wide incidents.
            var cursor: Int64 = 0
            while true {
                let batch = try db.rows("""
                    SELECT rowid,payload FROM events WHERE rowid>? AND instr(payload,?)>0
                    ORDER BY rowid LIMIT 32
                    """, [.number(cursor), .text(owner.uuidString)]) {
                    ($0.number(0), try $0.decode(1, as: HistoryEvent.self))
                }
                guard let last = batch.last else { break }
                cursor = last.0
                try db.transaction {
                    for (row, entry) in batch {
                        var event = entry
                        event.removeContributors(for: owner)
                        try db.execute("UPDATE events SET payload=? WHERE rowid=?", [try payload(event), .number(row)])
                    }
                }
            }
        }
        for (table, batch) in [("metrics", 256), ("incidents", 32)] {
            repeat {
                try db.execute("""
                    DELETE FROM \(table) WHERE rowid IN (
                        SELECT rowid FROM \(table) \(filter) LIMIT \(batch))
                    """, params)
            } while db.changedRows == batch
        }
        try db.transaction {
            if clear {
                try db.execute("DELETE FROM checkpoint")
                try db.execute("DELETE FROM flags WHERE name='detailLimited'")
            } else if var mark = try db.rows("SELECT payload FROM checkpoint", read: {
                try $0.decode(0, as: Mark.self)
            }).first {
                mark.projects.removeValue(forKey: id)
                mark.epochs.removeValue(forKey: id)
                try writeMark(mark)
            }
            try db.execute("DELETE FROM flags WHERE name=?", [.text(job)])
        }
        try db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    /// Call at startup and on minute boundaries. Bound each expiry pass after a long absence.
    public func maintain(at now: Date = Date()) throws {
        try queue.sync {
            let fineCutoff = floor(now.addingTimeInterval(-day).timeIntervalSince1970 / 900) * 900
            let coarseCutoff = now.addingTimeInterval(-7 * day)
            try db.transaction {
                try db.execute("""
                    DELETE FROM metrics WHERE rowid IN (
                        SELECT rowid FROM metrics WHERE resolution=60 AND kind!='folderChange' AND start<? LIMIT 512)
                    """, [.real(fineCutoff)])
                try db.execute("""
                    DELETE FROM metrics WHERE rowid IN (
                        SELECT rowid FROM metrics WHERE resolution IN (60,900) AND start<? LIMIT 512)
                    """, [.date(coarseCutoff)])
                try db.execute("DELETE FROM checkpoint WHERE at<=?", [.date(coarseCutoff)])
                try db.execute("""
                    DELETE FROM incidents WHERE rowid IN (
                        SELECT rowid FROM incidents WHERE open=0 AND seen<? LIMIT 128)
                    """, [.date(now.addingTimeInterval(-14 * day))])
            }
            // Commit each batch independently to keep WAL growth bounded during catch-up.
            repeat {
                try db.execute("""
                    DELETE FROM events WHERE rowid IN (
                        SELECT rowid FROM events WHERE expires<=? ORDER BY expires LIMIT 256)
                    """, [.date(now)])
            } while db.changedRows == 256
            try db.execute("PRAGMA wal_checkpoint(PASSIVE)")
            if try status().writesPaused { try relievePressure() }
        }
    }

    private func relievePressure() throws {
        try db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        guard try status().writesPaused else { return }
        try db.execute("INSERT OR IGNORE INTO flags VALUES('detailLimited')")
        try db.execute("""
            DELETE FROM events WHERE rowid IN (
                SELECT rowid FROM events WHERE optional>0 ORDER BY optional,observed LIMIT 256)
            """)
        if db.changedRows > 0 {
            try db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            if try !status().writesPaused || db.scalar("SELECT 1 FROM events WHERE optional>0 LIMIT 1") != 0 {
                return
            }
        }
        for resolution in [60, 900] {
            try db.execute("""
                DELETE FROM metrics WHERE rowid IN (
                    SELECT rowid FROM metrics WHERE resolution=? ORDER BY start LIMIT 256)
                """, [.number(Int64(resolution))])
            try db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            if try !status().writesPaused { return }
            if try db.scalar("SELECT 1 FROM metrics WHERE resolution=? LIMIT 1", [.number(Int64(resolution))]) != 0 {
                return
            }
        }
    }

    public func diagnostics() throws -> HistoryDiagnostics {
        try queue.sync { try status() }
    }

    private func status() throws -> HistoryDiagnostics {
        let reusable = try db.scalar("PRAGMA freelist_count") * db.scalar("PRAGMA page_size")
        var total: Int64 = 0
        for suffix in ["", "-wal", "-shm", "-journal"] {
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path + suffix)
                total += (attrs[.size] as? NSNumber)?.int64Value ?? 0
            } catch CocoaError.fileReadNoSuchFile { continue }
        }
        let paused = total - reusable >= soft
        let limited = try db.scalar("SELECT count(*) FROM flags") > 0
        return HistoryDiagnostics(totalBytes: total, reusableBytes: reusable,
                                  detailLimited: limited || paused, overBudget: total > hard,
                                  writesPaused: paused, softLimitBytes: soft, hardLimitBytes: hard)
    }
}
