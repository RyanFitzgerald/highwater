import Foundation
import XCTest
@testable import RunKit

final class AgentTests: XCTestCase {
    typealias JSON = [String: Any]
    let id = UUID().uuidString
    let other = UUID().uuidString

    func testAllReadToolsShareCLIAndMCPArguments() throws {
        let names = """
        overview projects inspect incidents sessions apps workers propose health timeline events processes agents ports anomalies compare_runs reclaim cleanup_review capacity preflight reservations reserve release request_status storage network power
        """
        XCTAssertEqual(AgentRequest.Tool.allCases.map(\.rawValue), names.split(separator: " ").map { "highwater_" + $0 })
        for tool in AgentRequest.Tool.allCases {
            let args: JSON
            switch tool {
            case .inspect: args = ["project": id]
            case .compareRuns: args = ["baseline": id, "session": other]
            case .requestStatus: args = ["requestID": id]
            case .reserve: args = ["requestID": id, "workers": 4]
            case .release: args = ["requestID": id, "reservationID": other]
            case .propose: args = ["action": "mark_now"]
            default: args = [:]
            }
            let request = try XCTUnwrap(AgentRequest.parse(tool, arguments: args))
            let cli = [String(tool.rawValue.dropFirst(10)), "--json"]
                + args.flatMap { ["--" + $0.key, String(describing: $0.value)] }
            XCTAssertEqual(RunCLI.readRequest(cli), tool.isReadOnly && tool != .requestStatus ? request : nil, tool.rawValue)
            XCTAssertEqual((tool.definition["annotations"] as? JSON)?["readOnlyHint"] as? Bool, tool.isReadOnly)
            XCTAssertTrue(JSONSerialization.isValidJSONObject(tool.definition))
        }
        let preflight = RunCLI.readRequest(["preflight", "--json", "--memory-bytes", "6000000000",
                                           "--disk-bytes", "0", "--workers", "3", "--task", "build"])
        XCTAssertEqual(preflight, .init(tool: .preflight, task: "build", workers: 3, memoryBytes: 6_000_000_000, diskBytes: 0))
        XCTAssertNil(RunCLI.readRequest(["health", "--json", "--path", "/private"]))
        XCTAssertNil(RunCLI.readRequest(["projects", "--json", "--limit", "1", "--limit", "2"]))
        XCTAssertNil(RunCLI.readRequest(["reserve", "--json", "--workers", "3", "--request-id", id]))
        XCTAssertNil(RunCLI.readRequest(["request-status", "--json", "--request-id", id]))
    }

    func testRejectInvalidActionsAndRawClaims() throws {
        let bad: [(AgentRequest.Tool, JSON)] = [
            (.preflight, ["workers": 0]), (.preflight, ["workers": true]), (.preflight, ["task": "rm"]),
            (.preflight, ["diskBytes": -1]), (.preflight, ["memoryBytes": 4.5]),
            (.preflight, ["memoryBytes": NSNull()]), (.reserve, ["workers": 1]),
            (.reserve, ["requestID": id, "workers": 1, "ttlSeconds": 301]),
            (.reserve, ["requestID": id, "workers": 1, "verifiedRunID": other]),
            (.reserve, ["requestID": id, "workers": 1, "clientID": other]),
            (.release, ["requestID": id]), (.requestStatus, ["requestID": "123"]),
            (.events, ["cursor": "bad\ncursor"]), (.events, ["limit": 13]), (.events, ["offset": 1]),
            (.compareRuns, ["session": id, "baseline": id.lowercased()]),
            (.propose, ["action": "run_checkpoint"]), (.propose, ["action": "run_memory_budget", "session": id, "memoryBytes": 0]),
            (.propose, ["action": "mark_now", "session": id]), (.propose, ["action": "run_disk_growth_budget", "session": id, "gib": 2]),
            (.cleanupReview, ["path": "/tmp"]), (.health, ["action": "stop_worker"])
        ]
        for (tool, args) in bad {
            XCTAssertNil(AgentRequest.parse(tool, arguments: args), "\(tool) \(args)")
        }
        let request = AgentRequest(tool: .propose, action: .runMemory, session: id, memoryBytes: 6_000_000_000)
        XCTAssertTrue(request.valid)
        XCTAssertTrue(AgentRequest(tool: .propose, action: .runDisk, session: id, diskBytes: 6_000_000_000).valid)
        XCTAssertTrue(AgentRequest(tool: .propose, action: .checkpoint, session: id).valid)
        let spoof = try JSONSerialization.data(withJSONObject: [
            "tool": "highwater_health", "clientID": id, "verifiedRunID": other])
        let decoded = try JSONDecoder().decode(AgentRequest.self, from: spoof)
        XCTAssertNil(decoded.clientID)
        XCTAssertNil(decoded.verifiedRunID)
    }

