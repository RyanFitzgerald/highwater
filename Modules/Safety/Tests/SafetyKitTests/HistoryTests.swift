import Foundation
import Testing
@testable import SafetyKit

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let day: TimeInterval = 86_400

private func temporaryStore(_ body: (URL) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try body(dir.appendingPathComponent("history.sqlite"))
}

private func metric(_ t: Double, _ value: Int64, epoch: Int = 1, id: String = "A") -> Metric {
    Metric(scopeID: id, kind: "disk", at: now.addingTimeInterval(t), value: value, epoch: epoch)
}

private func sampleIncident(_ id: String = "A", resolved: Bool = false) throws -> Incident {
    var engine = AlertEngine()
    let opened = engine.evaluate(Signal(.trigger, severity: .warning, measured: 1), family: "growth",
                                 scopeID: id, at: now, uptime: 0)
    if !resolved { return try #require(opened.incident) }
    let closed = engine.evaluate(Signal(.recover), family: "growth", scopeID: id, at: now, uptime: 1)
    return try #require(closed.incident)
}

@Test func historyRestartAndClear() throws {
    try temporaryStore { url in
        let incident = try sampleIncident()
        let mark = Mark(at: now, projects: ["A": 30], volumes: ["home": 50])
        do {
            let store = try HistoryStore(url: url)
            try store.record([metric(1, 2), metric(2, 5), metric(59, 3), metric(4, 1)])
            try store.save(mark)
            try store.save(incident)
        }
        let store = try HistoryStore(url: url)
        let points = try store.series(scopeID: "A", kind: "disk", from: now, to: now.addingTimeInterval(60))
        let point = try #require(points.first)
        #expect(point.minimum == 1)
        #expect(point.maximum == 5)
        #expect(point.last == 3)
        #expect(point.count == 4)
        #expect(point.coverage == .live)
        #expect(try store.mark(at: now) == mark)
        #expect(try store.incidents(since: now) == [incident])
        let stats = try store.diagnostics()
        #expect(stats.totalBytes > 0)
        #expect(!stats.overBudget)
        #expect(!stats.detailLimited)
        try store.clearHistory()
        #expect(try store.incidents().isEmpty)
        #expect(try store.mark(at: now) == nil)
        #expect(try store.series(scopeID: "A", kind: "disk", from: now, to: now).isEmpty)
    }
}

@Test func rollbackOnInvalidBatch() throws {
    try temporaryStore { url in
        let store = try HistoryStore(url: url)
        try store.record([metric(0, 33)])
        #expect(throws: HistoryError.invalidInput) {
            try store.record([metric(0, 88), metric(1, 66, id: "bad\u{0}key")])
        }
        let bucket = try #require(store.series(scopeID: "A", kind: "disk", from: now, to: now).first)
        #expect(bucket.count == 1)
        #expect(bucket.last == 33)
        #expect(throws: HistoryError.invalidInput) {
            try store.record(Array(repeating: metric(0, 1), count: 257))
        }
    }
}

@Test func markReplacementAndProjectPurge() throws {
    try temporaryStore { url in
        let store = try HistoryStore(url: url)
        try store.save(Mark(at: now, projects: ["X": 20], volumes: [:]))
        try store.save(Mark(at: now, projects: ["A": 10, "B": 15], volumes: ["home": 9], epochs: ["A": 3]))
        try store.save(sampleIncident())
        try store.save(sampleIncident("B"))
        let changes = [45, -12].map {
            Metric(scopeID: "child", kind: "folderChange", at: now, value: Int64($0), epoch: 1, projectID: "A")
        }
        try store.record(changes + [metric(0, 2), metric(0, 4, id: "B")])
        #expect(try store.series(scopeID: "child", kind: "folderChange", from: now, to: now).first?.last == 33)
        try store.purge(projectID: "A")
        #expect(try store.series(scopeID: "child", kind: "folderChange", from: now, to: now).isEmpty)
        #expect(try store.series(scopeID: "A", kind: "disk", from: now, to: now).isEmpty)
        #expect(try store.series(scopeID: "B", kind: "disk", from: now, to: now).count == 1)
        #expect(try store.mark(at: now) == Mark(at: now, projects: ["B": 15], volumes: ["home": 9]))
        #expect(try store.incidents().map(\.scopeID) == ["B"])
    }
}

