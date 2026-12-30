import Foundation
import XCTest
import RunBridge
@testable import RunKit

final class ServiceTests: XCTestCase {
    let directory = "/private/tmp/hw-test-" + UUID().uuidString

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: directory)
        super.tearDown()
    }

    func testInstallNeverReplacesAnExistingFile() throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: directory)
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        let helper = home.appendingPathComponent("highwater")
        XCTAssertTrue(fm.createFile(atPath: helper.path, contents: Data(), attributes: [.posixPermissions: 0o700]))
        let link = try RunCLI.install(from: helper, home: home)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), helper.path)
        try fm.removeItem(at: link)
        try Data("keep".utf8).write(to: link)
        XCTAssertThrowsError(try RunCLI.install(from: helper, home: home))
        XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), "keep")
        let local = home.appendingPathComponent(".local")
        try fm.removeItem(at: local)
        try fm.createSymbolicLink(at: local, withDestinationURL: home)
        XCTAssertThrowsError(try RunCLI.install(from: helper, home: home))
        XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent("bin").path))
    }

    func testUnits() {
        XCTAssertEqual(RunCLI.bytes("1.5GiB"), 1_610_612_736)
        XCTAssertEqual(RunCLI.bytes("4096"), 4096)
        XCTAssertEqual(RunCLI.bytes("9223372036854775807B"), Int64.max)
        for bad in ["", "0", "0GiB", "-1", "+1", ".1", "1.3.0", "NaN", "inf", "2GB", "0.01B", "9223372036854775808"] {
            XCTAssertNil(RunCLI.bytes(bad))
        }
    }

    func testOwnerOnlySocketAndPageCap() throws {
        let monitor = RunMonitor()
        let projects = (0..<42).map { RunProject(id: "secret-\($0)", path: "/sensitive/\($0)") }
        monitor.setProjects(projects)
        let server = RunServer(monitor: monitor, directory: directory)
        try server.start()
        defer { server.stop() }
        let second = RunServer(monitor: monitor, directory: directory)
        XCTAssertThrowsError(try second.start())
        let path = directory + "/run.sock"
        var st = stat()
        XCTAssertEqual(lstat(directory, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        XCTAssertEqual(lstat(path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        let page = try XCTUnwrap(RunCLI.query(.status, limit: 39, directory: directory))
        XCTAssertEqual(page.rows.count, 39)
        XCTAssertEqual(page.nextCursor, 39)
        XCTAssertTrue(page.truncated)
        let result = String(decoding: try page.data(), as: UTF8.self)
        XCTAssertFalse(result.contains("secret"))
        XCTAssertFalse(result.contains("sensitive"))
        XCTAssertTrue(result.contains("\"projectDiskBytes\":null"))
        XCTAssertNil(Wire.request(.init(operation: .status, limit: 21), directory: directory, deadline: Wire.deadline(milliseconds: 500)))
        XCTAssertNil(Wire.request(.init(schemaVersion: 2, operation: .status), directory: directory, deadline: Wire.deadline(milliseconds: 500)))
        XCTAssertEqual(chmod(path, 0o666), 0)
        XCTAssertNil(RunCLI.query(.status, limit: 1, directory: directory))
        XCTAssertEqual(chmod(path, 0o600), 0)
        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        try second.start()
        second.stop()
    }

    func testRefusesLinksAndUnexpectedFiles() throws {
        let server = RunServer(monitor: RunMonitor(), directory: directory)
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: directory, withDestinationPath: "/private/tmp")
        XCTAssertThrowsError(try server.start())
        try fm.removeItem(atPath: directory)
        try fm.createDirectory(atPath: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = directory + "/run.sock"
        try fm.createSymbolicLink(atPath: file, withDestinationPath: "/private/tmp")
        XCTAssertThrowsError(try server.start())
        try fm.removeItem(atPath: file)
        XCTAssertTrue(fm.createFile(atPath: file, contents: Data("unrelated".utf8)))
        XCTAssertThrowsError(try server.start())
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "unrelated")
    }

    func testDeadlineOnStalledService() throws {
        var guardFD: Int32 = -1
        let listener = hw_run_listen(directory, &guardFD)
        XCTAssertGreaterThanOrEqual(listener, 0)
        guard listener >= 0 else { return }
        defer { close(listener); hw_run_cleanup(directory, guardFD) }
        let started = ProcessInfo.processInfo.systemUptime
        XCTAssertNil(Wire.request(.init(operation: .register), directory: directory, deadline: Wire.deadline(milliseconds: 200)))
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertGreaterThan(elapsed, 0.15)
        XCTAssertLessThan(elapsed, 0.25)
    }

    func testRunPageSizeAndPrivacy() throws {
        let f = Fixture()
        var samples = [RunProcess]()
        for pid: Int32 in 11001...11025 {
            f.register(pid, memory: .max, disk: .max)
            samples.append(f.worker(pid, 1, 44, image: "fake-secret"))
        }
        f.tick(samples)
        let server = RunServer(monitor: f.monitor, directory: directory)
        try server.start()
        defer { server.stop() }
        let page = try XCTUnwrap(RunCLI.query(.runs, limit: 20, directory: directory))
        let json = try page.data()
        XCTAssertLessThanOrEqual(json.count, 16 * 1024)
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("fake-secret"))
        XCTAssertEqual(page.rows.count, 20)
        XCTAssertEqual(page.rows.first?.memoryLimitBytes, Int64.max)
        XCTAssertTrue(page.truncated)
        let all = try XCTUnwrap(RunCLI.query(.runs, limit: 200, directory: directory))
        XCTAssertEqual(all.rows.count, 25)
        XCTAssertFalse(all.truncated)
    }

    private let instance = UUID()
    private func cli(_ args: [String]) throws -> (Process, Pipe, Pipe, Pipe) {
        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("highwater")
        let process = Process()
        process.executableURL = executable
        process.arguments = args
        process.environment = ["PATH": "/usr/bin:/bin", "HW_TEST_INSTANCE": instance.uuidString]
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        let input = Pipe(), output = Pipe(), error = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = error
        try process.run()
        return (process, input, output, error)
    }

    private func read(_ pipe: Pipe) -> String {
        String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    func testLiveCLIAndDisposableChild() async throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: directory, withIntermediateDirectories: false)
        let monitor = RunMonitor()
        monitor.setProjects([RunProject(id: "outer", path: "/private/tmp"), RunProject(id: "inner", path: directory)])
        let server = RunServer(monitor: monitor, instance: instance)
        try server.start()
        defer { server.stop() }
        let (child, input, output, error) = try cli(["run", "--memory", "1GiB", "--", "/bin/cat"])
        defer { try? input.fileHandleForWriting.close() }
        let ping = Data("input\n".utf8)
        input.fileHandleForWriting.write(ping)
        XCTAssertEqual(output.fileHandleForReading.readData(ofLength: ping.count), ping)
        guard case .verified(let peer) = RunSystem.inspectNative(child.processIdentifier, true) else {
            return XCTFail("No live identity for the test child")
        }
        XCTAssertEqual(peer.executable, "cat")
        XCTAssertTrue(peer.directory == directory)
        let pending = try XCTUnwrap(monitor.summaries.first)
        XCTAssertEqual(pending.state, .pending)
        XCTAssertEqual(pending.projectID, "inner")
        XCTAssertEqual(pending.root, peer.identity)
        XCTAssertEqual(pending.memoryLimitBytes, 1 << 30)
        let sample = RunProcess(identity: peer.identity, parentPID: peer.parentPID, name: "cat", projectID: "inner", footprintBytes: 50)
        monitor.observe([sample], complete: true)
        XCTAssertEqual(monitor.summaries.first?.state, .running)
        let (query, _, json, _) = try cli(["runs", "--json"])
        query.waitUntilExit()
        XCTAssertEqual(query.terminationStatus, 0)
        let value = read(json)
        XCTAssertTrue(value.contains("\"memoryBytes\":50"))
        XCTAssertFalse(value.contains(directory))
        XCTAssertFalse(value.contains("\"cat\""))
        let ticket = try XCTUnwrap(monitor.prepareStop(peer.identity))
        guard child.isRunning, child.processIdentifier == ticket.identity.pid, peer.parentPID == getpid() else {
            return XCTFail("The process is not the dedicated test child")
        }
        let result = await monitor.stop(ticket)
        XCTAssertEqual(result, .exited)
        try input.fileHandleForWriting.close()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationReason, .uncaughtSignal)
        XCTAssertEqual(child.terminationStatus, SIGTERM)
        XCTAssertTrue(read(error).contains("alerts only"))
        server.stop()
        let (command, _, stdout, stderr) = try cli(["run", "--", "/bin/sh", "-c", "printf '%s' \"$1\"; exit 37", "test", "雪 $(pwd) * ; $x"])
        command.waitUntilExit()
        XCTAssertEqual(command.terminationStatus, 37)
        XCTAssertEqual(read(stdout), "雪 $(pwd) * ; $x")
        XCTAssertTrue(read(stderr).contains("inactive"))
        for (args, expected): ([String], Int32) in [
            (["run", "--memory", "0", "--", "/bin/echo", "never"], 64),
            (["run", "/bin/echo", "never"], 64), (["run", "--"], 64),
            (["run", "--", directory], 126), (["run", "--", directory + "/missing"], 127), (["status", "--json"], 69)
        ] {
            let (process, _, stdout, _) = try cli(args)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, expected)
            XCTAssertEqual(read(stdout), "")
        }
    }
}

