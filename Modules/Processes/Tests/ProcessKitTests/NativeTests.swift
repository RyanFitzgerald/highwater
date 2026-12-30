import Darwin
import Foundation
import Testing
@testable import ProcessKit

private func temporaryProject() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root.resolvingSymlinksInPath()
}

private func stop(_ child: Process) {
    if child.isRunning { child.terminate() }
    child.waitUntilExit()
}

@Test func nativeSameUserChild() async throws {
    let root = try temporaryProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = ProcessProject(id: "test", path: root.path)
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["30"]
    child.currentDirectoryURL = root
    child.environment = ["SECRET": "must-not-appear-in-the-snapshot"]
    try child.run()
    defer { stop(child) }
    let monitor = ProcessMonitor()
    let tick = await monitor.sample(projects: [project])
    let worker = try #require(tick.processes.first { $0.id.pid == child.processIdentifier })
    #expect(worker.realUID == getuid())
    #expect(worker.effectiveUID == geteuid())
    #expect(worker.id.startSeconds > 0)
    #expect(worker.id.startMicroseconds < 1_000_000)
    #expect(worker.parentPID == getpid())
    #expect(worker.executableID != nil)
    #expect(worker.projectID == "test")
    #expect(worker.evidence == .directory)
    #expect((worker.footprintBytes ?? 0) > 0)
    #expect(worker.name == "sleep")
    #expect(!String(describing: worker).contains("must-not-appear"))
    #expect(tick.swapUsedBytes != nil && tick.swapTotalBytes != nil)
    #expect(!tick.processes.contains { $0.id.pid == getpid() || $0.effectiveUID != geteuid() })
    #expect(await monitor.inspect(pid: child.processIdentifier, projects: [project]) == worker.identity)
    #expect(await monitor.inspect(pid: 1, projects: [project]) == nil)
    #expect(await monitor.inspect(pid: getpid(), projects: [project]) == nil)
}

@Test func identityAcrossExec() async throws {
    let monitor = ProcessMonitor()
    let pipe = Pipe()
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sh")
    // Wait until the shell has finished launching before the first identity read.
    let ready = Pipe()
    child.arguments = ["-c", "printf R; read signal; exec /bin/sleep 30"]
    child.standardInput = pipe
    child.standardOutput = ready
    try child.run()
    defer { stop(child) }
    try #require(try ready.fileHandleForReading.read(upToCount: 1) == Data("R".utf8))
    let before = try #require(await monitor.inspect(pid: child.processIdentifier, projects: []))
    try pipe.fileHandleForWriting.write(contentsOf: Data("go\n".utf8))
    var after: ProcessIdentity?
    for _ in 0..<100 {
        after = await monitor.inspect(pid: child.processIdentifier, projects: [])
        if after?.name == "sleep" { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(after?.id == before.id)
    #expect(after?.name == "sleep")
    #expect(after?.executableID != before.executableID)
}

@Test func cpuTimeOnOneBusyThread() throws {
    var source = Native(session: UUID())
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
    child.standardOutput = FileHandle.nullDevice
    try child.run()
    defer { stop(child) }
    func read() throws -> Counter {
        let tick = source.census(projects: [], now: ProcessInfo.processInfo.systemUptime,
                                 refresh: [], priorities: [])
        return try #require(tick.rows.first { $0.id.pid == child.processIdentifier }?.cpu)
    }
    let first = try read()
    let start = ProcessInfo.processInfo.systemUptime
    Thread.sleep(forTimeInterval: 0.45)
    let second = try read()
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    let percent = try #require(CPUWindow.percent(previous: first, current: second, elapsed: elapsed))
    #expect(percent > 15 && percent < 135)
}

// The fixture gives a sleeping child a listening socket. No connection is made.
private func listener() throws -> (FileHandle, UInt16) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    try #require(fd >= 0)
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    try withUnsafeMutablePointer(to: &address) { pointer in
        try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            try #require(bind(fd, $0, length) == 0)
            try #require(listen(fd, 1) == 0)
            try #require(getsockname(fd, $0, &length) == 0)
        }
    }
    return (handle, UInt16(bigEndian: address.sin_port))
}

