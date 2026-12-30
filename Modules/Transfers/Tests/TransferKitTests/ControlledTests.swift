import Darwin
import Foundation
import Testing

@testable import TransferKit

// The production filter excludes loopback. Exercise the same native reader and
// ledger with an alternate interface, then confirm the external filter stays quiet.
@Test(.enabled(if: ProcessInfo.processInfo.environment["HW_LOOPBACK_TEST"] == "1"))
func controlledTraffic() async throws {
  let generator = Process()
  generator.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
  generator.arguments = [
    "-I", "-c",
    """
    import socket,time
    with socket.socket() as listener, socket.socket() as sender:
        listener.bind(("127.0.0.1",0))
        listener.listen(1)
        sender.connect(listener.getsockname())
        receiver,_ = listener.accept()
        with receiver:
            def move(data):
                sender.sendall(data)
                assert receiver.recv(len(data),socket.MSG_WAITALL) == data
            move(b"x")
            print("ready",flush=True)
            for tick in range(68):
                if tick == 23:
                    for _ in range(256):
                        move(bytes(8192))
                move(b"x")
                time.sleep(1)
    """,
  ]
  let ready = Pipe()
  generator.standardOutput = ready
  try generator.run()
  let loopback = TransferMonitor(retryDelays: []) { queue, output, failure in
    try NettopHelper(queue: queue, loopbackTest: true, output: output, failure: failure)
  }
  let production = TransferMonitor()
  defer { if generator.isRunning { generator.terminate() } }
  let marker = ready.fileHandleForReading.readData(ofLength: 6)
  try #require(marker == Data("ready\n".utf8))
  let pid = generator.processIdentifier
  var bsd = proc_bsdinfo()
  let size = Int32(MemoryLayout<proc_bsdinfo>.size)
  try #require(proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size)
  let usage = try #require(NativeProcess.usage(pid))
  let worker = TransferOwner(
    pid: pid, startSeconds: bsd.pbi_start_tvsec, startMicroseconds: bsd.pbi_start_tvusec,
    realUID: bsd.pbi_ruid, effectiveUID: bsd.pbi_uid,
    executableID: UUID(uuid: usage.ri_uuid).uuidString, projectID: "test", runID: "run")
  try #require(NativeProcess.matches(worker))
  for monitor in [loopback, production] { await monitor.setEnabled(true) }
  for _ in 0..<13 {
    for monitor in [loopback, production] {
      await monitor.update([worker], uptime: ProcessInfo.processInfo.systemUptime)
    }
    try await Task.sleep(for: .seconds(5))
  }
  let sample = await loopback.snapshot()
  let external = await production.snapshot()
  loopback.clearHistory()
  let cleared = await loopback.snapshot()
  #expect(cleared.projects.isEmpty && cleared.runs.isEmpty)
  #expect(cleared.interval == nil && cleared.observedAt == nil)
  await loopback.shutdown()
  await production.shutdown()
  print(
    "Local counter", sample.coverage.rawValue, sample.reason ?? "",
    sample.projects["test"]?.total?.sentBytes ?? -1,
    sample.projects["test"]?.total?.receivedBytes ?? -1, "external", external.coverage.rawValue,
    external.projects["test"]?.total?.sentBytes ?? -1)
  let amount = try #require(sample.projects["test"]?.total)
  #expect(sample.runs["run"]?.total == amount)
  #expect((2_097_152...2_101_248).contains(amount.sentBytes))
  #expect((2_097_152...2_101_248).contains(amount.receivedBytes))
  #expect(external.observedAt != nil)
  #expect((external.projects["test"]?.total?.sentBytes ?? 0) == 0)
  #expect(external.alerts.isEmpty)
}
