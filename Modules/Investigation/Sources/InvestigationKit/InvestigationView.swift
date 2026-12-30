import SwiftUI

public struct InvestigationView: View {
    private let data: InvestigationData
    private let onSelect: (InvestigationSample?) -> Void
    private let onReveal: ((InvestigationFolder) -> Void)?
    private let onCorrect: ((InvestigationWorker) -> Void)?
    @State private var selectedTime: Date?
    private enum Field { case folder, size, change, memory }
    @State private var folderOrder = RowOrder(column: Field.change)
    @State private var workerOrder = RowOrder(column: Field.memory)
    @State private var allFolders = false
    @State private var allWorkers = false

    public init(data: InvestigationData, onSelect: @escaping (InvestigationSample?) -> Void = { _ in },
                onReveal: ((InvestigationFolder) -> Void)? = nil,
                onCorrect: ((InvestigationWorker) -> Void)? = nil) {
        self.data = data
        self.onSelect = onSelect
        self.onReveal = onReveal
        self.onCorrect = onCorrect
    }

    private var selected: InvestigationSample? {
        guard let selectedTime, let point = data.nearest(to: selectedTime), point.time == selectedTime else { return nil }
        return point
    }

    private func select(_ time: Date?) {
        let point = time.flatMap(data.nearest)
        guard selectedTime != point?.time else { return }
        selectedTime = point?.time
        onSelect(point)
    }

    private var navigation: some View {
        let index = data.samples.firstIndex { $0.time == selectedTime }
        return HStack {
            if data.simulated { Label("Simulated", systemImage: "play.circle").font(.headline) }
            if let selected {
                Text(selected.time.formatted(date: .abbreviated, time: .standard)).monospacedDigit()
            } else {
                Text(data.start..<data.end, format: .interval.day().month().hour().minute())
                    .monospacedDigit().lineLimit(2)
            }
            Spacer()
            Button("Previous reading", systemImage: "chevron.left") {
                select(data.samples[(index ?? data.samples.count) - 1].time)
            }.labelStyle(.iconOnly).disabled(data.samples.isEmpty || index == 0)
            Button("Next reading", systemImage: "chevron.right") {
                select(data.samples[(index ?? -1) + 1].time)
            }.labelStyle(.iconOnly).disabled(data.samples.isEmpty || index == data.samples.count - 1)
            Button("Full interval") { select(nil) }.disabled(selected == nil)
        }.controlSize(.small)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            navigation
            TrendView(data: data, resource: .disk, selected: selected, choose: select)
            TrendView(data: data, resource: .memory, selected: selected, choose: select)
            folderPanel
            workerPanel
        }
        .onChange(of: selected?.time) { _, time in
            if time == nil { select(nil) }
            allFolders = false
            allWorkers = false
        }
    }

    private func heading(_ title: String, _ field: Field, _ order: Binding<RowOrder<Field>>) -> some View {
        let current = order.wrappedValue
        let arrow = current.ascending ? " ↑" : " ↓"
        return Button(title + (current.column == field ? arrow : "")) {
            order.wrappedValue.select(field, ascendingFirst: field == .folder)
        }.buttonStyle(.plain).help("Sort by " + title)
    }

    private var sortedFolders: [InvestigationFolder] {
        let rows = selected?.folders ?? data.folders
        switch folderOrder.column {
        case .folder: return folderOrder.sorted(rows) { $0.relativePath.lowercased() }
        case .size: return folderOrder.sorted(rows) { $0.sizeBytes }
        default: return folderOrder.sorted(rows) { $0.deltaBytes }
        }
    }

    private var folderPanel: some View {
        let folders = sortedFolders
        return Panel {
            Text("Folder changes").font(.headline)
            if folders.isEmpty {
                Text("No folder changes recorded for this interval.").foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 9) {
                    GridRow {
                        heading("Folder", .folder, $folderOrder)
                        heading("Size", .size, $folderOrder).gridColumnAlignment(.trailing)
                        heading("Disk change", .change, $folderOrder).gridColumnAlignment(.trailing)
                    }.font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    ForEach(folders.prefix(allFolders ? folders.count : 6)) { folder in
                        Divider().gridCellUnsizedAxes(.horizontal)
                        GridRow {
                            HStack {
                                Image(systemName: "folder.fill").foregroundStyle(Color.current)
                                Text(verbatim: folder.relativePath.isEmpty ? "Project root" : folder.relativePath)
                                    .lineLimit(1).truncationMode(.middle).help(folder.relativePath)
                                Spacer(minLength: 0)
                                if let onReveal {
                                    Button("Reveal in Finder", systemImage: "magnifyingglass") { onReveal(folder) }
                                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Reveal in Finder")
                                }
                            }
                            Text(quantity(folder.sizeBytes))
                            Text(quantity(folder.deltaBytes, signed: true)).fontWeight(.medium)
                        }
                    }
                }.monospacedDigit()
                if folders.count > 6 {
                    Button(allFolders ? "Show fewer folders" : "Show all \(folders.count) folders") { allFolders.toggle() }
                        .buttonStyle(.link)
                }
                let overlap = data.concurrentRuns.map { $0 > 1 ? "\($0) runs overlapped. " : "" } ?? ""
                Text(overlap + "The writer is unknown. Sizes are allocation estimates.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var workerPanel: some View {
        let workers = workerOrder.sorted(selected?.workers ?? data.workers) { $0.memoryBytes }
        return Panel {
            HStack {
                Text("Workers").font(.headline)
                Spacer()
                heading("Memory", .memory, $workerOrder).font(.caption).foregroundStyle(.secondary)
            }
            if workers.isEmpty {
                Text("No worker details recorded for this interval.").foregroundStyle(.secondary)
            }
            ForEach(workers.prefix(allWorkers ? workers.count : 6)) { worker in
                Divider()
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Why this project?").fontWeight(.medium)
                        Text(worker.evidence.rawValue)
                        if let age = worker.ageSeconds { Text("Age · \(age) s") }
                        if let cpu = worker.cpuPercent { Text("CPU · \(cpu, specifier: "%.1f")%") }
                        if let bytes = worker.transferBytes { Text("Estimated transfer · \(quantity(bytes))") }
                        if let onCorrect, !worker.exited {
                            Button("Change project for this instance…") { onCorrect(worker) }
                        }
                    }.font(.callout).foregroundStyle(.secondary)
                        .padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    HStack {
                        Text(verbatim: worker.name).lineLimit(1).truncationMode(.middle).help(worker.name)
                        if let pid = worker.pid { Text("PID " + String(pid)).foregroundStyle(.secondary) }
                        if worker.exited { Text("Exited").foregroundStyle(.secondary) }
                        Spacer()
                        Text(quantity(worker.memoryBytes)).fontWeight(.medium)
                    }
                }.monospacedDigit()
            }
            if workers.count > 6 {
                Button(allWorkers ? "Show fewer workers" : "Show all \(workers.count) workers") { allWorkers.toggle() }
                    .buttonStyle(.link)
            }
        }
    }
}