    func testEventSubscriptionAndStructuredResult() throws {
        var service = MCPServer()
        var cursor = id
        var calls = [AgentRequest]()
        service.query = { request in
            calls.append(request)
            if request.tool == .health { return .unavailable }
            return AgentReply("{\"nextCursor\":\"\(cursor)\",\"rows\":[]}")
        }
        func send(_ method: String, _ params: JSON = [:]) throws -> JSON? {
            var body: JSON = ["jsonrpc": "2.0", "method": method, "params": params]
            if method != "notifications/initialized" { body["id"] = 1 }
            return service.reply(try JSONSerialization.data(withJSONObject: body))?["result"] as? JSON
        }
        let uri = ["uri": "highwater://events"]
        let handshake = try send("initialize", ["protocolVersion": "2025-11-25"])
        let capabilities = try XCTUnwrap(handshake?["capabilities"] as? JSON)
        XCTAssertEqual((capabilities["resources"] as? JSON)?["subscribe"] as? Bool, true)
        XCTAssertNil(try send("notifications/initialized"))
        XCTAssertNil(service.checkEvents())
        XCTAssertNil(try send("resources/subscribe", ["uri": "file:///tmp/test"]))
        XCTAssertNotNil(try send("resources/subscribe", uri))
        XCTAssertEqual(service.checkEvents()?["method"] as? String, "notifications/resources/updated")
        XCTAssertNil(service.checkEvents())
        XCTAssertEqual(calls.last?.cursor, id)
        cursor = other
        XCTAssertNotNil(service.checkEvents())
        XCTAssertNotNil(try send("resources/read", uri)?["contents"])
        XCTAssertNotNil(try send("resources/unsubscribe", uri))
        XCTAssertNil(service.checkEvents())
        let good = try send("tools/call", ["name": "highwater_events"])
        XCTAssertEqual((good?["structuredContent"] as? JSON)?["schemaVersion"] as? Int, 1)
        XCTAssertEqual((good?["structuredContent"] as? JSON)?["nextCursor"] as? String, other)
        XCTAssertNotNil((good?["content"] as? [JSON])?.first?["text"])
        let bad = try send("tools/call", ["name": "highwater_health"])
        XCTAssertEqual((bad?["structuredContent"] as? JSON)?["code"] as? String, "unavailable")
        XCTAssertEqual(bad?["isError"] as? Bool, true)
    }

