import Foundation
import RunBridge

public final class RunServer: @unchecked Sendable {
    public enum Failure: Error { case unavailable }
    private var temporary = false
    private let monitor: RunMonitor
    private let directory: String
    private let agentHandler: AgentHandler?
    private let agentSlots = DispatchSemaphore(value: 8)
    private let queue = DispatchQueue(label: "highwater.run.service", qos: .userInitiated)
    private var source: DispatchSourceRead?
    private var cleanup: DispatchGroup?

    public convenience init(monitor: RunMonitor, instance: UUID? = nil, agentHandler: AgentHandler? = nil) {
        self.init(monitor: monitor, directory: instance.map(Wire.testDirectory) ?? Wire.directory, agentHandler: agentHandler)
        temporary = instance != nil
    }
    init(monitor: RunMonitor, directory: String, agentHandler: AgentHandler? = nil) {
        self.agentHandler = agentHandler
        self.monitor = monitor
        self.directory = directory
    }

    public func start() throws {
        try queue.sync {
            guard source == nil else { return }
            var guardFD: Int32 = -1
            let listener = hw_run_listen(directory, &guardFD)
            guard listener >= 0 else { throw Failure.unavailable }
            let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
            let group = DispatchGroup()
            group.enter()
            source.setCancelHandler { [directory, guardFD, temporary] in
                close(listener)
                hw_run_cleanup(directory, guardFD)
                if temporary {
                    unlink(directory + "/service.lock")
                    rmdir(directory)
                }
                group.leave()
            }
            source.setEventHandler { [monitor, agentHandler, agentSlots] in
                let fd = hw_run_accept(listener)
                guard fd >= 0 else { return }
                defer { close(fd) }
                Self.serve(fd, monitor: monitor, handler: agentHandler, slots: agentSlots)
            }
            self.source = source
            cleanup = group
            source.resume()
        }
    }

    public func stop() {
        let group = queue.sync {
            source?.cancel()
            source = nil
            defer { cleanup = nil }
            return cleanup
        }
        group?.wait()
    }

    deinit { stop() }

    private static func serve(_ fd: Int32, monitor: RunMonitor, handler: AgentHandler?, slots: DispatchSemaphore) {
        let deadline = Wire.deadline(milliseconds: 200)
        let pid = hw_run_peer(fd)
        guard pid > 1, let data = Wire.read(fd, deadline: deadline),
              let request = try? JSONDecoder().decode(Wire.Request.self, from: data),
              request.schemaVersion == 1 else { return }
        switch request.operation {
        case .agent:
            guard let handler, let input = request.agent, input.valid,
                  request.memoryBytes == nil, request.diskGrowthBytes == nil,
                  request.cursor == nil, request.limit == nil,
                  case .verified(let peer) = monitor.system.inspect(pid, true),
                  peer.executable == "highwater", peer.identity.pid == pid, let cwd = peer.directory,
                  slots.wait(timeout: .now()) == .success else { return }
            let socket = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard socket >= 0 else { slots.signal(); return }
            let project = monitor.lock.withLock { monitor.project(at: cwd) }
            // Keep the registration queue free while AppKit supplies a bounded snapshot.
            let expires = Wire.deadline(milliseconds: 1200)
            Task.detached(priority: .userInitiated) {
                defer { close(socket); slots.signal() }
                let result = await MainActor.run {
                    guard Wire.deadline(milliseconds: 0) < expires, hw_run_peer(socket) == pid,
                          let verified = monitor.authenticated(input, peer: peer, proof: request.bindingProof)
                    else { return AgentReply.unavailable }
                    return handler(verified, project)
                }
                guard let data = try? JSONEncoder().encode(result), data.count < Wire.cap else { return }
                _ = Wire.send(data, fd: socket, deadline: expires)
            }
        case .register:
            guard request.cursor == nil, request.limit == nil,
                  case .verified(let peer) = monitor.system.inspect(pid, true),
                  peer.executable == "highwater", peer.identity.pid == pid,
                  case .verified(let second) = monitor.system.inspect(pid, true), second == peer,
                  let id = monitor.register(peer: peer, memory: request.memoryBytes, disk: request.diskGrowthBytes, at: Date(), bindingProof: request.bindingProof)
            else { return }
            guard let response = try? JSONEncoder().encode(Wire.Page()),
                  Wire.send(response, fd: fd, deadline: deadline) else {
                monitor.cancelPending(id)
                return
            }
        case .status, .runs:
            guard request.memoryBytes == nil, request.diskGrowthBytes == nil,
                  let page = monitor.page(request), let response = try? page.data() else { return }
            _ = Wire.send(response, fd: fd, deadline: deadline)
        }
    }
}
