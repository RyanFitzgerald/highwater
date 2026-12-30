import Foundation

/// Repeated CSV headers open blocks. Only the next header can commit a block.
/// Never retain a process name, extra column, raw block or diagnostic message.
struct NettopParser {
  struct Boundary {
    let previous: [Int32: TransferBytes]?
    let rejectedRows: Int
  }

  private struct Columns {
    let count: Int
    let process: Int
    let received: Int
    let sent: Int
    let time: Int?

    init(_ fields: [String]) throws {
      func index(_ names: Set<String>) throws -> Int? {
        let matches = fields.indices.filter { names.contains(fields[$0]) }
        guard matches.count <= 1 else { throw TransferFailure.invalid }
        return matches.first
      }
      guard let received = try index(["bytes_in"]), let sent = try index(["bytes_out"]) else {
        throw TransferFailure.invalid
      }
      self.received = received
      self.sent = sent
      time = try index(["time"])
      count = fields.count
      // nettop leaves the process column unnamed. A trailing comma is common.
      if let named = try index(["process", "process_name"]) {
        process = named
      } else {
        let unnamed = fields.indices.filter { fields[$0].isEmpty && $0 != fields.count - 1 }
        guard unnamed.count == 1, let first = unnamed.first else { throw TransferFailure.invalid }
        process = first
      }
    }
  }

  static let lineLimit = 8_192
  static let rowLimit = 16_384
  private var line: [UInt8] = []
  private var columns: Columns?
  private var rows: [Int32: TransferBytes] = [:]
  private var rejected: Set<Int32> = []
  private var timestamp: String?
  private var lastTimestamp: String?
  private var blockSize = 0

  mutating func accept(_ byte: UInt8) throws -> Boundary? {
    guard byte == 10 else {
      guard line.count < Self.lineLimit else { throw TransferFailure.limit }
      line.append(byte)
      return nil
    }
    defer { line.removeAll(keepingCapacity: true) }
    if line.last == 13 { line.removeLast() }
    guard !line.isEmpty else { throw TransferFailure.invalid }
    let fields = try Self.csv(line)
    if fields.contains("bytes_in") || fields.contains("bytes_out") {
      let next = try Columns(fields)
      guard rejected.isEmpty || !rows.isEmpty else { throw TransferFailure.number }
      let boundary = Boundary(previous: columns == nil ? nil : rows, rejectedRows: rejected.count)
      columns = next
      rows = [:]
      rejected.removeAll()
      blockSize = 0
      if let timestamp { lastTimestamp = timestamp }
      timestamp = nil
      return boundary
    }

    blockSize += line.count
    guard rows.count + rejected.count < Self.rowLimit, blockSize <= 2_097_152 else {
      throw TransferFailure.limit
    }
    guard let columns, columns.count == fields.count else { throw TransferFailure.invalid }
    let process = fields[columns.process]
    guard let dot = process.lastIndex(of: "."), dot != process.startIndex,
      let pid = Int32(exactly: try Self.number(process[process.index(after: dot)...])),
      pid > 0
    else { throw TransferFailure.identifier }
    guard rows[pid] == nil, !rejected.contains(pid) else { throw TransferFailure.duplicate }
    if let time = columns.time {
      let value = fields[time]
      guard !value.isEmpty, value != lastTimestamp, timestamp == nil || timestamp == value else {
        throw TransferFailure.invalid
      }
      timestamp = value
    }
    // The system-wide stream also contains unrelated processes. Reject a
    // bad counter pair for that PID only. A tracked PID without a valid row
    // makes its scopes partial. An entirely invalid block fails validation.
    do {
      rows[pid] = try TransferBytes(
        sentBytes: Self.number(fields[columns.sent]),
        receivedBytes: Self.number(fields[columns.received]))
    } catch TransferFailure.number {
      rejected.insert(pid)
    }
    return nil
  }

  private static func number<S: StringProtocol>(_ value: S) throws -> Int64 {
    guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
      let number = Int64(value)
    else { throw TransferFailure.number }
    return number
  }

  private static func csv(_ bytes: [UInt8]) throws -> [String] {
    var fields: [String] = []
    var index = 0
    while true {
      guard fields.count < 64 else { throw TransferFailure.limit }
      var field: [UInt8] = []
      if index < bytes.count, bytes[index] == 34 {
        index += 1
        while true {
          guard index < bytes.count else { throw TransferFailure.invalid }
          let byte = bytes[index]
          index += 1
          if byte == 34 {
            guard index < bytes.count, bytes[index] == 34 else { break }
            index += 1
          }
          field.append(byte)
        }
      } else {
        let start = index
        while index < bytes.count, bytes[index] != 44 {
          guard bytes[index] != 34 else { throw TransferFailure.invalid }
          index += 1
        }
        field = Array(bytes[start..<index])
      }
      guard let value = String(bytes: field, encoding: .utf8) else { throw TransferFailure.invalid }
      fields.append(value)
      if index == bytes.count { return fields }
      guard bytes[index] == 44 else { throw TransferFailure.invalid }
      index += 1
    }
  }
}