@Test func rollupsAndRetention() throws {
    try temporaryStore { url in
        let store = try HistoryStore(url: url)
        let until = now.addingTimeInterval(4000)
        try store.record([metric(0, 2), metric(61, 9), metric(120, 1, epoch: 2), metric(900, 5)])
        try store.save(Mark(at: now, projects: ["A": 1], volumes: [:]))
        try store.save(sampleIncident())
        try store.save(sampleIncident("B", resolved: true))
        let reduced = try store.series(scopeID: "A", kind: "disk", from: now, to: until, limit: 1)
        #expect(reduced.count == 1)
        #expect(reduced.first?.coverage == .partial)
        #expect(reduced.first?.count == 4)
        try store.maintain(at: now.addingTimeInterval(2 * day))
        let old = try store.series(scopeID: "A", kind: "disk", from: now, to: until)
        #expect(old.count == 2)
        #expect(old.first?.count == 3)
        #expect(old.first?.maximum == 9)
        #expect(old.first?.last == 1)
        #expect(old.first?.resolutionSeconds == 900)
        #expect(old.first?.coverage == .partial)
        try store.maintain(at: now.addingTimeInterval(8 * day))
        #expect(try store.series(scopeID: "A", kind: "disk", from: now, to: until).isEmpty)
        #expect(try store.mark(at: now) == nil)
        #expect(try store.incidents().count == 2)
        try store.maintain(at: now.addingTimeInterval(15 * day))
        #expect(try store.incidents().map(\.scopeID) == ["A"])
    }
}

@Test func lowSpacePreservesEvidence() throws {
    try temporaryStore { url in
        let store = try HistoryStore(url: url, softLimitBytes: 64 * 1024, hardLimitBytes: 512 * 1024)
        let mark = Mark(at: now, projects: ["A": 100], volumes: [:])
        try store.save(mark)
        try store.save(sampleIncident())
        #expect(throws: HistoryError.detailLimited) { try store.record([metric(0, 1)]) }
        let status = try store.diagnostics()
        #expect(status.detailLimited)
        #expect(status.writesPaused)
        #expect(try store.incidents().first?.isActive == true)
        #expect(try store.mark(at: now) == mark)
        var volume = VolumeRule()
        #expect(volume.observe(availableBytes: gib, at: 0, epoch: 0).signal.severity == .critical)
    }
}

@Test func corruptStoreFailsClosed() throws {
    try temporaryStore { url in
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(repeating: 0x44, count: 1024)
        try data.write(to: url)
        #expect(throws: HistoryError.self) { try HistoryStore(url: url) }
        #expect(try Data(contentsOf: url) == data)
    }
}

@Test func interruptedRemovalResumesOnOpen() throws {
    try temporaryStore { url in
        do {
            let store = try HistoryStore(url: url)
            try store.record((0..<200).map { metric(Double($0 * 60), Int64($0)) })
            try store.save(sampleIncident("B"))
            try store.save(Mark(at: now, projects: ["A": 10, "B": 4], volumes: [:]))
        }
        // Simulate termination immediately after the journal entry commits.
        do {
            let path = try #require(realpath(url.path, nil))
            defer { free(path) }
            let db = try SQLite(url: URL(fileURLWithPath: String(cString: path)))
            try db.execute("INSERT INTO flags VALUES('purge:A')")
        }
        let reopened = try HistoryStore(url: url)
        #expect(try reopened.mark(at: now)?.projects == ["B": 4])
        #expect(try reopened.incidents().map(\.scopeID) == ["B"])
        let points = try reopened.series(scopeID: "A", kind: "disk", from: now, to: now.addingTimeInterval(day))
        #expect(points.isEmpty)
    }
}

