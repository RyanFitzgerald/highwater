import Foundation

/// All mutable state and helper callbacks are confined to queue. No synchronous
/// process launches, waits or native identity lookups run on the caller.
public final class TransferMonitor: @unchecked Sendable {
  private let queue = DispatchQueue(label: "Highwater.TransferKit", qos: .utility)
  private var ledger = TransferLedger(uid: getuid())
  private var traffic = TrafficHistory()
  private var helperCost: HelperCost?
  private var parser = NettopParser()
  private var helper: NettopHelper?
  private var timer: DispatchSourceTimer?
  private var started: TimeInterval = 0
  private var generation: UInt64 = 0
  private var enabled = false
  private var sleeping = false
  private var closed = false
  private var failure: TransferFailure?
  private var retries = 0
  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  typealias Launch =
    @Sendable (
      DispatchQueue, @escaping @Sendable ([UInt8]) -> Void,
      @escaping @Sendable (TransferFailure) -> Void
    ) throws -> NettopHelper
  private let launch: Launch
  private let retryDelays: [Int]

  public convenience init() {
    self.init(retryDelays: [5, 15, 45], launch: NettopHelper.init)
  }

  init(retryDelays: [Int], launch: @escaping Launch) {
    self.retryDelays = retryDelays
    self.launch = launch
  }

  private func perform<T: Sendable>(_ body: @escaping @Sendable (TransferMonitor) -> T) async -> T {
    await withCheckedContinuation { continuation in
      queue.async { continuation.resume(returning: body(self)) }
    }
  }

  public func setEnabled(_ enabled: Bool) async {
    await perform { monitor in
      guard !monitor.closed, enabled != monitor.enabled else { return }
      monitor.enabled = enabled
      monitor.retries = 0
      monitor.failure = nil
      if enabled {
        monitor.start()
      } else {
        monitor.reset()
      }
    }
  }

  public func setThreshold(sentBytes: Int64) async {
    await perform { monitor in
      if sentBytes > 0 { monitor.ledger.threshold = sentBytes }
    }
  }

  public func update(
    _ owners: [TransferOwner], members: [TransferAppMember] = [],
    uptime: TimeInterval, complete: Bool = true
  ) async {
    await perform { monitor in
      guard monitor.helper != nil else { return }
      do {
        try monitor.ledger.update(owners, members: members, uptime: uptime, complete: complete)
      } catch { monitor.fail(error as? TransferFailure ?? .invalid) }
    }
  }

  public func endRun(_ id: String) async {
    await perform { $0.ledger.endRun(id) }
  }

  public func removeProject(_ id: String) async {
    await perform { $0.ledger.removeProject(id) }
  }

  public func resetContinuity() async {
    await perform { monitor in
      guard monitor.helper != nil else { return }
      monitor.stop()
      monitor.start()
    }
  }

  public func sleep() async {
    await perform { monitor in
      monitor.sleeping = true
      monitor.stop()
    }
  }

  public func wake() async {
    await perform { monitor in
      guard monitor.sleeping else { return }
      monitor.sleeping = false
      if monitor.failure == nil
        || monitor.failure?.transient == true && monitor.retries < monitor.retryDelays.count
      {
        monitor.start()
      }
    }
  }

  public func retry() async {
    await perform { monitor in
      guard monitor.enabled, monitor.failure != nil else { return }
      monitor.stop()
      monitor.retries = 0
      monitor.failure = nil
      monitor.start()
    }
  }

  public func shutdown() async {
    await perform { monitor in
      monitor.closed = true
      monitor.enabled = false
      monitor.failure = nil
      monitor.reset()
    }
  }

  private func reset() {
    stop()
    let threshold = ledger.threshold
    traffic = TrafficHistory()
    ledger = TransferLedger(uid: getuid())
    ledger.threshold = threshold
  }

