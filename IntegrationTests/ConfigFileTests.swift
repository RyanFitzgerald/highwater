import Darwin
import XCTest

@testable import Highwater

final class ConfigFileTests: XCTestCase {
  private let files = FileManager.default

  private func fixture() throws -> URL {
    let folder = URL(fileURLWithPath: "/private/tmp/\(UUID().uuidString)", isDirectory: true)
    try files.createDirectory(
      at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    addTeardownBlock { try FileManager.default.removeItem(at: folder) }
    return folder
  }

  private func permissions(_ url: URL) throws -> Int {
    let attributes = try files.attributesOfItem(atPath: url.path)
    return try XCTUnwrap(attributes[.posixPermissions] as? Int)
  }

  func testReadDoesNotCreateFoldersAndSaveCreatesPrivateFiles() throws {
    let folder = try fixture()
    let url = folder.appendingPathComponent("first/second/config.json")
    let preview = try ConfigFile.read(url)
    XCTAssertEqual(preview.url, url)
    XCTAssertNil(preview.data)
    XCTAssertTrue(try files.contentsOfDirectory(atPath: folder.path).isEmpty)
    let bytes = Data("{}".utf8)
    XCTAssertNil(try preview.save(bytes))
    XCTAssertEqual(try ConfigFile.read(url).data, bytes)
    XCTAssertEqual(try permissions(url), 0o600)
    XCTAssertEqual(try permissions(url.deletingLastPathComponent()), 0o700)
    XCTAssertEqual(try permissions(folder.appendingPathComponent("first")), 0o700)
    XCTAssertThrowsError(try preview.save(Data()))
    XCTAssertEqual(try Data(contentsOf: url), bytes)
  }

  func testEachUpdatePreservesAnIndependentPrivateBackup() throws {
    let folder = try fixture()
    let url = folder.appendingPathComponent("client config.toml")
    let original = Data([0, 255, 13, 10])
    try original.write(to: url)
    try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    let first = try XCTUnwrap(ConfigFile.read(url).save(Data()))
    let second = try XCTUnwrap(ConfigFile.read(url).save(Data([1])))
    XCTAssertNotEqual(first, second)
    XCTAssertEqual(try Data(contentsOf: first), original)
    XCTAssertEqual(try Data(contentsOf: second), Data())
    XCTAssertEqual(try Data(contentsOf: url), Data([1]))
    for file in [first, second, url] { XCTAssertEqual(try permissions(file), 0o600) }
    XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).count, 3)
  }

  func testChangesReplacementAndRemovalInvalidatePreview() throws {
    let folder = try fixture()
    let url = folder.appendingPathComponent("config")
    try Data([1]).write(to: url)
    let preview = try ConfigFile.read(url)
    try Data([2]).write(to: url)
    XCTAssertThrowsError(try preview.save(Data()))
    XCTAssertEqual(try Data(contentsOf: url), Data([2]))
    try Data([1]).write(to: url, options: .atomic)
    XCTAssertThrowsError(try preview.save(Data()))
    try files.removeItem(at: url)
    XCTAssertThrowsError(try preview.save(Data()))
    XCTAssertTrue(try files.contentsOfDirectory(atPath: folder.path).isEmpty)
  }

  func testConcurrentSaveLeavesOriginalAlone() throws {
    let folder = try fixture()
    let url = folder.appendingPathComponent("config")
    try Data([1]).write(to: url)
    let preview = try ConfigFile.read(url)
    let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    XCTAssertGreaterThanOrEqual(fd, 0)
    defer { close(fd) }
    XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
    XCTAssertThrowsError(try preview.save(Data()))
    XCTAssertEqual(try Data(contentsOf: url), Data([1]))
    XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), ["config"])
  }

  func testRejectsLinksBeforeReadAndAfterPreview() throws {
    let folder = try fixture()
    let target = folder.appendingPathComponent("target")
    let bytes = Data("private value".utf8)
    try bytes.write(to: target)
    let preview = try ConfigFile.read(target)
    let link = folder.appendingPathComponent("link")
    try files.linkItem(at: target, to: link)
    XCTAssertThrowsError(try ConfigFile.read(target)) { error in
      XCTAssertFalse(error.localizedDescription.contains("private value"))
    }
    XCTAssertThrowsError(try preview.save(Data()))
    try files.removeItem(at: link)
    let missing = try ConfigFile.read(link)
    try files.createSymbolicLink(at: link, withDestinationURL: target)
    XCTAssertThrowsError(try ConfigFile.read(link))
    XCTAssertThrowsError(try missing.save(Data()))
    let subfolder = folder.appendingPathComponent("nested")
    let nested = subfolder.appendingPathComponent("target")
    let absent = try ConfigFile.read(nested)
    try files.createSymbolicLink(at: subfolder, withDestinationURL: folder)
    XCTAssertThrowsError(try ConfigFile.read(nested))
    XCTAssertThrowsError(try absent.save(Data()))
    XCTAssertEqual(try Data(contentsOf: target), bytes)
  }

  func testRejectsUnsafeTypesAndPermissions() throws {
    let folder = try fixture()
    let url = folder.appendingPathComponent("config")
    XCTAssertThrowsError(try ConfigFile.read(folder))
    XCTAssertEqual(mkfifo(url.path, 0o600), 0)
    XCTAssertThrowsError(try ConfigFile.read(url))
    try files.removeItem(at: url)
    try Data().write(to: url)
    XCTAssertThrowsError(try ConfigFile.read(url.appendingPathComponent("child")))
    try files.setAttributes([.posixPermissions: 0o666], ofItemAtPath: url.path)
    XCTAssertThrowsError(try ConfigFile.read(url))
    try files.setAttributes([.posixPermissions: 0o777], ofItemAtPath: folder.path)
    XCTAssertThrowsError(try ConfigFile.read(folder.appendingPathComponent("missing")))
  }

  func testSizeLimitAppliesToReadsAndWrites() throws {
    let folder = try fixture()
    let url = folder.appendingPathComponent("config")
    var bytes = Data(repeating: 1, count: 16 * 1024 * 1024)
    try bytes.write(to: url)
    let preview = try ConfigFile.read(url)
    XCTAssertEqual(preview.data?.count, bytes.count)
    bytes.append(2)
    XCTAssertThrowsError(try preview.save(bytes))
    XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).count, 1)
    try bytes.write(to: url)
    XCTAssertThrowsError(try ConfigFile.read(url))
  }
}