@Test func fullDatabaseRejectsExtraWritesAndPreservesMark() throws {
    try temporaryStore { url in
        let store = try HistoryStore(url: url, softLimitBytes: 128 * 1024, hardLimitBytes: 256 * 1024)
        let mark = Mark(at: now, projects: ["A": 1], volumes: [:])
        try store.save(mark)
        let first = try sampleIncident()
        try store.save(first)
        var full = false
        for i in 0..<12 {
            var engine = AlertEngine()
            let signal = Signal(.trigger, severity: .warning, reason: String(repeating: "a", count: 32 * 1024))
            let result = engine.evaluate(signal, family: "growth", scopeID: String(i), at: now, uptime: 0)
            do { try store.save(try #require(result.incident)) }
            catch HistoryError.sqlite(13) { full = true; break }
        }
        #expect(full)
        #expect(try store.mark(at: now) == mark)
        #expect(try store.incident(id: first.id) == first)
        try store.clearHistory()
        #expect(try store.incidents().isEmpty)
    }
}

@Test func folderChangesSumAcrossMinutesAndRejectOverflow() throws {
    try temporaryStore { url in
        let store = try HistoryStore(url: url)
        let values: [Int64] = [30, -8, 2]
        try store.record(values.enumerated().map { index, value in
            Metric(scopeID: "F", kind: "folderChange", at: now.addingTimeInterval(Double(index * 60)),
                   value: value, epoch: 1, projectID: "A")
        })
        let end = now.addingTimeInterval(180)
        #expect(try store.series(scopeID: "F", kind: "folderChange", from: now, to: end, limit: 1).first?.last == 24)
        #expect(throws: HistoryError.invalidInput) {
            try store.record([Metric(scopeID: "F", kind: "folderChange", at: now, value: Int64.max,
                                     epoch: 1, projectID: "A")])
        }
        #expect(try store.series(scopeID: "F", kind: "folderChange", from: now, to: end).first?.last == 30)
    }
}

@Test func preserveForecastEvidenceAcrossRestart() throws {
    try temporaryStore { url in
        var rule = VolumeRule()
        var engine = AlertEngine()
        for i in 0..<5 { _ = rule.observe(availableBytes: (33 - Int64(i)) * gib, at: Double(i * 60), epoch: 1) }
        let result = rule.observe(availableBytes: 28 * gib, at: 300, epoch: 1)
        let alert = engine.evaluate(result.signal, family: "volume", scopeID: "home", at: now, uptime: 300)
        let item = try #require(alert.incident)
        do { try HistoryStore(url: url).save(item) }
        let reopened = try HistoryStore(url: url)
        let stored = try #require(try reopened.incident(id: item.id))
        #expect(stored.evidence == .volume(reserveBytes: 10 * gib, fastLossBytes: nil, minutesToReserve: 18))
    }
}

@Test func replayRecoveredIncidentAfterExitAndRestart() throws {
    try temporaryStore { url in
        let owner = UUID()
        let worker = UUID()
        let lead = Contributor(id: worker, project: owner, assignment: .directory,
                               bytes: 8_600_000_000, change: 5_100_000_000, cpuPercent: 101, since: now)
        var event = HistoryEvent(.alert, at: now, coverage: .partial)
        event.family = .pressure
        event.startedAt = now
        event.peakAt = now
        event.memoryBytes = 43_700_000_000
        event.swapBytes = 3_200_000_000
        event.contributors = [lead]
        let exit = HistoryEvent(.exitObserved, at: now.addingTimeInterval(180), project: owner, subject: worker)
        let end = now.addingTimeInterval(240)
        let recovery = HistoryEvent(.recovery, at: end, subject: event.id)
        do {
            let store = try HistoryStore(url: url)
            try store.recordEvents([event, exit])
            event.recoveredAt = end
            try store.recordEvents([event, recovery])
        }
        let store = try HistoryStore(url: url)
        #expect(try store.events() == [recovery, exit, event])
        #expect(try store.events(limit: 1, offset: 2).first?.duration == 240)
        #expect(try store.events(from: now, to: now).first?.contributors == [lead])
        try store.purge(projectID: owner.uuidString)
        #expect(try store.events().map(\.kind) == [.recovery, .alert])
        #expect(try store.events().last?.contributors.isEmpty == true)
        try store.clearHistory()
        #expect(try store.events().isEmpty)
    }
}

@Test func eventRetentionAndContinuity() throws {
    try temporaryStore { url in
        let store = try HistoryStore(url: url)
        let kinds: [HistoryEvent.Kind] = [.reading, .summary, .mark, .runStarted, .alert, .window, .gap]
        try store.recordEvents(kinds.map { HistoryEvent($0, at: now) })
        try store.maintain(at: now.addingTimeInterval(day))
        #expect(try store.events().count == 6)
        try store.maintain(at: now.addingTimeInterval(8 * day))
        #expect(try Set(store.events().map(\.kind)) == [.runStarted, .alert, .window])
        try store.maintain(at: now.addingTimeInterval(15 * day))
        #expect(try store.events().map(\.kind) == [.alert])
    }
    var series = SampleContinuity()
    #expect(series.observe(at: now, uptime: 0, epoch: 1, complete: true) == nil)
    #expect(series.observe(at: now.addingTimeInterval(10), uptime: 10, epoch: 1, complete: true) == nil)
    #expect(series.observe(at: now.addingTimeInterval(60), uptime: 15, epoch: 1, complete: true) != nil)
    #expect(series.observe(at: now.addingTimeInterval(65), uptime: 20, epoch: 2, complete: true) != nil)
    #expect(series.observe(at: now.addingTimeInterval(70), uptime: 25, epoch: 2, complete: false) != nil)
    #expect(series.observe(at: now.addingTimeInterval(75), uptime: 30, epoch: 2, complete: true) == nil)
    #expect(series.observe(at: now.addingTimeInterval(120), uptime: 75, epoch: 2, complete: true) != nil)
}

@Test func migrateLegacyBackupAfterInterruptedUpgrade() throws {
    try temporaryStore { url in
        let mark = Mark(at: now, projects: ["A": 32], volumes: [:])
        try HistoryStore(url: url).save(mark)
        let path = try #require(realpath(url.path, nil))
        defer { free(path) }
        let resolved = URL(fileURLWithPath: String(cString: path))
        do {
            let db = try SQLite(url: resolved)
            try db.execute("DROP TABLE events")
            try db.execute("PRAGMA user_version=1")
            try db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        }
        let backup = url.appendingPathExtension("backup")
        try FileManager.default.copyItem(at: url, to: backup)
        do {
            let db = try SQLite(url: resolved)
            try db.execute("BEGIN IMMEDIATE")
            try db.execute("CREATE TABLE events (interrupted TEXT)")
            try db.execute("PRAGMA user_version=2")
            // Closing without a commit must roll back the entire migration.
        }
        for source in [url, backup] {
            let store = try HistoryStore(url: source)
            #expect(try store.mark(at: now) == mark)
            try store.recordEvents([HistoryEvent(.mark, at: now)])
            #expect(try store.events().count == 1)
        }
        do {
            let db = try SQLite(url: resolved)
            try db.execute("PRAGMA user_version=99")
        }
        #expect(throws: HistoryError.unsupportedSchema) { try HistoryStore(url: url) }
        let db = try SQLite(url: resolved)
        #expect(try db.scalar("SELECT count(*) FROM checkpoint") == 1)
    }
}

@Test func eventBudgetPausesWithoutDroppingOpenIncident() throws {
    try temporaryStore { url in
        let store = try HistoryStore(url: url, softLimitBytes: 64 << 10, hardLimitBytes: 512 << 10)
        let item = try sampleIncident()
        try store.save(item)
        #expect(throws: HistoryError.detailLimited) { try store.recordEvents([HistoryEvent(.reading, at: now)]) }
        #expect(try store.incident(id: item.id) == item)
        #expect(try store.diagnostics().totalBytes <= 512 << 10)
    }
}

@Test func replayIncludesOpenAlertsSkipsCorruptRowsAndExpiresBacklog() throws {
    try temporaryStore { url in
        let store = try HistoryStore(url: url)
        var open = HistoryEvent(.alert, at: now)
        open.memoryBytes = 43_700_000_000
        let original = HistoryEvent(.summary, at: now)
        let bad = HistoryEvent(.mark, at: now.addingTimeInterval(1))
        try store.recordEvents([open, original, bad])
        for i in 0..<9 {
            try store.recordEvents((0..<256).map {
                HistoryEvent(.swap, at: now.addingTimeInterval(Double(2 + 256 * i + $0)))
            })
        }
        let path = try #require(realpath(url.path, nil))
        defer { free(path) }
        let db = try SQLite(url: URL(fileURLWithPath: String(cString: path)))
        try db.execute("UPDATE events SET payload='{' WHERE id=?", [.text(bad.id.uuidString)])
        let end = now.addingTimeInterval(day)
        let replay = try store.replay(at: end)
        #expect(replay.contains(open))
        #expect(replay.contains(original))
        let timeline = try store.timeline(from: now, to: end, at: end, includeProcesses: false)
        #expect(timeline.truncated)
        #expect(timeline.rows.contains(original))
        #expect(try store.events(from: now, to: now.addingTimeInterval(1)).count == 2)
        try store.maintain(at: now.addingTimeInterval(day * 8))
        #expect(try store.events() == [open])
    }
}

@Test func expectedServiceRetainsOnlyNumericEvidenceAfterRestart() throws {
    try temporaryStore { url in
        var engine = AlertEngine()
        let evidence = Evidence.listeners(ports: [3000, 3010], truncated: false)
        let opened = engine.evaluate(
            Signal(.trigger, severity: .warning, measured: 2, threshold: 2, evidence: evidence),
            family: "Duplicate service", scopeID: "A", at: now, uptime: 0, projectID: "A")
        let item = try #require(opened.incident)
        var restored = AlertEngine(restoring: [item])
        #expect(restored.markExpected(id: item.id, at: now) == nil)
        let decision = engine.markExpected(id: item.id, at: now.addingTimeInterval(5))
        let closed = try #require(decision)
        #expect(closed.state == .resolved && closed.acknowledged)
        #expect(engine.markExpected(id: item.id, at: now) == nil)
        #expect(engine.active.isEmpty)
        do {
            let store = try HistoryStore(url: url)
            try store.save(item)
            try store.save(closed)
        }
        let store = try HistoryStore(url: url)
        let entries = try store.incidents()
        #expect(entries == [closed])
        #expect(entries.first?.evidence == evidence)
        #expect(AlertEngine(restoring: entries).active.isEmpty)
        try store.purge(projectID: "A")
        #expect(try store.incidents().isEmpty)
    }
}
