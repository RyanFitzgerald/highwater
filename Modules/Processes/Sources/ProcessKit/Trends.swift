import Foundation

public struct ProcessLimits: Sendable {
    public var gainBytes: Int64 = 2 << 30
    public var fastStepBytes: Int64 = 128 << 20
    public var slowStepBytes: Int64 = 32 << 20
    public var newWorkers = 30
    public var survivingWorkers = 15
    public var cpuPercent = 200.0

    public init() {}
}

public enum MemoryRules {
    public static func fast(_ medians: [Int64], limits: ProcessLimits = .init()) -> Bool {
        guard medians.count == 5, medians.allSatisfy({ $0 >= 0 }),
              medians[4] - medians[0] >= limits.gainBytes else { return false }
        let steps = zip(medians.dropFirst(), medians).map(-)
        return steps[3] >= limits.fastStepBytes && steps.filter { $0 >= limits.fastStepBytes }.count >= 3
    }

    public static func slow(_ lows: [Int64], limits: ProcessLimits = .init()) -> Bool {
        guard lows.count == 11, lows.allSatisfy({ $0 >= 0 }),
              lows[10] - lows[0] >= limits.gainBytes else { return false }
        let steps = zip(lows.dropFirst(), lows).map(-)
        return steps.suffix(2).allSatisfy { $0 >= limits.slowStepBytes } &&
            steps.filter { $0 >= limits.slowStepBytes }.count >= 8 &&
            zip(steps, lows).allSatisfy { $0 >= -($1 / 4) }
    }
}

private struct Buckets {
    let width: TimeInterval
    let capacity: Int
    private(set) var completed: [Int64] = []
    private var samples: [Int64] = []
    private var start: TimeInterval?
    private var valid = true

    init(width: TimeInterval, capacity: Int) {
        self.width = width
        self.capacity = capacity
    }

    mutating func add(_ bytes: Int64, at time: TimeInterval) {
        let origin = start ?? time
        if time - origin >= width {
            if valid && samples.count >= (width == 30 ? 2 : 4) {
                if width == 30 {
                    let values = samples.sorted()
                    let a = values[(values.count - 1) / 2], b = values[values.count / 2]
                    completed.append(a + (b - a) / 2)
                } else if let low = samples.min() {
                    completed.append(low)
                }
                if completed.count > capacity { completed.removeFirst() }
            } else {
                completed.removeAll()
            }
            start = origin + width
            samples.removeAll(keepingCapacity: true)
            valid = true
        } else {
            start = origin
        }
        if samples.count < 128 { samples.append(bytes) } else { valid = false }
    }
}

struct Trend {
    private var fast = Buckets(width: 30, capacity: 5)
    private var slow = Buckets(width: 60, capacity: 11)
    private var previous: TimeInterval?
    var medians: [Int64] { fast.completed }
    var lows: [Int64] { slow.completed }

    mutating func observe(_ bytes: Int64?, at time: TimeInterval) {
        guard let bytes, bytes >= 0, time.isFinite else { self = Trend(); return }
        if let previous {
            if time == previous { return }
            if time < previous || time - previous > 25 { self = Trend() }
        }
        fast.add(bytes, at: time)
        slow.add(bytes, at: time)
        previous = time
    }
}

struct CPUWindow {
    private struct Interval {
        let start: TimeInterval
        let end: TimeInterval
        let percent: Double
    }
    private var intervals: [Interval] = []
    var current: Double? { intervals.last?.percent }

    var average: Double? {
        guard let end = intervals.last?.end, let first = intervals.first, first.start <= end - 300 else {
            return nil
        }
        return intervals.reduce(0) {
            $0 + $1.percent * ($1.end - max($1.start, end - 300))
        } / 300
    }

    mutating func append(_ value: Double?, from: TimeInterval?, to: TimeInterval) {
        guard let value, value.isFinite, value >= 0, let from, to > from, to - from <= 25 else {
            intervals.removeAll()
            return
        }
        if let last = intervals.last, last.end != from { intervals.removeAll() }
        intervals.append(Interval(start: from, end: to, percent: value))
        while let first = intervals.first, first.end <= to - 300 || intervals.count > 360 {
            intervals.removeFirst()
        }
    }

    static func percent(previous: Counter?, current: Counter?, elapsed: TimeInterval) -> Double? {
        guard let previous, let current, elapsed > 0, elapsed <= 25,
              previous.user <= current.user, previous.system <= current.system else { return nil }
        let cpu = (current.user - previous.user) + (current.system - previous.system)
        return cpu.isFinite ? 100 * cpu / elapsed : nil
    }
}
