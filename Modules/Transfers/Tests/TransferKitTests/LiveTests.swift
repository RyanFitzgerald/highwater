import Darwin
import Foundation
import Testing

@testable import TransferKit

@Test func disabledByDefault() async {
  let monitor = TransferMonitor()
  await monitor.retry()
  await monitor.wake()
  let result = await monitor.snapshot()
  #expect(result.coverage == .disabled)
  #expect(result.helperPID == nil)
  #expect(result.observedAt == nil)
  #expect(result.alerts.isEmpty)
}

private func stopped(_ pid: Int32) -> Bool {
  kill(pid, 0) == -1 && errno == ESRCH
}

private let live = getenv("TRANSFERKIT_LIVE").map { String(cString: $0) } == "1"

@Suite(.serialized, .enabled(if: live))
struct HelperTests {
  @Test func localStream() async throws {
    let monitor = TransferMonitor()
    await monitor.setEnabled(true)
    let first = await monitor.snapshot()
    let pid = try #require(first.helperPID)
    let start = ProcessInfo.processInfo.systemUptime
    var footprints: [UInt64] = []
    var combined: [UInt64] = []
    let initial = try #require(NativeProcess.usage(getpid()))
    for _ in 0..<13 {
      try await Task.sleep(for: .seconds(5))
      let snapshot = await monitor.snapshot()
      try #require(snapshot.helperPID == pid, "Helper failed: \(snapshot.reason ?? "no reason")")
      if let usage = NativeProcess.usage(pid), let host = NativeProcess.usage(getpid()) {
        footprints.append(usage.ri_phys_footprint)
        combined.append(usage.ri_phys_footprint + host.ri_phys_footprint)
      }
    }
    let snapshot = await monitor.snapshot()
    let interval = try #require(snapshot.interval)
    #expect(snapshot.coverage == (interval.rejectedRows == 0 ? .live : .partial))
    #expect((12...18).contains(interval.seconds))
    #expect(interval.mac.sentBytes >= 0 && interval.mac.receivedBytes >= 0)
    #expect(interval.apps.isEmpty)
    #expect(snapshot.observedAt != nil)
    #expect(snapshot.alerts.isEmpty && snapshot.runs.isEmpty && snapshot.projects.isEmpty)
    if let usage = NativeProcess.usage(pid), let peak = footprints.max() {
      var timebase = mach_timebase_info_data_t()
      mach_timebase_info(&timebase)
      let seconds =
        (Double(usage.ri_user_time) + Double(usage.ri_system_time))
        * Double(timebase.numer) / Double(timebase.denom) / 1e9
      let elapsed = ProcessInfo.processInfo.systemUptime - start
      let host = try #require(NativeProcess.usage(getpid()))
      let hostSeconds =
        (Double(host.ri_user_time - initial.ri_user_time)
          + Double(host.ri_system_time - initial.ri_system_time))
        * Double(timebase.numer) / Double(timebase.denom) / 1e9
      print(
        "Helper CPU percent", 100 * seconds / elapsed, "peak footprint bytes", peak, "samples",
        footprints.count)
      print(
        "Helper + test process CPU percent", 100 * (seconds + hostSeconds) / elapsed,
        "peak footprint bytes", combined.max() ?? 0)
    }
    monitor.clearHistory()
    let cleared = await monitor.snapshot()
    #expect(cleared.interval == nil && cleared.observedAt == nil)
    #expect(cleared.projects.isEmpty && cleared.runs.isEmpty && cleared.alerts.isEmpty)
    #expect(stopped(pid))
    let fresh = try #require(cleared.helperPID)
    await monitor.sleep()
    #expect(stopped(fresh))
    #expect(await monitor.snapshot().coverage == .paused)
    await monitor.wake()
    let next = await monitor.snapshot()
    #expect(next.coverage == .warming)
    #expect(next.observedAt == nil && next.interval == nil)
    await monitor.setEnabled(false)
    #expect(stopped(try #require(next.helperPID)))
    await monitor.shutdown()
  }

  @Test func helperExitAndRetry() async throws {
    let monitor = TransferMonitor()
    await monitor.setEnabled(true)
    let crashed = try #require(await monitor.snapshot().helperPID)
    // Only signal the disposable helper that this test just started.
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    try #require(proc_pidinfo(crashed, PROC_PIDTBSDINFO, 0, &info, size) == size)
    try #require(info.pbi_ppid == getpid() && info.pbi_uid == getuid())
    try #require(kill(crashed, SIGTERM) == 0)
    for _ in 0..<60 {
      if await monitor.snapshot().coverage == .unavailable { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    let failed = await monitor.snapshot()
    #expect(failed.coverage == .unavailable && failed.helperPID == nil)
    #expect(failed.alerts.isEmpty && failed.projects.isEmpty && failed.runs.isEmpty)
    #expect(failed.retries == 1)
    await monitor.retry()
    let last = await monitor.snapshot()
    #expect(last.coverage == .warming && last.retries == 0)
    await monitor.shutdown()
    #expect(stopped(try #require(last.helperPID)))
    await monitor.setEnabled(true)
    #expect(await monitor.snapshot().helperPID == nil)
  }

}

@Test func sameUserInstanceAndImage() throws {
  let child = Process()
  child.executableURL = URL(fileURLWithPath: "/bin/sleep")
  child.arguments = ["20"]
  child.environment = [:]
  try child.run()
  defer {
    if child.isRunning { child.terminate() }
    child.waitUntilExit()
  }
  let pid = child.processIdentifier
  var info = proc_bsdinfo()
  let size = Int32(MemoryLayout<proc_bsdinfo>.size)
  try #require(proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size)
  let usage = try #require(NativeProcess.usage(pid))
  let image = UUID(uuid: usage.ri_uuid).uuidString.lowercased()
  func assignment(start: UInt64, uuid: String, uid: UInt32) -> TransferOwner {
    TransferOwner(
      pid: pid, startSeconds: start, startMicroseconds: info.pbi_start_tvusec,
      realUID: uid, effectiveUID: uid, executableID: uuid, projectID: "test")
  }
  let start = info.pbi_start_tvsec
  let correct = assignment(start: start, uuid: image, uid: getuid())
  #expect(NativeProcess.matches(correct))
  #expect(!NativeProcess.matches(assignment(start: start + 1, uuid: image, uid: getuid())))
  #expect(!NativeProcess.matches(assignment(start: start, uuid: UUID().uuidString, uid: getuid())))
  #expect(!NativeProcess.matches(assignment(start: start, uuid: image, uid: getuid() &+ 1)))
  child.terminate()
  child.waitUntilExit()
  #expect(!NativeProcess.matches(correct))
}
