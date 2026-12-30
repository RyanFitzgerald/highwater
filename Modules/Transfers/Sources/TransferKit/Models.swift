import Foundation

/// Identity checked at both ends of a network interval.
public struct TransferProcess: Sendable, Hashable {
  public let pid: Int32
  public let startSeconds: UInt64
  public let startMicroseconds: UInt64
  public let realUID: UInt32
  public let effectiveUID: UInt32
  public let executableID: String

  public init(
    pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64,
    realUID: UInt32, effectiveUID: UInt32, executableID: String
  ) {
    self.pid = pid
    self.startSeconds = startSeconds
    self.startMicroseconds = startMicroseconds
    self.realUID = realUID
    self.effectiveUID = effectiveUID
    self.executableID = executableID
  }

  func eligible(uid: UInt32) -> Bool {
    realUID == uid && effectiveUID == uid && uid != 0 && pid > 1
      && startSeconds > 0 && startMicroseconds < 1_000_000 && !executableID.isEmpty
  }
}

/// App membership is independent of project ownership and never authorizes an alert.
public struct TransferAppMember: Sendable, Hashable {
  public let process: TransferProcess
  public let appID: String

  public init(process: TransferProcess, appID: String) {
    self.process = process
    self.appID = appID
  }
}

public struct TransferOwner: Sendable, Hashable {
  public let process: TransferProcess
  public let projectID: String
  public let runID: String?

  public var pid: Int32 { process.pid }
  public var startSeconds: UInt64 { process.startSeconds }
  public var startMicroseconds: UInt64 { process.startMicroseconds }
  public var realUID: UInt32 { process.realUID }
  public var effectiveUID: UInt32 { process.effectiveUID }
  public var executableID: String { process.executableID }

  public init(
    pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64,
    realUID: UInt32, effectiveUID: UInt32, executableID: String,
    projectID: String, runID: String? = nil
  ) {
    let process = TransferProcess(
      pid: pid, startSeconds: startSeconds, startMicroseconds: startMicroseconds,
      realUID: realUID, effectiveUID: effectiveUID, executableID: executableID)
    self.init(process: process, projectID: projectID, runID: runID)
  }

  public init(process: TransferProcess, projectID: String, runID: String? = nil) {
    self.process = process
    self.projectID = projectID
    self.runID = runID
  }
}

public struct TransferBytes: Sendable, Equatable {
  public let sentBytes: Int64
  public let receivedBytes: Int64

  func adding(_ other: Self) throws -> Self {
    let (sent, sentOverflow) = sentBytes.addingReportingOverflow(other.sentBytes)
    let (received, receivedOverflow) = receivedBytes.addingReportingOverflow(other.receivedBytes)
    guard !sentOverflow, !receivedOverflow else { throw TransferFailure.invalid }
    return Self(sentBytes: sent, receivedBytes: received)
  }
}

public enum TransferCoverage: String, Sendable {
  case disabled, warming, live, partial, stale, paused, unavailable
}

public struct TransferEstimate: Sendable, Equatable {
  public let coverage: TransferCoverage
  public let fiveMinutes: TransferBytes?
  public let total: TransferBytes?
  public let totalIsPartial: Bool
}

public struct TransferAlert: Sendable, Equatable {
  public let projectID: String
  public let runIDs: [String]
  public let sentBytes: Int64
  public let thresholdBytes: Int64
  public let recovering: Bool
}

/// A single complete block. App measurements are a subset of the Mac estimate.
public struct TransferInterval: Sendable {
  public let seconds: TimeInterval
  public let mac: TransferBytes
  public let rejectedRows: Int
  public let apps: [String: TransferBytes]
  public let partialApps: Set<String>
}

public struct TransferSnapshot: Sendable {
  public let interval: TransferInterval?
  public let coverage: TransferCoverage
  public let reason: String?
  public let observedAt: Date?
  public let projects: [String: TransferEstimate]
  public let runs: [String: TransferEstimate]
  public let alerts: [TransferAlert]
  public let helperPID: Int32?
  public let retries: Int
  public internal(set) var history = TrafficHistory()
  public internal(set) var helperCost: HelperCost?
}

enum TransferFailure: String, Error {
  case missing = "The nettop executable is missing."
  case denied = "The system denied access to nettop."
  case invalid = "The nettop sample format failed validation."
  case cadence = "The nettop interval was missing or repeated."
  case identifier = "The nettop process identifier was ambiguous."
  case duplicate = "The nettop block contained a duplicate process identifier."
  case number = "The nettop sample contained an invalid number."
  case diagnostic = "The nettop helper reported an error."
  case limit = "The transfer data exceeded a collection limit."
  case timeout = "No complete nettop sample arrived for 60 seconds."
  case exited = "The nettop helper stopped unexpectedly."
  case cost = "The nettop helper exceeded the resource limit."
  case metrics = "The system could not verify the nettop helper cost."
  case launch = "The system could not start nettop."

  var transient: Bool { self == .timeout || self == .exited }
}
