import Foundation
import Testing
@testable import InvestigationKit

private struct Fixture {
    let root: URL
    private let fm = FileManager.default

    init() throws {
        let path = try #require(realpath(fm.temporaryDirectory.path, nil))
        defer { free(path) }
        root = URL(fileURLWithPath: String(cString: path)).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func directory(_ path: String) throws {
        try fm.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
    }

    func file(_ path: String, content: String = "fixture") throws {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    func choice(_ name: String, shared: Bool = false, exclusions: [String] = []) -> StorageRoot {
        StorageRoot(id: name, path: root.appendingPathComponent(name).path, shared: shared, exclusions: exclusions)
    }

    func remove() { try? fm.removeItem(at: root) }
}

@Test func storageChecksOnlyChosenRootsAndDoesNotReadGitTargets() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.file("outside/hidden.gguf")
    try fixture.file("project/.git", content: "gitdir: ../outside")
    try fixture.file("project/skipped/hidden.gguf")
    try fixture.file("project/weights.gguf")
    try fixture.file("project/other/Docker.raw")
    try fixture.file("project/.ollama/models/blobs/test")
    let fm = FileManager.default
    try fm.createSymbolicLink(atPath: fixture.root.path + "/project/escape", withDestinationPath: "../outside")
    try fm.createSymbolicLink(atPath: fixture.root.path + "/project/loop", withDestinationPath: ".")
    let roots = [fixture.choice("project", exclusions: ["skipped"])]
    let result = try await StorageInventory.inspect(roots: roots)
    #expect(!result.partial)
    #expect(Set(result.findings.map(\.relativePath)) == ["", "weights.gguf", ".ollama/models"])
    #expect(result.findings.first { $0.kind == .worktree }?.staleCandidate == false)
    let docker = try await StorageInventory.inspect(roots: roots, includeDocker: true)
    #expect(docker.findings.filter { $0.kind == .docker }.map(\.relativePath) == ["other/Docker.raw"])
    let symlink = try await StorageInventory.inspect(roots: [fixture.choice("project/escape")])
    #expect(symlink.partial && symlink.findings.isEmpty)
    let gitFile = try String(contentsOf: fixture.root.appendingPathComponent("project/.git"), encoding: .utf8)
    #expect(gitFile == "gitdir: ../outside")
}

@Test func repeatedDependenciesExcludeNestedRootsAndSharedCaches() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.file("a/node_modules/pkg/foo")
    try fixture.file("a/node_modules/pkg/node_modules/pkg/bar")
    try fixture.file("a/b/node_modules/pkg/foo")
    try fixture.file("a/vendor/pkg/foo")
    try fixture.file("cache/vendor/pkg/foo")
    let result = try await StorageInventory.inspect(roots: [
        fixture.choice("a"), fixture.choice("a/b"), fixture.choice("cache", shared: true)
    ])
    #expect(!result.partial)
    #expect(result.findings.count == 2)
    #expect(result.findings.allSatisfy { $0.kind == .dependency && $0.relativePath == "node_modules" })
    #expect(Set(result.findings.map(\.rootID)) == ["a", "a/b"])
}

@Test func worktreeCandidatesAndBoundedIncompleteScan() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.file("linked/.git")
    try fixture.file("repo/.git/worktrees/live/gitdir")
    try fixture.file("repo/.git/worktrees/locked/locked")
    try fixture.directory("repo/.git/worktrees/broken")
    let roots = [fixture.choice("linked"), fixture.choice("repo")]
    let result = try await StorageInventory.inspect(roots: roots, now: Date().addingTimeInterval(31 * 86400))
    #expect(Set(result.findings.filter(\.staleCandidate).map(\.relativePath)) == ["", ".git/worktrees/broken"])
    #expect(!result.partial)
    let limited = try await StorageInventory.inspect(roots: roots, entryLimit: 1)
    #expect(limited.partial)
    #expect(limited.entriesChecked == 1)
    #expect(limited.findings.allSatisfy { !$0.staleCandidate && $0.bytes == nil })
}

@Test func cancelledStorageRequestThrows() async {
    let request = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await StorageInventory.inspect(roots: [])
    }
    await #expect(throws: CancellationError.self) { try await request.value }
}

@Test func distinguishesWorkspaceCheckoutsFromPackagesInOneCheckout() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.directory("workspace/main/.git")
    try fixture.file("workspace/linked/.git")
    try fixture.directory("workspace/main/app/node_modules")
    try fixture.directory("workspace/linked/node_modules")
    try fixture.directory("workspace/main/a/.venv")
    try fixture.directory("workspace/main/b/.venv")
    let result = try await StorageInventory.inspect(roots: [fixture.choice("workspace")])
    let matches = result.findings.filter { $0.kind == .dependency }
    #expect(Set(matches.map(\.relativePath)) == ["main/app/node_modules", "linked/node_modules"])
}

@Test func dockerOnlyMeasuresSelectedLocalStorageAfterOptIn() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.file("com.docker.docker/Data/vms/0/data/Docker.raw")
    try fixture.file("com.docker.docker/docker/volumes/fixture")
    let roots = [fixture.choice("com.docker.docker", shared: true)]
    let disabled = try await StorageInventory.inspect(roots: roots)
    #expect(disabled.entriesChecked == 0)
    let enabled = try await StorageInventory.inspect(roots: roots, includeDocker: true)
    #expect(enabled.findings.count == 2)
    #expect(enabled.findings.allSatisfy { $0.kind == .docker && ($0.bytes ?? 0) > 0 })
}

@Test func cacheEstimatesExcludeLinksAndWithholdIncompleteCounts() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.file("cache/build", content: String(repeating: "x", count: 32000))
    try fixture.file("elsewhere/file", content: String(repeating: "a", count: 128000))
    let roots = [fixture.choice("cache", shared: true)]
    let initial = try await StorageInventory.inspect(roots: roots)
    let size = try #require(initial.allocatedByRoot["cache"])
    #expect(size > 0)
    try FileManager.default.createSymbolicLink(atPath: fixture.root.path + "/cache/link",
                                              withDestinationPath: "../elsewhere")
    let next = try await StorageInventory.inspect(roots: roots)
    #expect(next.allocatedByRoot["cache"] == size)
    let incomplete = try await StorageInventory.inspect(roots: roots, entryLimit: 1)
    #expect(incomplete.partial)
    #expect(incomplete.allocatedByRoot.isEmpty)
    let missing = try await StorageInventory.inspect(roots: [fixture.choice("missing")])
    #expect(missing.allocatedByRoot.isEmpty)
}
