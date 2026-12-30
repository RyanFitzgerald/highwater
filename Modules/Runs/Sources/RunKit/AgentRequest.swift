import Foundation
import RunBridge

public struct AgentRequest: Codable, Sendable, Equatable {
  public enum Tool: String, Codable, CaseIterable, Sendable {
    case overview = "highwater_overview"
    case projects = "highwater_projects"
    case inspect = "highwater_inspect"
    case incidents = "highwater_incidents"
    case sessions = "highwater_sessions"
    case apps = "highwater_apps"
    case workers = "highwater_workers"
    case propose = "highwater_propose"
    case health = "highwater_health"
    case timeline = "highwater_timeline"
    case events = "highwater_events"
    case processes = "highwater_processes"
    case agents = "highwater_agents"
    case ports = "highwater_ports"
    case anomalies = "highwater_anomalies"
    case compareRuns = "highwater_compare_runs"
    case reclaim = "highwater_reclaim"
    case cleanupReview = "highwater_cleanup_review"
    case capacity = "highwater_capacity"
    case preflight = "highwater_preflight"
    case reservations = "highwater_reservations"
    case reserve = "highwater_reserve"
    case release = "highwater_release"
    case requestStatus = "highwater_request_status"
    case storage = "highwater_storage"
    case network = "highwater_network"
    case power = "highwater_power"

    public var isReadOnly: Bool {
      ![.propose, .cleanupReview, .reserve, .release].contains(self)
    }

    var arguments: (required: [String], optional: [String]) {
      let page = ["offset", "limit"]
      let demand = ["task", "memoryBytes", "diskBytes"]
      switch self {
      case .overview, .health, .capacity, .power: return ([], [])
      case .inspect: return (["project"], [])
      case .projects, .apps, .agents, .reservations: return ([], page)
      case .incidents, .sessions, .workers, .processes, .anomalies, .ports, .reclaim,
        .network, .storage, .timeline: return ([], page + ["project"])
      case .events: return ([], ["cursor", "limit"])
      case .compareRuns: return (["session", "baseline"], page)
      case .cleanupReview: return ([], ["project", "requestID"])
      case .preflight: return ([], demand + ["workers"])
      case .reserve:
        return (["workers", "requestID"], demand + ["ttlSeconds", "reservationID"])
      case .release: return (["reservationID", "requestID"], [])
      case .requestStatus: return (["requestID"], [])
      case .propose:
        return (["action"], ["project", "session", "worker", "gib", "memoryBytes", "diskBytes", "requestID"])
      }
    }
  }
  public enum Action: String, Codable, CaseIterable, Sendable {
    case stop = "stop_worker"
    case watch = "add_project"
    case mark = "mark_now"
    case memory = "memory_budget"
    case disk = "disk_growth_budget"
    case checkpoint = "run_checkpoint"
    case runMemory = "run_memory_budget"
    case runDisk = "run_disk_growth_budget"
  }
  public let tool: Tool
  public let project: String?
  public let action: Action?
  public let gib: Int?
  public let offset: Int?
  public let worker: String?
  public let session: String?
  public let baseline: String?
  public let cursor: String?
  public let limit: Int?
  public let task: String?
  public let workers: Int?
  public let memoryBytes: Int64?
  public let diskBytes: Int64?
  public let requestID: String?
  public let reservationID: String?
  public let ttlSeconds: Int?

  // Only the app's socket endpoint may attach this context. Never encode or decode it.
  public internal(set) var clientID: String?
  public internal(set) var verifiedRunID: String?
  enum CodingKeys: String, CodingKey {
    case tool, project, action, gib, offset, worker, session, baseline, cursor, limit, task,
      workers, memoryBytes, diskBytes, requestID, reservationID, ttlSeconds
  }

