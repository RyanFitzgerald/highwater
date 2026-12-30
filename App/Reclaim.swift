import HighwaterCore
import ProcessKit
import RunKit
import SwiftUI

struct ReclaimView: View {
  let model: Monitor
  @State private var files: ReclaimGroup?
  @State private var review: ReclaimStop?
  @State private var force: ProcessReview?
  private var reclaim: ReclaimModel { model.reclaim }

  var body: some View {
    let workers = reclaim.workers(model)
    let scan = reclaim.current(model)
    let locations = scan?.locations ?? []
    let runs = Set(workers.compactMap { $0.run?.id })
    let memory = workers.compactMap { $0.sample.footprintBytes }
    let measured = model.workers.snapshot != nil && !model.demo
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 14) {
        Stat(name: "Workers to review", symbol: "terminal", value: measured ? String(workers.count) : "—",
          detail: runs.count == 1 ? "1 tracked run" : "\(runs.count) tracked runs")
        Divider()
        Stat(name: "Worker memory", symbol: "memorychip",
          value: Measure.bytes(measured && memory.count == workers.count ? memory.reduce(0, +) : nil),
          detail: "Currently in use", color: .lagoon)
        Divider()
        Stat(name: "Storage to review", symbol: "internaldrive",
          value: Measure.bytes(scan.flatMap { ReclaimScan.total($0.locations) }),
          detail: "Estimated allocation", color: .violet)
        Divider()
        Stat(name: "Last scan", symbol: "clock", value: scan?.checked.formatted(date: .omitted, time: .shortened) ?? "—",
          detail: scan.map { Measure.age($0.checked, now: model.clock) + " ago" } ?? "On request")
      }.fixedSize(horizontal: false, vertical: true).panel()

