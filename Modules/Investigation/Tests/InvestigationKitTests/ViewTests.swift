import Foundation
import SwiftUI
import Testing
@testable import InvestigationKit

@MainActor @Test func inspectorRendersInBothAppearances() throws {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let workers = [InvestigationWorker(id: "one", name: "node", pid: 42, memoryBytes: 2 << 30, evidence: .directory)]
    let folders = [InvestigationFolder(relativePath: ".next/logs", deltaBytes: 6 << 30, sizeBytes: 7 << 30)]
    var samples: [InvestigationSample] = []
    for i in 0...10 {
        let disk: Int64 = Int64(38 - i) << 30
        let memory: Int64 = Int64(i * 180 + 512) << 20
        samples.append(InvestigationSample(time: start.addingTimeInterval(Double(i) * 60), diskBytes: disk,
                                          memoryBytes: memory, diskGap: i == 5))
    }
    let data = InvestigationData(start: start, end: start.addingTimeInterval(600), samples: samples,
                                 folders: folders, workers: workers, diskMetric: .available,
                                 diskLimit: 10 << 30, concurrentRuns: 2, simulated: true)
    for scheme in [ColorScheme.light, .dark] {
        let view = InvestigationView(data: data).padding(16).frame(width: scheme == .light ? 680 : 430)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, scheme)
        try checkRender(view, name: "inspector-\(scheme)")
        let preview = ReportPreview(data: data)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, scheme)
        try checkRender(preview, name: "report-\(scheme)")
    }
}


@MainActor private func checkRender(_ view: some View, name: String) throws {
    let renderer = ImageRenderer(content: view)
    let image = try #require(renderer.cgImage)
    #expect(image.height > 300)
    if let path = ProcessInfo.processInfo.environment["INVESTIGATION_RENDER_DIR"] {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: name.hasSuffix("dark") ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: path).appendingPathComponent("\(name).png"))
    }
}
