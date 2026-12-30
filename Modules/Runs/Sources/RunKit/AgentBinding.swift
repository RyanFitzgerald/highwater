import Foundation

// A run may explicitly hand one capability to one dedicated helper. A caller cannot
// acquire a grant by supplying a project, run ID, or even a matching parent process.
struct AgentClient {
    let peer: VerifiedProcess
    var proof: UUID?
    var runID: String?
    var rootIdentity: RunIdentity?
    var rootImage: String?
}

extension RunMonitor {
    private func matches(_ peer: VerifiedProcess) -> Bool {
        guard case .verified(let current) = system.inspect(peer.identity.pid, true) else { return false }
        return current == peer
    }

    private func liveRoot(_ record: Record) -> VerifiedProcess? {
        guard record.state == .running, let root = record.members[record.root],
              root.fresh(system.uptime()), root.continuous, root.eligible, !root.ambiguous,
              case .verified(let peer) = system.inspect(record.root.pid, false),
              peer.identity == record.root, peer.image == root.image, !peer.restricted,
              peer.parentPID == root.sample.parentPID else { return nil }
        return peer
    }

    private func verifiedRun(_ id: String) -> String? {
        guard let client = agentClients[id], let run = client.runID,
              let record = records.first(where: { $0.id == run }) else { return nil }
        if record.state == .pending { return nil }
        guard record.members[client.peer.identity]?.ambiguous != true,
              let root = liveRoot(record), root.image == client.rootImage,
              root.identity.pid == client.peer.parentPID, matches(client.peer) else {
            agentClients[id]?.runID = nil
            return nil
        }
        return run
    }

    public func isAgentClientActive(_ clientID: String) -> Bool {
        lock.withLock {
            guard let client = agentClients[clientID], matches(client.peer) else {
                agentClients[clientID] = nil
                return false
            }
            return true
        }
    }

    public func isAgentClient(_ clientID: String, boundTo runID: String) -> Bool {
        lock.withLock { verifiedRun(clientID) == runID }
    }

    func authenticated(_ input: AgentRequest, peer: VerifiedProcess, proof: UUID?) -> AgentRequest? {
        lock.withLock {
            guard peer.executable == "highwater", let directory = peer.directory,
                  matches(peer) else { return nil }
            // A new image can retain both PID and start time across exec. Require
            // the private pipe value again on each call from a bound helper.
            for (key, client) in agentClients where client.peer.identity.pid == peer.identity.pid {
                if client.peer != peer || (client.proof != nil && client.proof != proof) {
                    agentClients[key] = nil
                }
            }
            let existing = agentClients.first { $0.value.peer == peer }?.key
            let id = existing ?? UUID().uuidString
            if existing == nil {
                if agentClients.count >= 256 {
                    agentClients = agentClients.filter { matches($0.value.peer) }
                    guard agentClients.count < 256 else { return nil }
                }
                agentClients[id] = AgentClient(peer: peer)
            }
            if let proof, let record = records.first(where: {
                $0.bindingProof == proof && $0.root.pid == peer.parentPID && $0.ended == nil
            }), record.helperImage == peer.image, project(at: directory) == record.projectID,
               case .verified(let root) = system.inspect(peer.parentPID, false),
               root.identity == record.root, root.image != record.helperImage, !root.restricted {
                record.bindingProof = nil
                agentClients[id]?.proof = proof
                agentClients[id]?.runID = record.id
                agentClients[id]?.rootIdentity = root.identity
                agentClients[id]?.rootImage = root.image
            }
            var request = input
            request.clientID = id
            request.verifiedRunID = verifiedRun(id)
            return request
        }
    }

    @discardableResult
    public func setBudgets(runID: String, memoryBytes: Int64? = nil, diskBytes: Int64? = nil) -> Bool {
        lock.withLock {
            guard memoryBytes != nil || diskBytes != nil, (memoryBytes ?? 1) > 0, (diskBytes ?? 1) > 0,
                  let record = records.first(where: { $0.id == runID }), liveRoot(record) != nil
            else { return false }
            if let memoryBytes { record.memory = Budget(limit: memoryBytes) }
            if let diskBytes { record.disk = Budget(limit: diskBytes) }
            return true
        }
    }
}

extension RunCLI {
    private static let bindingVariable = "HIGHWATER_MCP_FD"

    // Only the descriptor number goes in the environment. Clients must preserve the
    // read end for the dedicated child. Ordinary run and mcp commands never use it.
    static func prepareBinding() -> UUID? {
        var descriptors = [Int32](repeating: -1, count: 2)
        guard pipe(&descriptors) == 0 else { return nil }
        let fd = descriptors[0]
        defer { close(descriptors[1]) }
        let proof = UUID()
        let data = Data(proof.uuidString.utf8)
        guard fd > STDERR_FILENO,
              data.withUnsafeBytes({ write(descriptors[1], $0.baseAddress, $0.count) }) == data.count,
              setenv(bindingVariable, String(fd), 1) == 0 else {
            close(fd)
            return nil
        }
        return proof
    }

    static func takeBinding() -> UUID? {
        guard let raw = getenv(bindingVariable), let fd = Int32(String(cString: raw)),
              fd > STDERR_FILENO else { return nil }
        unsetenv(bindingVariable)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFIFO else { return nil }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: 36)
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, read(fd, &bytes, 36) == 36 else { return nil }
        return UUID(uuidString: String(decoding: bytes, as: UTF8.self))
    }
}