      VStack(alignment: .leading, spacing: 0) {
        HStack {
          Text("Workers still running").font(.headline)
          Spacer()
          if !reclaim.kept.isEmpty {
            Button("Clear kept workers") { reclaim.kept.removeAll() }.buttonStyle(.link)
          }
        }.padding(14)
        if workers.isEmpty {
          Text(measured ? "No workers to review in the latest sample." : "Worker readings are unavailable.")
            .foregroundStyle(Color.muted).padding([.horizontal, .bottom], 14)
        } else {
          workerHeader
          ForEach(workers) { row in
            Divider()
            worker(row, workers)
          }
        }
      }.panel(0)
      VStack(alignment: .leading, spacing: 0) {
        HStack {
          Text("Storage to review").font(.headline)
          Spacer()
          if reclaim.scanning {
            ProgressView().controlSize(.small)
            Button("Cancel") { reclaim.cancel() }.buttonStyle(HWButton())
          } else {
            Button { reclaim.start(model) } label: {
              Label(scan == nil ? "Scan storage" : "Scan again", systemImage: "arrow.clockwise")
            }.buttonStyle(HWButton(primary: true)).disabled(model.demo || !model.active || model.benchmark)
          }
        }.padding(14)
        if let notice = reclaim.notice {
          Text(notice).foregroundStyle(Color.activeText).padding([.horizontal, .bottom], 14)
        }
        if !locations.isEmpty {
          HStack {
            Text("Category").frame(maxWidth: .infinity, alignment: .leading)
            Text("Locations").frame(width: 70)
            Text("Last change").frame(width: 102)
            Text("Estimated size ↓").frame(width: 110, alignment: .trailing)
            Color.clear.frame(width: 78)
          }.font(.callout).foregroundStyle(Color.muted).padding(.horizontal, 14)
            .frame(height: 30).background(Color.tableHeading)
          ForEach(ReclaimGroup.groups(locations)) { group in
            Divider()
            HStack {
              Text(group.category.rawValue).fontWeight(.medium).frame(maxWidth: .infinity, alignment: .leading)
              Text(String(group.items.count)).frame(width: 70)
              Text(group.items.compactMap(\.modified).max()?.formatted(date: .abbreviated, time: .omitted) ?? "—")
                .frame(width: 102)
              Text(Measure.bytes(group.total)).fontWeight(.medium).frame(width: 110, alignment: .trailing)
              Button("Review") { files = group }.buttonStyle(HWButton()).frame(width: 78).disabled(reclaim.scanning)
            }.padding(.horizontal, 14).frame(minHeight: 44)
          }
        } else if scan != nil {
          Text("No locations found in the folders Highwater could check.").padding([.horizontal, .bottom], 14)
        }
        Divider()
        VStack(alignment: .leading, spacing: 6) {
          if scan?.partial == true {
            Label("Partial scan. Some locations were unavailable or exceeded the scan limit.", systemImage: "exclamationmark.triangle")
              .foregroundStyle(Color.amber)
          }
          Text("Check watched projects, developer caches, test browsers, model folders and Docker storage on this Mac. Project exclusions apply. Shared files can affect totals.")
          if let scan {
            ForEach(scan.roots.filter { !$0.exclusions.isEmpty }) { root in
              Text(model.title(root) + " excludes " + root.exclusions.joined(separator: ", ")).textSelection(.enabled)
            }
          }
        }.font(.callout).foregroundStyle(Color.muted).padding(14)
      }.panel(0)
      Label("Inspect each item before you stop a worker or move a folder to the Trash.", systemImage: "info.circle")
        .font(.callout).foregroundStyle(Color.muted)
    }
    .sheet(item: $files) { ReclaimFileSheet(model: model, group: $0) }
    .sheet(item: $review) { ReclaimWorkerSheet(model: model, review: $0) }
    .sheet(item: $force) { ProcessReviewSheet(model: model, review: $0) }
    .onChange(of: model.roots) { reclaim.scan = nil; reclaim.cancel() }
  }

  private var workerHeader: some View {
    HStack {
      Text("Worker / session").frame(maxWidth: .infinity, alignment: .leading)
      Text("Port").frame(width: 72)
      Text("Memory ↓").frame(width: 90, alignment: .trailing)
      Text("Age").frame(width: 85, alignment: .trailing)
    }.font(.callout).foregroundStyle(Color.muted).padding(.horizontal, 14).frame(height: 30).background(Color.tableHeading)
  }

  private func worker(_ row: ReclaimWorker, _ workers: [ReclaimWorker]) -> some View {
    let kept = reclaim.kept.contains(row.id)
    let owner = row.run?.projectID ?? row.sample.projectID
    let project = model.roots.first(where: { $0.id == owner }).map(model.title)
    let label = model.sessions.archive.first { $0.id == row.run?.id }?.label
    let started = Date(timeIntervalSince1970: Double(row.id.startSeconds))
    return VStack(alignment: .leading, spacing: 7) {
      HStack {
        HStack {
          Text(row.sample.name).fontWeight(.semibold)
          Text("PID " + String(row.id.pid)).foregroundStyle(Color.muted)
          Text([label, project].compactMap { $0 }.joined(separator: " · ")).foregroundStyle(Color.muted)
        }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
        Text(row.ports).foregroundStyle(Color.activeText).lineLimit(1).frame(width: 72).help(row.ports)
        Text(Measure.bytes(row.sample.footprintBytes)).frame(width: 90, alignment: .trailing)
        Text(Measure.age(started, now: model.clock)).frame(width: 85, alignment: .trailing)
      }
      Text(row.reasons.joined(separator: " · ") + " · " + row.sample.explanation
        + " · Parent PID " + String(row.worker?.parentPID ?? row.sample.parentPID))
        .font(.callout).foregroundStyle(Color.muted)
      HStack {
        if let end = row.run?.endedAt {
          Text("Run ended " + Measure.age(end, now: model.clock) + " ago").foregroundStyle(Color.muted).lineLimit(1)
        }
        Spacer()
        Button("Inspect") { model.workers.inspected = ProcessTarget(id: row.id, name: row.sample.name) }
        Button(kept ? "Kept running ✓" : "Keep running") {
          if kept { reclaim.kept.remove(row.id) } else { reclaim.kept.insert(row.id) }
        }
        if let run = row.run, row.worker?.canStop == true {
          if row.worker?.canForceQuit == true {
            Button("Review Force Quit…") {
              force = ProcessReview(run: run, identity: row.id.runIdentity, action: .forceQuit)
            }.disabled(kept || !model.active || model.benchmark)
          } else {
            Button("Review stop…") {
              review = ReclaimStop(run: run, workers: workers.filter { $0.run?.id == run.id }, selected: row.id)
            }.disabled(kept || !model.active || model.benchmark)
          }
        } else { Text("Inspect only").foregroundStyle(Color.muted) }
      }.buttonStyle(HWButton())
    }.padding(.horizontal, 14).padding(.vertical, 10)
  }
}
