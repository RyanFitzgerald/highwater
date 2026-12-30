import Foundation

extension AgentRequest {
  typealias JSON = [String: Any]

  // Decode only fields listed by the tool. A null, extra field or invalid action fails the
  // whole request instead of silently dropping a constraint.
  static func parse(_ tool: Tool, arguments: JSON) -> AgentRequest? {
    let fields = tool.arguments
    guard Set(arguments.keys).isSubset(of: fields.required + fields.optional),
      !arguments.values.contains(where: { $0 is NSNull }),
      let data = try? JSONSerialization.data(withJSONObject: arguments.merging(["tool": tool.rawValue]) { _, v in v }),
      let request = try? JSONDecoder().decode(Self.self, from: data), request.valid
    else { return nil }
    return request
  }

  static func schema(_ key: String) -> JSON {
    switch key {
    case "gib": return ["type": "integer", "enum": budgets, "description": "Project budget in GiB."]
    case "task": return ["type": "string", "enum": tasks]
    case "action": return ["type": "string", "enum": Action.allCases.map(\.rawValue)]
    case "offset": return ["type": "integer", "minimum": 0, "maximum": 100_000]
    case "limit": return ["type": "integer", "minimum": 1, "maximum": 12]
    case "workers": return ["type": "integer", "minimum": 1, "maximum": 256]
    case "ttlSeconds": return ["type": "integer", "minimum": 1, "maximum": 300]
    case "cursor": return ["type": "string", "pattern": "^[!-~]{1,128}$", "description": "Use nextCursor from events."]
    case "memoryBytes", "diskBytes":
      return ["type": "integer", "minimum": 0, "maximum": Int64.max,
        "description": key == "memoryBytes" ? "Peak memory in bytes. Omit if unknown." : "Disk growth in bytes. Omit if unknown."]
    default:
      return ["type": "string", "format": "uuid",
        "description": key == "requestID" ? "Use a new UUID per operation. Reuse it for retries and status." : "Opaque Highwater identifier."]
    }
  }
}

extension AgentRequest.Tool {
  var summary: String {
    switch self {
    case .overview: "Start here. Read space, memory pressure, collection status, current project ID and active alert count."
    case .projects: "List watched projects by opaque ID with coverage, allocation, five-minute changes and worker totals."
    case .inspect: "Inspect one project's disk and memory trends, limits, anonymous workers and folder changes."
    case .incidents: "Review recent measured alerts and recovery. Stale evidence does not establish a current problem."
    case .sessions: "Review recent runs, overlap, peak memory, shared project growth and survivors. Do not sum overlapping growth."
    case .apps: "Read permitted app and agent estimates. Agent totals overlap their host apps."
    case .workers: "List registered workers by project, memory, session and survival. Temporary worker IDs permit a stop request only."
    case .propose:
      "Request an action. add_project opens a local folder picker. mark_now replaces the user's checkpoint. Project budgets require project and gib. run_checkpoint requires session. Run budgets require session and positive memoryBytes or diskBytes. stop_worker requires project and worker. Only an explicit grant for a verified run can bypass review. Check status before claiming completion."
    case .health: "Read current health, coverage and measurement age. Missing readings are unknown."
    case .timeline: "Review recent changes and their coverage."
    case .events: "Read changes since nextCursor. Refresh without a cursor after a gap. Follow the suggested poll delay."
    case .processes: "List anonymous processes with ownership evidence and resource measurements."
    case .agents: "List permitted agent resource estimates. Do not add them to host app totals."
    case .ports: "Read anonymous listener status and evidence."
    case .anomalies: "Review unusual measurements, sample counts, explanations and gaps."
    case .compareRuns: "Compare a session with a distinct baseline session from highwater_sessions."
    case .reclaim: "Review anonymous reclaim estimates. Actual recovery can differ."
    case .cleanupReview: "Request local cleanup review. This never authorizes file deletion."
    case .capacity: "Read available capacity, constraints and recommendations. Missing evidence gives no assurance."
    case .preflight: "Check a task before starting. Supply expected workers, peak memory and disk growth when known. No work starts."
    case .reservations: "List current advisory reservations and expiry."
    case .reserve: "Request worker slots for a limited time. Include reservationID for renewal. A pending request promises no capacity."
    case .release: "Release a reservation you own. Check the returned outcome."
    case .requestStatus: "Read the outcome for a request ID. Approval alone does not prove execution."
    case .storage: "Read permitted storage category totals. A local Mac scan stays private."
    case .network: "Read permitted traffic estimates in bytes and rates in bytes per second."
    case .power: "Read battery and thermal context when available."
    }
  }

  var definition: AgentRequest.JSON {
    let keys = arguments.required + arguments.optional
    let properties = Dictionary(uniqueKeysWithValues: keys.map { ($0, AgentRequest.schema($0)) })
    let paging = keys.contains("offset") ? " Use nextOffset as offset to continue." : ""
    return [
      "name": rawValue, "description": summary + paging,
      "inputSchema": [
        "type": "object", "properties": properties, "required": arguments.required,
        "additionalProperties": false,
      ] as AgentRequest.JSON,
      "outputSchema": [
        "type": "object", "required": ["schemaVersion"],
        "properties": [
          "schemaVersion": ["type": "integer", "description": "Highwater response format version."],
          "observedAt": ["type": "string", "description": "Observation time in ISO 8601 format."],
          "sampleAgeSeconds": ["type": "number", "description": "Age of the last process sample in seconds."],
          "agentAccess": ["type": "string", "description": "Current access mode."],
          "code": ["type": "string", "description": "Stable error code when the request fails."],
        ],
      ] as AgentRequest.JSON,
      "annotations": [
        "readOnlyHint": isReadOnly, "destructiveHint": self == .propose, "openWorldHint": false,
      ],
    ]
  }
}