    func testDedicatedHelperBindingAndLossOfIdentity() throws {
        let f = Fixture()
        let proof = UUID()
        f.worker(11001, image: "highwater")
        let run = try XCTUnwrap(f.monitor.register(peer: f.peers[11001]!, memory: nil, disk: 40,
                                                  at: f.date, bindingProof: proof))
        let root = f.worker(11001)
        let one = f.worker(11002, 11001, image: "highwater")
        let two = f.worker(11003, 11001, image: "highwater")
        let request = AgentRequest(tool: .propose, action: .checkpoint, session: run)
        func authenticate(_ pid: Int32, _ value: UUID?) throws -> AgentRequest {
            try XCTUnwrap(f.monitor.authenticated(request, peer: f.peers[pid]!, proof: value))
        }
        XCTAssertNil(try authenticate(11002, proof).verifiedRunID)
        f.tick([root, one, two])
        let owner = try authenticate(11002, proof)
        let id = try XCTUnwrap(owner.clientID)
        XCTAssertEqual(owner.verifiedRunID, run)
        XCTAssertTrue(f.monitor.isAgentClient(id, boundTo: run))
        XCTAssertTrue(f.monitor.isAgentClientActive(id))
        XCTAssertNil(try authenticate(11003, nil).verifiedRunID)
        XCTAssertNil(try authenticate(11003, proof).verifiedRunID)
        XCTAssertNotEqual(try authenticate(11003, proof).clientID, id)
        XCTAssertFalse(f.monitor.isAgentClient(id, boundTo: other))
        let encoded = String(decoding: try JSONEncoder().encode(owner), as: UTF8.self)
        XCTAssertFalse(encoded.contains("clientID"))
        XCTAssertFalse(encoded.contains("verifiedRunID"))
        XCTAssertTrue(f.monitor.setBudgets(runID: run, memoryBytes: 6_000_000_000))
        XCTAssertEqual(f.monitor.summaries.first?.memoryLimitBytes, 6_000_000_000)
        XCTAssertEqual(f.monitor.summaries.first?.diskLimitBytes, 40)
        XCTAssertFalse(f.monitor.setBudgets(runID: run, diskBytes: -1))
        f.worker(11001, image: "changed")
        XCTAssertNil(try authenticate(11002, proof).verifiedRunID)
        XCTAssertFalse(f.monitor.setBudgets(runID: run, memoryBytes: 1))
        f.worker(11001)
        XCTAssertFalse(f.monitor.isAgentClient(id, boundTo: run))
        f.absent.insert(11002)
        XCTAssertFalse(f.monitor.isAgentClientActive(id))
    }

    func testMissingProofRevokesExistingBindingEvenWithUnchangedPID() throws {
        let f = Fixture()
        let proof = UUID()
        f.worker(11001, image: "highwater")
        let run = try XCTUnwrap(f.monitor.register(peer: f.peers[11001]!, memory: nil, disk: nil,
                                                  at: f.date, bindingProof: proof))
        f.tick([f.worker(11001), f.worker(11002, 11001, image: "highwater")])
        let peer = try XCTUnwrap(f.peers[11002])
        let read = AgentRequest(tool: .overview)
        let owner = try XCTUnwrap(f.monitor.authenticated(read, peer: peer, proof: proof))
        XCTAssertEqual(owner.verifiedRunID, run)
        let unbound = try XCTUnwrap(f.monitor.authenticated(read, peer: peer, proof: nil))
        XCTAssertNil(unbound.verifiedRunID)
        XCTAssertNotEqual(unbound.clientID, owner.clientID)
        XCTAssertFalse(f.monitor.isAgentClientActive(try XCTUnwrap(owner.clientID)))
        XCTAssertNil(f.monitor.authenticated(read, peer: peer, proof: proof)?.verifiedRunID)
    }

    func testSharedOrStaleRootsCannotAuthorizeGrants() throws {
        for mode in ["shared", "sharedHelper", "gap", "stale", "exit", "unknown"] {
            let f = Fixture()
            let proof = UUID()
            f.worker(11001, image: "highwater")
            let run = try XCTUnwrap(f.monitor.register(peer: f.peers[11001]!, memory: nil, disk: nil,
                                                      at: f.date, bindingProof: proof))
            let root = f.worker(11001, shared: mode == "shared")
            let child = f.worker(11002, 11001, image: "highwater", shared: mode == "sharedHelper")
            f.tick([root, child])
            let req = try XCTUnwrap(f.monitor.authenticated(.init(tool: .overview), peer: f.peers[11002]!, proof: proof))
            let id = try XCTUnwrap(req.clientID)
            switch mode {
            case "shared", "sharedHelper": XCTAssertNil(req.verifiedRunID)
            case "gap": f.monitor.gap()
            case "stale": f.now = 16
            case "unknown": f.denied.insert(11001)
            default: f.tick([child], exits: [root.identity])
            }
            XCTAssertFalse(f.monitor.isAgentClient(id, boundTo: run), mode)
        }
    }
}
