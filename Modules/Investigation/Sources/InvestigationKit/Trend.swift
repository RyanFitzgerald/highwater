import Foundation

struct TrendPoint: Identifiable {
    let time: Date
    let bytes: Int64
    let segment: Int
    var id: Date { time }
}

struct Trend {
    let points: [TrendPoint]
    let isolated: Set<Date>
    let domain: ClosedRange<Double>
    let ticks: [Double]

    init(data: InvestigationData, resource: Resource, limit: Int64?, width: Double) {
        var series = [TrendPoint]()
        var segment = 0
        for sample in data.samples {
            guard let bytes = resource.value(sample) else { segment += 1; continue }
            if resource.gap(sample) { segment += 1 }
            series.append(TrendPoint(time: sample.time, bytes: bytes, segment: segment))
        }
        let low = min(0, Double(series.map(\.bytes).min() ?? 0), Double(limit ?? 0))
        let high = max(0, Double(series.map(\.bytes).max() ?? 0), Double(limit ?? 0))
        let spacing = max(1, (high - low) / 4)
        let scale = pow(1024, floor(log2(spacing) / 10))
        let steps: [Double] = [1, 2, 2.5, 4, 5, 8, 10, 16, 20, 25, 32, 50, 64, 100, 128, 200, 256, 400, 512, 1024]
        let unit = ceil(scale * (steps.first { $0 * scale >= spacing } ?? 1024))
        let bottom = floor(low / unit) * unit
        let top = max(bottom + unit, ceil(high / unit) * unit)
        domain = bottom...top
        ticks = series.isEmpty && limit == nil ? [] : Array(stride(from: bottom, through: top, by: unit))
        let buckets = max(1, Int(width / 6))
        if series.count > buckets * 4 {
            let duration = max(1, data.end.timeIntervalSince(data.start))
            // Keep the first, low, high and last reading per time bucket.
            // Segment IDs survive decimation, so no line can cross a missing span.
            let groups = Dictionary(grouping: series.indices) { index in
                Int(series[index].time.timeIntervalSince(data.start) / duration * Double(buckets))
            }
            let less: (Int, Int) -> Bool = { series[$0].bytes < series[$1].bytes }
            var keep = Set<Int>()
            for indices in groups.values {
                keep.formUnion([indices.first, indices.min(by: less), indices.max(by: less), indices.last].compactMap { $0 })
            }
            series = keep.sorted().map { series[$0] }
        }
        points = series
        isolated = Set(series.indices.compactMap { i in
            if i > 0 && series[i - 1].segment == series[i].segment { return nil }
            if i + 1 < series.count && series[i + 1].segment == series[i].segment { return nil }
            return series[i].time
        })
    }
}
