import DiskKit
import Foundation
import HighwaterCore
import ProcessKit
import RunKit
import SwiftUI

struct ReclaimWorker: Identifiable {
  let sample: ProcessSample
  let run: RunSummary?
  let worker: RunWorker?
  let reasons: [String]
  var id: ProcessInstanceID { sample.id }
  var ports: String {
    if sample.listeningPorts.isEmpty { return sample.resourceCoverage == .live ? "None" : "—" }
    return sample.listeningPorts.map { ":\($0)" }.joined(separator: ", ")
  }
}

@MainActor @Observable final class ReclaimModel {
  var kept = Set<ProcessInstanceID>()
  var scan: ReclaimScan?
  var scanning = false
  var notice: String?
  @ObservationIgnored private var task: Task<Void, Never>?

  func workers(_ model: Monitor) -> [ReclaimWorker] {
    guard !model.demo, let snapshot = model.workers.snapshot else { return [] }
    let services = ["sourcekit-lsp", "tsserver", "rust-analyzer", "clangd", "gopls", "pyright"]
    let rows = snapshot.processes
    let grouped = Dictionary(grouping: rows.filter { $0.projectID != nil }) {
      [$0.projectID ?? "", $0.name.lowercased()]
    }
    let duplicates = Set(snapshot.duplicateServers.flatMap(\.instances))
    var membership = [RunIdentity: [(RunSummary, RunWorker)]]()
    for run in model.sessions.rows {
      for worker in run.workers { membership[worker.identity, default: []].append((run, worker)) }
    }
    return rows.compactMap { process -> ReclaimWorker? in
      let matches = membership[process.id.runIdentity] ?? []
      let match = matches.count == 1 ? matches.first : nil
      let name = process.name.lowercased()
      var reasons = [String]()
      if matches.contains(where: { $0.0.state == .ended }) { reasons.append("Run ended") }
      if duplicates.contains(process.id) { reasons.append("Possible duplicate server") }
      if (process.deletedOpenBytes ?? 0) > 0 { reasons.append("Deleted files open") }
      if let project = process.projectID {
        if process.parentPID == 1 && !process.listeningPorts.isEmpty { reasons.append("Reparented server") }
        if ["jest", "vitest", "watchman", "playwright", "puppeteer", "chromedriver", "geckodriver", "headless_shell"]
          .contains(where: name.contains) { reasons.append("Test or browser worker") }
        if services.contains(where: name.contains), (grouped[[project, name]]?.count ?? 0) > 1 {
          reasons.append("Multiple language services")
        }
      }
      if ["ollama", "llama-server", "lm studio"].contains(where: name.contains),
        let cpu = process.cpuFiveMinutePercent, cpu < 1 { reasons.append("Model below 1% CPU over 5 min") }
      guard !reasons.isEmpty else { return nil }
      return ReclaimWorker(sample: process, run: match?.0, worker: match?.1, reasons: reasons)
    }.sorted { ($0.sample.footprintBytes ?? -1) > ($1.sample.footprintBytes ?? -1) }
  }

  func current(_ model: Monitor) -> ReclaimScan? {
    guard !model.demo, scan?.roots == model.roots else { return nil }
    return scan
  }

  // Read only the last local observations. No IDs, process labels or paths cross this boundary.
  func candidates(model: Monitor) -> [[String: Any]] {
    var rows: [[String: Any]] = workers(model).filter { !kept.contains($0.id) }.map { row in
      var value: [String: Any] = ["kind": "worker", "reasons": row.reasons]
      value["project"] = row.run?.projectID ?? row.sample.projectID
      value["memoryBytes"] = row.sample.footprintBytes
      return value
    }
    for item in current(model)?.locations ?? [] {
      var value: [String: Any] = ["kind": "storage", "category": item.category.rawValue]
      let owners = model.roots.filter { Measure.contains(item.path, root: $0.path) }
      if owners.count == 1 { value["project"] = owners.first?.id }
      value["allocatedBytes"] = item.bytes
      rows.append(value)
    }
    return rows
  }

  func start(_ model: Monitor) {
    guard model.active, !model.demo, !model.benchmark, !scanning else { return }
    notice = nil
    scanning = true
    let roots = model.roots
    let home = model.testing ? nil : FileManager.default.homeDirectoryForCurrentUser.path
    task = Task {
      defer { scanning = false; task = nil }
      let work = Task.detached(priority: .utility) { try await ReclaimScan.inspect(roots, home: home) }
      let result = await withTaskCancellationHandler { try? await work.value } onCancel: { work.cancel() }
      guard !Task.isCancelled, model.active, !model.demo else { return }
      guard let result, roots == model.roots else { notice = "Scan incomplete. Check the project list and scan again."; return }
      scan = result
    }
  }

  func cancel() { task?.cancel() }

  func canMove(_ review: BuildReview, model: Monitor) -> Bool {
    let project = review.root
    guard model.active, !model.demo, !model.benchmark, !model.testing, !scanning,
      current(model)?.locations.contains(where: { $0.build == review }) == true,
      model.roots.contains(where: { $0.id == project.id && !$0.shared && $0.path == project.path }),
      let snapshot = model.workers.snapshot, snapshot.censusComplete,
      Date().timeIntervalSince(snapshot.observedAt) < 15,
      !model.sessions.rows.contains(where: { $0.projectID == project.id && ($0.state != .ended || !$0.workers.isEmpty) }),
      !snapshot.processes.contains(where: { $0.projectID == project.id || $0.directoryProjectID == project.id })
    else { return false }
    return !model.roots.contains { other in
      other.id != project.id && (Measure.contains(review.path.lowercased(), root: other.path.lowercased())
        || Measure.contains(other.path.lowercased(), root: project.path.lowercased()))
    }
  }
}
