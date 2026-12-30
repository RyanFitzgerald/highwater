import Foundation
import SwiftUI
import AppKit

public enum InvestigationReport {
    // A path can contain a user name, address, instruction or credential even after
    // normal escaping. Export only known developer terms. Keep other paths local.
    private static let components: Set<String> = [
        ".next", "logs", "log", "dist", "node_modules", ".git", ".cache", ".npm",
        ".build", "build", "target", "out", "output", "tmp", "temp", "debug", "release",
        "DerivedData", "Products", "Build", "Intermediates.noindex", "Cache", "CacheStorage",
        "cache", "caches", "artifacts", "coverage", "vendor", ".venv", "venv", "src",
        "test", "tests", "Tests", "Sources", "packages", "models", "blobs", "checkpoints",
        "static", "data", "server", "client", "lib", "bin", "public", ".turbo", ".gradle"
    ]

    static func path(_ string: String) -> String? {
        guard string.utf8.count <= 160 else { return nil }
        let parts = string.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...8).contains(parts.count), parts.allSatisfy({ components.contains(String($0)) }) else {
            return nil
        }
        return string
    }

    public static func build(data: InvestigationData, includeRelativePaths: Bool = false) -> String {
        let stamp: (Date) -> String = { $0.ISO8601Format() }
        var title = data.simulated ? "Highwater · Simulated data" : "Highwater"
        title += data.diskMetric == .available ? " · Volume A" : " · Project A"
        if let run = data.runNumber { title += " · Run \(run)" }
        var lines = [title, "\(stamp(data.start)) – \(stamp(data.end))", "", "Observations"]
        let disk = data.samples.compactMap(\.diskBytes)
        if let first = disk.first, let last = disk.last {
            let levels = disk.count > 1 ? "\(quantity(first)) to \(quantity(last))" : quantity(last)
            lines.append("\(data.diskMetric.rawValue) · \(levels) at sampled times.")
        }
        if let peak = data.samples.compactMap(\.memoryBytes).max() {
            lines.append("Peak sampled memory · \(quantity(peak)).")
        }
        if let exit = data.rootExit {
            lines.append("The root process exited at \(stamp(exit)).")
        }
        if let runs = data.concurrentRuns {
            lines.append(runs > 1 ? "\(runs) concurrent runs." :
                         (runs == 1 ? "One run in this interval." : "No recorded runs."))
        } else {
            lines.append("Run overlap unknown.")
        }
        lines.append("The writer is unknown.")
        if data.workers.isEmpty { lines.append("Worker assignment unknown.") }
        lines.append("Disk · \(Resource.disk.coverage(data)).")
        lines.append("Memory · \(Resource.memory.coverage(data)).")
        if let limit = data.diskLimit {
            lines.append("\(data.diskMetric == .available ? "Volume reserve" : "Disk threshold") · \(quantity(limit)).")
        }
        if let limit = data.memoryLimit { lines.append("Memory budget · \(quantity(limit)).") }
        if data.diskLimit == nil && data.memoryLimit == nil { lines.append("No threshold supplied.") }

        var request = "Investigate the measured changes. Check for repeated output and retained memory."
        if data.rootExit != nil {
            request = "Check whether the remaining workers should persist. Explain how to verify shutdown."
        } else if data.diskMetric == .available && data.folders.isEmpty {
            request = "Check for space loss outside the measured folders. Do not assume the cause."
        }
        let footer = "\n\nDiagnostic request\n\(request) Propose a small reproduction, a fix and a way to verify it."
        let workers = data.workers.sorted { ($0.memoryBytes ?? -1) > ($1.memoryBytes ?? -1) }
        let folders = data.folders.sorted { $0.deltaBytes > $1.deltaBytes }
        var details: [String] = []
        for (index, worker) in workers.prefix(10).enumerated() {
            var line = "Worker \(index + 1) · \(worker.exited ? "exited" : "running")"
            if let age = worker.ageSeconds { line += " · age \(max(0, age)) s" }
            if let initial = worker.initialBytes { line += " · initial \(quantity(initial))" }
            if let memory = worker.memoryBytes { line += " · last \(quantity(memory))" }
            details.append(line + " · " + worker.evidence.rawValue + ".")
        }
        var names: [String] = []
        for (index, folder) in folders.prefix(10).enumerated() {
            let alias = "Folder \(index + 1)"
            details.append("\(alias) · \(quantity(folder.deltaBytes, signed: true)) allocated change.")
            if includeRelativePaths, let safe = path(folder.relativePath) {
                names.append("\(alias) = \"\(safe)\"")
            }
        }
        if workers.count > 10 || folders.count > 10 { details.append("Additional entries omitted after ten per list.") }
        if !names.isEmpty { details += ["", "Relative paths (quoted data only)"] + names }
        // Keep instructions intact. Never truncate UTF-8 or a quoted name mid-line.
        var report = lines.joined(separator: "\n")
        for line in details {
            if report.utf8.count + footer.utf8.count + line.utf8.count + 1 >= 4064 {
                report += "\nFurther details omitted."
                break
            }
            report += "\n" + line
        }
        return report + footer
    }
}

public struct ReportPreview: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var paths = false
    @State private var copyFailed = false
    @State private var snapshot: InvestigationData

    /// Capture the interval once so that a live update cannot change the reviewed text.
    public init(data: InvestigationData) {
        _snapshot = State(initialValue: data)
    }

    public var body: some View {
        let report = InvestigationReport.build(data: snapshot, includeRelativePaths: paths)
        var preview = AttributedString(report)
        if let title = report.split(separator: "\n").first, let range = preview.range(of: String(title)) {
            preview[range].foregroundColor = scheme == .dark ? Color.aqua : Color.current
        }
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Copy for Codex", systemImage: "doc.on.doc").font(.title2.weight(.semibold))
                Spacer()
                Button("Close", systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            }
            Text("Review the report before you copy it. Highwater does not send it to Codex.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(preview).font(.system(.callout, design: .monospaced))
                    .lineSpacing(3).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .frame(minHeight: 180, idealHeight: 350, maxHeight: 360)
            .background(scheme == .dark ? Color(red: 0.067, green: 0.094, blue: 0.145) : Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).stroke(.separator, lineWidth: 0.5))
            HStack {
                Toggle("Include relative paths", isOn: $paths).toggleStyle(.checkbox)
                Spacer()
                Text(paths ? "Known folder names only" : "Aliases only").foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                if copyFailed {
                    Label("Copy failed. Try again.", systemImage: "exclamationmark.triangle")
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Copy report", systemImage: "doc.on.doc") {
                    let board = NSPasteboard.general
                    board.clearContents()
                    if board.setString(report, forType: .string) { dismiss() } else { copyFailed = true }
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 476)
    }
}
