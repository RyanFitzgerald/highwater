import Foundation
import Testing
@testable import ProcessKit

private struct Vector: Decodable {
    let id: String
    let rule: String
    let values: [Int64]
    let gap: Bool?
    let fires: Bool?
}

@Test func specificationMemoryVectors() throws {
    let url = try #require(Bundle.module.url(forResource: "rules", withExtension: "json", subdirectory: "Fixtures"))
    let vectors = try JSONDecoder().decode([Vector].self, from: Data(contentsOf: url))
    var count = 0
    for vector in vectors where vector.rule == "slow" || vector.rule == "fast" {
        let bytes = vector.values.map { $0 << 20 }
        var trend = Trend()
        let width = vector.rule == "slow" ? 60 : 30
        for second in stride(from: 0, through: bytes.count * width, by: 10) {
            if vector.gap == true && (100...140).contains(second) { continue }
            trend.observe(bytes[min(bytes.count - 1, second / width)], at: Double(second))
        }
        let result = vector.rule == "slow" ? MemoryRules.slow(trend.lows) : MemoryRules.fast(trend.medians)
        #expect(result == vector.fires, "Vector \(vector.id)")
        count += 1
    }
    #expect(count == 9)
}

@Test func completedBucketsOnly() {
    var trend = Trend()
    for (index, bytes) in [1, 1, 5, 9, 3, 7].enumerated() {
        trend.observe(Int64(bytes), at: Double(index * 5))
    }
    #expect(trend.medians.isEmpty)
    trend.observe(10, at: 30)
    #expect(trend.medians == [4])
    trend.observe(20, at: 40)
    trend.observe(4, at: 50)
    trend.observe(1, at: 60)
    #expect(trend.lows == [1])
    #expect(trend.medians == [4, 10])
    trend.observe(1, at: 86)
    #expect(trend.lows.isEmpty && trend.medians.isEmpty)
    trend.observe(nil, at: 90)
    for _ in 0..<10 { trend.observe(10, at: 100) }
    trend.observe(10, at: 125)
    trend.observe(10, at: 130)
    trend.observe(10, at: 155)
    trend.observe(10, at: 160)
    #expect(trend.lows == [10])
    #expect(trend.medians == [10, 10])
}

@Test func insufficientAndDuplicateSamples() {
    var trend = Trend()
    for time in [0,0,0,0,20,40,60] { trend.observe(4, at: Double(time)) }
    #expect(trend.lows.isEmpty)
    #expect(trend.medians.isEmpty)
    trend.observe(nil, at: 61)
    for time in [70, 80, 90, 100] { trend.observe(Int64.max, at: Double(time)) }
    #expect(trend.medians == [Int64.max])
    #expect(!MemoryRules.fast([Int64.min, 0, 0, 0, Int64.max]))
    #expect([Int64.max, 1].byteSum() == nil)
}

@Test func weightedCPUAndReset() {
    var window = CPUWindow()
    let counter = Counter(user: 20, system: 10)
    #expect(CPUWindow.percent(previous: Counter(user: 21, system: 0), current: counter, elapsed: 10) == nil)
    #expect(CPUWindow.percent(previous: Counter(user: 10, system: 5), current: counter, elapsed: 10) == 150)
    for step in 0..<12 {
        let t = Double(step * 25)
        window.append(100, from: t, to: t + 5)
        window.append(200, from: t + 5, to: t + 25)
    }
    #expect(window.average == 180)
    window.append(400, from: 300, to: 302)
    #expect(window.average == 182)
    window.append(200, from: 302, to: 328)
    #expect(window.average == nil)
}
