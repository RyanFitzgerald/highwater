import Foundation
import Testing

@testable import TransferKit

@Test(arguments: [TransferFailure.missing, .denied, .cost, .metrics, .invalid, .launch, .limit])
func permanentFailure(_ error: TransferFailure) async {
  let monitor = TransferMonitor(retryDelays: [0, 0, 0]) { _, _, _ in throw error }
  await monitor.setEnabled(true)
  let failed = await monitor.snapshot()
  #expect(failed.coverage == .unavailable)
  #expect(failed.reason == error.rawValue)
  #expect(failed.helperPID == nil && failed.retries == 0)
  #expect(failed.alerts.isEmpty && failed.projects.isEmpty && failed.runs.isEmpty)
  await monitor.sleep()
  await monitor.wake()
  #expect(await monitor.snapshot().coverage == .unavailable)
  await monitor.setEnabled(false)
  #expect(await monitor.snapshot().coverage == .disabled)
}

@Test(arguments: [TransferFailure.timeout, .exited])
func transientFailure(_ error: TransferFailure) async throws {
  let monitor = TransferMonitor(retryDelays: [0, 0, 0]) { _, _, _ in throw error }
  await monitor.setEnabled(true)
  for _ in 0..<100 {
    if await monitor.snapshot().retries == 3 { break }
    try await Task.sleep(for: .milliseconds(5))
  }
  let failed = await monitor.snapshot()
  #expect(failed.coverage == .unavailable)
  #expect(failed.reason == error.rawValue)
  #expect(failed.retries == 3)
  #expect(failed.alerts.isEmpty && failed.helperPID == nil)
  await monitor.shutdown()
  #expect(await monitor.snapshot().coverage == .disabled)
}