  public init(
    tool: Tool, project: String? = nil, action: Action? = nil, gib: Int? = nil, offset: Int? = nil,
    worker: String? = nil, session: String? = nil, baseline: String? = nil,
    cursor: String? = nil, limit: Int? = nil, task: String? = nil, workers: Int? = nil,
    memoryBytes: Int64? = nil, diskBytes: Int64? = nil, requestID: String? = nil,
    reservationID: String? = nil, ttlSeconds: Int? = nil
  ) {
    self.tool = tool
    self.project = project
    self.action = action
    self.gib = gib
    self.offset = offset
    self.worker = worker
    self.session = session
    self.baseline = baseline
    self.cursor = cursor
    self.limit = limit
    self.task = task
    self.workers = workers
    self.memoryBytes = memoryBytes
    self.diskBytes = diskBytes
    self.requestID = requestID
    self.reservationID = reservationID
    self.ttlSeconds = ttlSeconds
  }

  static let tasks = ["build", "test", "model", "install", "other"]
  static let budgets = [1, 2, 4, 8, 16, 32]

  public var valid: Bool {
    let args = tool.arguments
    let fields: [String: Any?] = [
      "project": project, "action": action, "gib": gib, "offset": offset, "worker": worker,
      "session": session, "baseline": baseline, "cursor": cursor, "limit": limit, "task": task,
      "workers": workers, "memoryBytes": memoryBytes, "diskBytes": diskBytes,
      "requestID": requestID, "reservationID": reservationID, "ttlSeconds": ttlSeconds,
    ]
    let supplied = Set(fields.compactMapValues { $0 }.keys)
    guard supplied.isSuperset(of: args.required), supplied.isSubset(of: args.required + args.optional)
    else { return false }
    for value in [project, worker, session, baseline, requestID, reservationID].compactMap({ $0 }) {
      guard value.utf8.count == 36, UUID(uuidString: value) != nil else { return false }
    }
    if let cursor, !(1...128).contains(cursor.utf8.count) ||
      !cursor.utf8.allSatisfy({ (33...126).contains($0) }) { return false }
    if let offset, !(0...100_000).contains(offset) { return false }
    if let limit, !(1...12).contains(limit) { return false }
    if let workers, !(1...256).contains(workers) { return false }
    if let ttlSeconds, !(1...300).contains(ttlSeconds) { return false }
    if let task, !Self.tasks.contains(task) { return false }
    if let memoryBytes, memoryBytes < 0 { return false }
    if let diskBytes, diskBytes < 0 { return false }
    if let baseline, baseline.lowercased() == session?.lowercased() { return false }
    guard let action else { return true }
    let values = supplied.subtracting(["action", "requestID"])
    switch action {
    case .stop: return values == ["worker", "project"]
    case .watch, .mark: return values.isEmpty
    case .memory, .disk: return values == ["project", "gib"] && Self.budgets.contains(gib ?? 0)
    case .checkpoint: return values == ["session"]
    case .runMemory: return values == ["session", "memoryBytes"] && (memoryBytes ?? 0) > 0
    case .runDisk: return values == ["session", "diskBytes"] && (diskBytes ?? 0) > 0
    }
  }
}

public struct AgentReply: Codable, Sendable {
  public let text: String
  public let isError: Bool
  public let code: String?
  public init(_ text: String, isError: Bool = false, code: String? = nil) {
    self.text = text
    self.isError = isError
    self.code = code
  }

  public var structuredContent: [String: Any] {
    var content = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
      ?? ["message": text]
    if content["schemaVersion"] == nil { content["schemaVersion"] = 1 }
    if isError {
      content["isError"] = true
      if content["code"] == nil { content["code"] = code ?? "request_failed" }
    }
    return content
  }
  public static let unavailable = AgentReply(
    "Open the current Highwater app and enable Agent access in Settings. No live data was returned.",
    isError: true, code: "unavailable")
}

public typealias AgentHandler = @MainActor @Sendable (AgentRequest, String?) -> AgentReply

extension Wire {
  static func agentRequest(_ input: AgentRequest, proof: UUID? = nil) -> AgentReply {
    let end = deadline(milliseconds: 1500)
    let fd = hw_run_connect(directory, end)
    guard fd >= 0 else { return .unavailable }
    defer { close(fd) }
    guard let data = try? JSONEncoder().encode(Request(operation: .agent, agent: input, bindingProof: proof)),
      send(data, fd: fd, deadline: end), let response = read(fd, deadline: end),
      let result = try? JSONDecoder().decode(AgentReply.self, from: response)
    else { return .unavailable }
    return result
  }
}
