import Foundation
import Testing
@testable import TransferKit

private func block(_ count: Int64) -> TransferInterval {
  let bytes = TransferBytes(sentBytes: count, receivedBytes: 2 * count)
  return TransferInterval(seconds: 15, mac: bytes, rejectedRows: 0,
                          apps: ["app": bytes], partialApps: ["app"])
}

@Test func trafficIsBoundedAndClears() throws {
  let start = Calendar.current.startOfDay(for: Date()).addingTimeInterval(3600)
  var history = TrafficHistory()
  for i in 1...300 { try history.record(block(2), at: start.addingTimeInterval(Double(i) * 15)) }
  #expect(history.recent.count == 240)
  #expect(history.today.mac?.sentBytes == 600)
  #expect(history.today.apps["app"]?.receivedBytes == 1200)
  let last = try #require(history.recent.last)
  #expect(history.hour(ending: last.date).mac?.sentBytes == 480)
  #expect(history.hour(ending: last.date).partialApps.contains("app"))
  history.interrupt()
  try history.record(block(1), at: last.date.addingTimeInterval(300))
  #expect(history.recent.last?.epoch != last.epoch)
  #expect(history.today.partial)
  history.clear(at: last.date.addingTimeInterval(300))
  try history.record(block(5), at: last.date.addingTimeInterval(301))
  #expect(history.recent.isEmpty)
  #expect(history.today.mac == nil)
}

@Test func midnightDropsUnassignableBlock() throws {
  let midnight = Calendar.current.startOfDay(for: Date())
  var history = TrafficHistory()
  try history.record(block(3), at: midnight.addingTimeInterval(-8))
  try history.record(block(8), at: midnight.addingTimeInterval(7))
  try history.record(block(5), at: midnight.addingTimeInterval(22))
  #expect(history.today.mac?.sentBytes == 5)
  #expect(history.today.partial)
  #expect(history.hour(ending: midnight.addingTimeInterval(22)).mac?.sentBytes == 16)
}