extension ServiceTests {
    func testBoundMCPAndReadOnlyQueryThroughSocket() async throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
        let monitor = RunMonitor()
        monitor.setProjects([RunProject(id: "project", path: directory)])
        let server = RunServer(monitor: monitor, instance: instance) { request, project in
            guard project == "project", let client = request.clientID else { return .unavailable }
            if let run = request.verifiedRunID, monitor.isAgentClient(client, boundTo: run) {
                return AgentReply(#"{"bound":true}"#)
            }
            return AgentReply(#"{"bound":false}"#)
        }
        try server.start()
        defer { server.stop() }
        let path = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("highwater").path
        let (child, input, output, stderr) = try cli([
            "run", "--bind-mcp", "--", "/bin/sh", "-c", #"printf ready; "$1" mcp --bind-run; exit $?"#, "client", path
        ])
        defer { try? input.fileHandleForWriting.close() }
        XCTAssertEqual(output.fileHandleForReading.readData(ofLength: 5), Data("ready".utf8))
        guard case .verified(let root) = RunSystem.inspectNative(child.processIdentifier, true) else {
            return XCTFail("Dedicated client did not start")
        }
        monitor.observe([RunProcess(identity: root.identity, parentPID: root.parentPID, name: root.executable,
                                    projectID: "project", footprintBytes: 1)], complete: true)
        XCTAssertEqual(monitor.summaries.first?.state, .running)
        let frames = """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"highwater_health"}}
        {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"highwater_health"}}

        """
        try input.fileHandleForWriting.write(contentsOf: Data(frames.utf8))
        try input.fileHandleForWriting.close()
        let lines = read(output).split(separator: "\n")
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0, read(stderr))
        XCTAssertEqual(lines.count, 3)
        for line in lines.dropFirst() {
            let json = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? MCPServer.JSON
            let result = json?["result"] as? MCPServer.JSON
            let content = result?["structuredContent"] as? MCPServer.JSON
            XCTAssertEqual(content?["bound"] as? Bool, true, String(line))
        }
        let (query, _, data, _) = try cli(["query", "health", "--json"])
        let response = try JSONSerialization.jsonObject(with: Data(read(data).utf8)) as? MCPServer.JSON
        query.waitUntilExit()
        XCTAssertEqual(query.terminationStatus, 0)
        XCTAssertEqual(response?["bound"] as? Bool, false)
        XCTAssertEqual(response?["schemaVersion"] as? Int, 1)
    }
}
