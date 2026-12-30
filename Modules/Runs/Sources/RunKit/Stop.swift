import Foundation

public enum StopAction: Sendable { case stop, forceQuit }

public struct StopTicket: Sendable {
    public let identity: RunIdentity
    public let runID: String
    public let projectID: String
    public let name: String
    public let action: StopAction
    public let isRoot: Bool
    public let footprintBytes: Int64?
    fileprivate let token: UUID
    fileprivate let image: String
    fileprivate let directoryFingerprint: Int
}

public enum StopResult: String, Sendable { case refused, exited, stillRunning, unknown }

extension RunMonitor {
    // All member checks and ticket transitions run under the monitor lock.
    private func validate(_ identity: RunIdentity, in record: Record, action: StopAction) -> StopTicket? {
        guard identity.pid > 1, identity.pid != getpid(),
              let member = record.members[identity], member.actionable(system.uptime()),
              action == .stop || member.forceDirectory != nil else { return nil }
        guard case .verified(let peer) = system.inspect(identity.pid, true),
              let directory = verifiedDirectory(peer, member: member, record: record),
              action == .stop || member.forceDirectory == directory else {
            // A failed inspection also revokes any outstanding review for this worker.
            record.members[identity]?.invalidateStop()
            return nil
        }
        return StopTicket(identity: identity, runID: record.id, projectID: record.projectID,
                          name: member.sample.name, action: action, isRoot: identity == record.root,
                          footprintBytes: member.sample.footprintBytes, token: member.token,
                          image: peer.image, directoryFingerprint: directory)
    }

    private func verifiedDirectory(_ peer: VerifiedProcess, member: Member, record: Record) -> Int? {
        let sample = member.sample
        guard peer.identity == sample.identity, !peer.restricted, peer.image == member.image,
              peer.parentPID == sample.parentPID, let directory = peer.directory,
              project(at: directory) == sample.projectID,
              sample.projectID == nil || sample.projectID == record.projectID else { return nil }
        return directory.hashValue
    }

    public func prepareStop(_ identity: RunIdentity, action: StopAction = .stop) -> StopTicket? {
        lock.withLock {
            guard let record = records.first(where: { $0.members[identity] != nil }) else { return nil }
            return validate(identity, in: record, action: action)
        }
    }

    /// Freeze the review list. Never add new descendants when the user confirms.
    public func prepareSessionStop(runID: String) -> [StopTicket] {
        lock.withLock {
            guard let record = records.first(where: { $0.id == runID }) else { return [] }
            return record.members.keys.compactMap { validate($0, in: record, action: .stop) }
                .sorted { $0.identity.pid < $1.identity.pid }
        }
    }

    private func send(_ ticket: StopTicket) -> Bool {
        lock.withLock {
            let key = ticket.identity
            guard !Task.isCancelled, let record = records.first(where: { $0.id == ticket.runID }),
                  let member = record.members[key], member.token == ticket.token,
                  !member.checkingExit else { return false }
            guard let latest = validate(key, in: record, action: ticket.action) else { return false }
            guard latest.image == ticket.image, latest.directoryFingerprint == ticket.directoryFingerprint,
                  latest.projectID == ticket.projectID else {
                record.members[key]?.invalidateStop()
                return false
            }
            let sent = ticket.action == .stop ? system.terminate(key.pid) : system.forceQuit(key.pid)
            if sent {
                record.members[key]?.checkingExit = true
                record.members[key]?.forceDirectory = nil
            } else {
                record.members[key]?.invalidateStop()
            }
            return sent
        }
    }

    private func checkExit(_ ticket: StopTicket) -> StopResult {
        lock.withLock {
            let key = ticket.identity
            let record = records.first { $0.id == ticket.runID && $0.members[key]?.token == ticket.token }
            defer {
                record?.members[key]?.token = UUID()
                record?.members[key]?.checkingExit = false
            }
            switch system.inspect(key.pid, true) {
            case .exited: return .exited
            case .unknown: return .unknown
            case .verified(let peer):
                guard peer.identity == key else { return .exited }
                guard let record, let member = record.members[key], member.fresh(system.uptime()),
                      verifiedDirectory(peer, member: member, record: record) == ticket.directoryFingerprint
                else { return .unknown }
                if ticket.action == .stop { record.members[key]?.forceDirectory = ticket.directoryFingerprint }
                return .stillRunning
            }
        }
    }

    /// Call only after the user confirms the exact worker and action in the live app.
    public func stop(_ ticket: StopTicket) async -> StopResult {
        guard send(ticket) else { return .refused }
        await system.delay()
        return checkExit(ticket)
    }

    /// Only pass the checked rows. A session review never authorizes force quit.
    public func stopSession(_ selected: [StopTicket]) async -> [RunIdentity: StopResult] {
        var results = [RunIdentity: StopResult]()
        guard let first = selected.first,
              selected.allSatisfy({ $0.runID == first.runID && $0.action == .stop }),
              Set(selected.map(\.identity)).count == selected.count else {
            for ticket in selected { results[ticket.identity] = .refused }
            return results
        }
        // Request exit from younger workers first to reduce reparenting before validation.
        let ordered = selected.sorted {
            if $0.isRoot != $1.isRoot { return $1.isRoot }
            return !$0.identity.precedes($1.identity)
        }
        var sent = [StopTicket]()
        for ticket in ordered {
            if send(ticket) { sent.append(ticket) }
            else { results[ticket.identity] = .refused }
        }
        if !sent.isEmpty { await system.delay() }
        for ticket in sent { results[ticket.identity] = checkExit(ticket) }
        return results
    }
}