@Test func passivePortsAndDeletedFile() async throws {
    let root = try temporaryProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("fixture")
    try Data(repeating: 1, count: 65536).write(to: file)
    let output = try FileHandle(forWritingTo: file)
    try FileManager.default.removeItem(at: file)
    var status = stat()
    try #require(fstat(output.fileDescriptor, &status) == 0)
    let (a, firstPort) = try listener()
    let (b, secondPort) = try listener()
    var children: [Process] = []
    defer { for child in children { stop(child) } }
    for input in [a,b] {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        child.currentDirectoryURL = root
        child.standardInput = input
        child.standardOutput = output
        child.standardError = output
        try child.run()
        children.append(child)
    }
    let monitor = ProcessMonitor()
    let tick = await monitor.sample(projects: [ProcessProject(id: "test", path: root.path)])
    let servers = tick.processes.filter { $0.projectID == "test" }
    #expect(servers.count == 2)
    #expect(Set(servers.flatMap(\.listeningPorts)) == [firstPort, secondPort])
    #expect(tick.duplicateServers.first?.ports == [firstPort, secondPort].sorted())
    let identities = servers.map(\.identity)
    let listeners = await monitor.listeners(identities)
    #expect(Set(listeners.values.flatMap { $0 }) == [firstPort, secondPort])
    let labels = await monitor.folderLabels(identities)
    #expect(Set(labels.values) == [root.lastPathComponent])
    #expect(tick.projects.first?.deletedOpenBytes == status.st_blocks * 512)
    #expect(servers.allSatisfy { $0.deletedOpenBytes == status.st_blocks * 512 })
}

private let node = ["/opt/homebrew/bin/node", "/usr/local/bin/node"].first {
    FileManager.default.isExecutableFile(atPath: $0)
}

@Test(.enabled(if: node != nil)) func twoNodeWorkersInSiblingDirectories() async throws {
    let root = try temporaryProject()
    defer { try? FileManager.default.removeItem(at: root) }
    var children: [Process] = []
    defer { for child in children { stop(child) } }
    var projects: [ProcessProject] = []
    for id in ["web", "web-next"] {
        let folder = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        projects.append(ProcessProject(id: id, path: folder.path))
        let child = Process()
        child.executableURL = URL(fileURLWithPath: try #require(node))
        child.currentDirectoryURL = folder
        child.environment = [:]
        child.arguments = ["-e", "setTimeout(() => {}, 30000)", "fixture-private-argument"]
        try child.run()
        children.append(child)
    }
    let tick = await ProcessMonitor().sample(projects: projects)
    for (child, project) in zip(children, projects) {
        let sample = try #require(tick.processes.first { $0.id.pid == child.processIdentifier })
        #expect(sample.name == "node")
        #expect(sample.projectID == project.id)
        #expect(sample.evidence == .directory)
        #expect(!String(describing: sample).contains("fixture-private-argument"))
    }
}

@Test func twoPathsToOneDirectoryGiveAmbiguousEvidence() async throws {
    let root = try temporaryProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let real = root.appendingPathComponent("project", isDirectory: true)
    let alias = root.appendingPathComponent("alias", isDirectory: true)
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["30"]
    child.currentDirectoryURL = real
    try child.run()
    defer { stop(child) }
    let projects = [ProcessProject(id: "one", path: real.path), ProcessProject(id: "two", path: alias.path)]
    let monitor = ProcessMonitor()
    let first = await monitor.sample(projects: projects)
    let sample = try #require(first.processes.first { $0.id.pid == child.processIdentifier })
    #expect(sample.projectID == nil)
    #expect(sample.evidence == .ambiguous)
    #expect(sample.listeningPorts.isEmpty && sample.deletedOpenBytes == nil)
    await monitor.correct(sample.id, projectID: "one")
    let corrected = await monitor.sample(projects: projects)
    let second = try #require(corrected.processes.first { $0.id == sample.id })
    #expect(second.projectID == "one")
    #expect(second.evidence == .manual)
}