  public func clearHistory() {
    queue.async {
      let running = self.helper != nil
      if running { self.stop() }
      let threshold = self.ledger.threshold
      self.ledger = TransferLedger(uid: getuid())
      self.ledger.threshold = threshold
      self.traffic.clear(at: Date())
      if running { self.start() }
    }
  }

  public func snapshot() async -> TransferSnapshot {
    await perform { monitor in
      let state: TransferCoverage
      var reason: String?
      if !monitor.enabled {
        state = .disabled
      } else if monitor.sleeping {
        state = .paused
      } else if let failure = monitor.failure {
        state = .unavailable
        reason = failure.rawValue
      } else if monitor.now - (monitor.ledger.lastComplete ?? monitor.started) > 35 {
        state = .stale
        reason = "Waiting for the next complete nettop sample."
      } else if monitor.ledger.observedAt == nil {
        state = .warming
      } else if monitor.ledger.partial {
        state = .partial
        reason =
          monitor.ledger.interval?.rejectedRows == 0
          ? "Some project workers could not be verified or measured."
          : "Some processes reported invalid counts. Their traffic is excluded."
      } else {
        state = .live
      }
      var snapshot = monitor.ledger.snapshot(
        state: state, reason: reason, pid: monitor.helper?.pid, retries: monitor.retries)
      snapshot.history = monitor.traffic
      snapshot.helperCost = monitor.helperCost
      return snapshot
    }
  }

  private func start() {
    guard enabled, !sleeping, !closed, helper == nil else { return }
    failure = nil
    started = now
    let ticket = generation
    do {
      helper = try launch(
        queue,
        { [weak self] chunk in
          guard let self, self.generation == ticket else { return }
          self.consume(chunk)
        },
        { [weak self] reason in
          guard let self, self.generation == ticket else { return }
          self.fail(reason)
        })
    } catch {
      fail(error as? TransferFailure ?? .launch)
      return
    }

    let watchdog = DispatchSource.makeTimerSource(queue: queue)
    watchdog.setEventHandler { [weak self] in
      guard let self, self.generation == ticket else { return }
      self.fail(.timeout)
    }
    timer = watchdog
    watchdog.schedule(deadline: .now() + 60, leeway: .milliseconds(100))
    watchdog.resume()
  }

  private func consume(_ chunk: [UInt8]) {
    guard let helper else { return }
    do {
      for byte in chunk {
        guard let boundary = try parser.accept(byte) else { continue }
        let time = now
        if time - (ledger.lastComplete ?? started) >= 60 { throw TransferFailure.timeout }
        helperCost = try NativeProcess.checkCost(helper.pid, elapsed: time - started)
        let previous = ledger.observedAt
        try ledger.boundary(
          boundary.previous, rejectedRows: boundary.rejectedRows, at: time, date: Date()
        ) { owner in
          owner.pid != helper.pid && NativeProcess.matches(owner)
        }
        if let date = ledger.observedAt, date != previous, let interval = ledger.interval {
          try traffic.record(interval, at: date)
        } else if previous != nil && ledger.observedAt == nil { traffic.interrupt() }
        if ledger.lastComplete == time {
          timer?.schedule(deadline: .now() + 60, leeway: .milliseconds(100))
        }
      }
    } catch { fail(error as? TransferFailure ?? .invalid) }
  }

  private func stop() {
    generation &+= 1
    timer?.cancel()
    timer = nil
    helper?.stop()
    helper = nil
    parser = NettopParser()
    helperCost = nil
    traffic.interrupt()
    ledger.interrupt()
  }

  private func fail(_ reason: TransferFailure) {
    stop()
    failure = reason
    guard reason.transient, retries < retryDelays.count, enabled, !sleeping else { return }
    let delay = retryDelays[retries]
    retries += 1
    let ticket = generation
    queue.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in
      guard let self, self.generation == ticket else { return }
      self.start()
    }
  }

  deinit { timer?.cancel() }
}
