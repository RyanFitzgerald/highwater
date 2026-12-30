import Foundation
import RunBridge

enum Wire {
    static var directory: String {
        if let value = ProcessInfo.processInfo.environment["HW_TEST_INSTANCE"], let id = UUID(uuidString: value) {
            return testDirectory(id)
        }
        return "/private/tmp/highwater-\(getuid())"
    }
    static func testDirectory(_ id: UUID) -> String {
        "/private/tmp/highwater-test-\(getuid())-\(id.uuidString)"
    }
    static let cap = 16 * 1024
    static func deadline(milliseconds: UInt64) -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + milliseconds * 1_000_000
    }

    enum Operation: String, Codable { case register, status, runs, agent }
    struct Request: Codable {
        var schemaVersion = 1
        let operation: Operation
        var memoryBytes: Int64?
        var diskGrowthBytes: Int64?
        var cursor: Int?
        var limit: Int?
        var agent: AgentRequest?
        var bindingProof: UUID?
    }

    struct Row: Codable {
        let projectID: String
        var runID: String?
        var state: RunState?
        var durationSeconds: Int?
        var observedWorkerCount: Int?
        var survivorCount: Int?
        var overlapCount: Int?
        var memoryLimitBytes: Int64?
        var diskGrowthLimitBytes: Int64?
        var startingSampleAgeSeconds: Int?
        var peakMemoryBytes: Int64?
        var memoryBytes: Int64?
        var projectDiskBytes: Int64?
        var projectDiskDeltaBytes: Int64?
        var peakProjectDiskGrowthBytes: Int64?
        var survivorBytes: Int64?
        var outboundBytes: Int64?
        var coverage: String
        var activeIncidents: [RunIssue]
    }

    struct Page: Codable {
        var schemaVersion = 1
        var observedAt: String = Date().ISO8601Format()
        var coverage = "live"
        var rows: [Row] = []
        var nextCursor: Int?
        var truncated = false

        // Omitted metrics and a measured zero must be distinguishable in scripts.
        func data() throws -> Data {
            let data = try JSONEncoder().encode(self)
            var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            var rows = json["rows"] as! [[String: Any]]
            for i in rows.indices {
                let fields = rows[i]["runID"] == nil ? ["projectDiskBytes"] :
                    ["peakMemoryBytes", "memoryBytes", "projectDiskDeltaBytes", "peakProjectDiskGrowthBytes",
                     "survivorBytes", "outboundBytes", "memoryLimitBytes", "diskGrowthLimitBytes", "startingSampleAgeSeconds"]
                for key in fields where rows[i][key] == nil { rows[i][key] = NSNull() }
            }
            json["rows"] = rows
            return try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
        }
    }

    static func read(_ fd: Int32, deadline: UInt64) -> Data? {
        var data = Data(count: cap)
        let size = data.withUnsafeMutableBytes {
            hw_run_read(fd, $0.baseAddress, $0.count, deadline)
        }
        guard size > 0 else { return nil }
        data.count = Int(size)
        return data
    }

    static func send(_ data: Data, fd: Int32, deadline: UInt64) -> Bool {
        data.withUnsafeBytes { hw_run_write(fd, $0.baseAddress, $0.count, deadline) }
    }

    static func request(_ request: Request, directory: String, deadline: UInt64) -> Page? {
        let fd = hw_run_connect(directory, deadline)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard let data = try? JSONEncoder().encode(request), send(data, fd: fd, deadline: deadline),
              let response = read(fd, deadline: deadline),
              let page = try? JSONDecoder().decode(Page.self, from: response),
              page.schemaVersion == 1, page.rows.count <= 20 else { return nil }
        return page
    }
}

extension RunMonitor {
    func page(_ request: Wire.Request) -> Wire.Page? {
        lock.withLock {
            let offset = request.cursor ?? 0
            let limit = request.limit ?? 20
            let runs = request.operation == .runs
            let count = runs ? records.count : projects.count
            guard (0...count).contains(offset), (1...20).contains(limit) else { return nil }
            var page = Wire.Page()
            let now = system.uptime()
            let date = Date()
            for i in offset..<min(offset + limit, count) {
                if runs {
                    let summary = records[count - 1 - i].summary(at: date, now: now)
                    let partial = summary.partial || summary.diskDeltaBytes == nil
                    let row = Wire.Row(projectID: alias(summary.projectID), runID: summary.id,
                        state: summary.state, durationSeconds: Int(summary.duration),
                        observedWorkerCount: summary.observedWorkerCount, survivorCount: summary.survivors.count,
                        overlapCount: summary.overlaps.count, memoryLimitBytes: summary.memoryLimitBytes,
                        diskGrowthLimitBytes: summary.diskLimitBytes, startingSampleAgeSeconds: summary.startingSampleAge.map(Int.init),
                        peakMemoryBytes: summary.peakMemoryBytes, memoryBytes: summary.memoryBytes,
                        projectDiskDeltaBytes: summary.diskDeltaBytes, peakProjectDiskGrowthBytes: summary.peakDiskGrowthBytes,
                        survivorBytes: summary.survivorBytes, outboundBytes: summary.outboundBytes,
                        coverage: partial ? "partial" : "live", activeIncidents: summary.issues)
                    page.rows.append(row)
                } else {
                    let id = projects[i].id
                    let bytes = readings[id]?.bytes
                    let issues = Set(records.filter { $0.projectID == id }.flatMap(\.issues))
                    page.rows.append(Wire.Row(projectID: alias(id), projectDiskBytes: bytes,
                        coverage: bytes == nil ? "partial" : "live",
                        activeIncidents: issues.sorted { $0.rawValue < $1.rawValue }))
                }
            }
            if page.rows.contains(where: { $0.coverage != "live" }) { page.coverage = "partial" }
            if offset + page.rows.count < count {
                page.nextCursor = offset + page.rows.count
                page.truncated = true
            }
            return page
        }
    }

    private func alias(_ id: String) -> String {
        "project-" + String(UInt(bitPattern: id.hashValue), radix: 16)
    }
}
