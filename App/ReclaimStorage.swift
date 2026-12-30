import DiskKit
import Foundation
import HighwaterCore
import InvestigationKit

enum ReclaimCategory: String, CaseIterable, Sendable {
  case build = "Build artifacts"
  case dependencies = "Dependencies"
  case logs = "Generated logs"
  case derived = "Derived data"
  case packages = "Package caches"
  case browsers = "Test browsers"
  case models = "Model files"
  case docker = "Docker allocation"
  case worktrees = "Old worktrees"

  var guidance: String {
    switch self {
    case .build: "The next build can take longer. Only verified SwiftPM module folders can move to the Trash."
    case .dependencies: "Use the package manager. A new installation can require downloads."
    case .logs: "Check the logs for diagnostic information before you remove them."
    case .derived: "Use Xcode to manage shared build data. Xcode may need to index the project again."
    case .packages: "Use the package manager. Other projects can use these packages."
    case .browsers: "Use the test runner. You may need to download the browsers again."
    case .models: "Use the model manager. A model download can take a long time."
    case .docker: "Use Docker Desktop. Disk images can contain persistent data."
    case .worktrees: "Check for local changes in Git. Some locations can be submodules."
    }
  }
}

struct ReclaimLocation: Identifiable, Sendable {
  let category: ReclaimCategory
  let path: String
  let bytes: Int64?
  let modified: Date?
  var build: BuildReview?
  var id: String { path }
}

struct ReclaimScan: Sendable {
  let roots: [Root]
  var locations = [ReclaimLocation]()
  var partial = false
  var checked = Date()

  // A worktree or a dependency can contain another result. Count only the outer allocation.
  static func total(_ rows: [ReclaimLocation]) -> Int64? {
    var seen = Set<String>()
    var sum: Int64 = 0
    for row in rows.sorted(by: { $0.path.count < $1.path.count }) {
      if seen.contains(where: { Measure.contains(row.path, root: $0) }) { continue }
      guard let bytes = row.bytes, bytes >= 0, bytes <= Int64.max - sum else { return nil }
      seen.insert(row.path)
      sum += bytes
    }
    return sum
  }

  static func inspect(_ roots: [Root], home: String?) async throws -> Self {
    var result = Self(roots: roots)
    var known = [String: ReclaimCategory]()
    var projects = [StorageRoot]()
    func add(_ root: Root, _ relative: String, _ category: ReclaimCategory) {
      let key = relative.lowercased()
      guard !root.exclusions.contains(where: {
        let exclusion = $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return Measure.contains(key, root: exclusion) || Measure.contains(exclusion, root: key)
      }) else { return }
      let path = root.path + "/" + relative
      var info = stat()
      if fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0, info.st_mode & S_IFMT == S_IFDIR {
        known[path] = category
      } else if errno != ENOENT { result.partial = true }
    }
    for root in roots {
      try Task.checkCancellation()
      projects.append(StorageRoot(id: root.id, path: root.path, shared: root.shared, exclusions: root.exclusions))
      guard !root.shared else { continue }
      for name in ["node_modules", ".venv", "venv", "Pods", "vendor"] { add(root, name, .dependencies) }
      for name in ["build", "dist", ".next", "target", ".nuxt"] { add(root, name, .build) }
      for name in ["logs", ".logs", "test-results"] { add(root, name, .logs) }
      let scope = DiskRoot(id: root.id, path: root.path, exclusions: root.exclusions)
      let verified = BuildReview.inspect(scope)
      if verified.isEmpty { add(root, ".build", .build) }
      for review in verified {
        result.locations.append(ReclaimLocation(category: .build, path: review.path, bytes: review.bytes,
          modified: review.modified, build: review))
      }
    }
    if let home {
      let account = Root(path: home, shared: true)
      add(account, "Library/Developer/Xcode/DerivedData", .derived)
      for name in ["Library/Caches/org.swift.swiftpm", ".npm/_cacache", "Library/Caches/Homebrew", "Library/Caches/pip"] {
        add(account, name, .packages)
      }
      for name in ["Library/Caches/ms-playwright", ".cache/puppeteer", "Library/Caches/Cypress"] {
        add(account, name, .browsers)
      }
      for name in [".ollama/models", ".lmstudio/models", ".cache/huggingface/hub"] { add(account, name, .models) }
      add(account, "Library/Containers/com.docker.docker/Data/vms", .docker)
    }
    let folders = known.keys.sorted().map { StorageRoot(id: $0, path: $0, shared: true) }
    let sizes = try await StorageInventory.inspect(roots: folders, includeDocker: true)
    result.partial = result.partial || sizes.partial
    func record(_ category: ReclaimCategory, _ path: String, _ bytes: Int64?) {
      var info = stat()
      guard fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else { result.partial = true; return }
      result.locations.append(ReclaimLocation(category: category, path: path, bytes: bytes,
        modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))))
    }
    for (path, category) in known { record(category, path, sizes.allocatedByRoot[path]) }
    let inventory = try await StorageInventory.inspect(roots: projects, includeDocker: true)
    result.partial = result.partial || inventory.partial
    for finding in inventory.findings {
      guard let root = projects.first(where: { $0.id == finding.rootID }) else { continue }
      let path = root.path + (finding.relativePath.isEmpty ? "" : "/" + finding.relativePath)
      guard !result.locations.contains(where: { $0.path == path || Measure.contains(path, root: $0.path) }) else { continue }
      switch finding.kind {
      case .worktree where finding.staleCandidate: record(.worktrees, path, finding.bytes)
      case .model: record(.models, path, finding.bytes)
      case .docker: record(.docker, path, finding.bytes)
      case .dependency where !path.hasSuffix("/.build"): record(.dependencies, path, finding.bytes)
      default: break
      }
    }
    result.locations.sort { ($0.bytes ?? -1) > ($1.bytes ?? -1) }
    result.checked = Date()
    return result
  }
}
