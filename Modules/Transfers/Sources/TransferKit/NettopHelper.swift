import Darwin
import Foundation

enum NativeProcess {
  static func usage(_ pid: Int32) -> rusage_info_v2? {
    var info = rusage_info_v2()
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
      }
    }
    return result == 0 ? info : nil
  }

  static func matches(_ owner: TransferOwner) -> Bool { matches(owner.process) }

  static func matches(_ owner: TransferProcess) -> Bool {
    func identity() -> Bool {
      var bsd = proc_bsdinfo()
      let size = Int32(MemoryLayout<proc_bsdinfo>.size)
      guard proc_pidinfo(owner.pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size else { return false }
      return bsd.pbi_pid == owner.pid && bsd.pbi_uid == owner.effectiveUID
        && bsd.pbi_ruid == owner.realUID && bsd.pbi_start_tvsec == owner.startSeconds
        && bsd.pbi_start_tvusec == owner.startMicroseconds
    }
    guard owner.pid != getpid(), owner.effectiveUID == getuid(), owner.realUID == getuid(),
      identity(), let usage = usage(owner.pid)
    else { return false }
    let image = UUID(uuid: usage.ri_uuid)
    return image.uuidString != "00000000-0000-0000-0000-000000000000"
      && image == UUID(uuidString: owner.executableID) && identity()
  }

  static func checkCost(_ pid: Int32, elapsed: TimeInterval) throws -> HelperCost {
    var timebase = mach_timebase_info_data_t()
    guard elapsed > 0, let usage = usage(pid), mach_timebase_info(&timebase) == KERN_SUCCESS,
      timebase.denom != 0, usage.ri_phys_footprint > 0
    else { throw TransferFailure.metrics }
    let cpu =
      (Double(usage.ri_user_time) + Double(usage.ri_system_time))
      * Double(timebase.numer) / Double(timebase.denom) / 1e9
    // The helper alone must not consume the entire combined idle budget.
    guard usage.ri_phys_footprint <= 100 * 1_048_576, elapsed < 60 || cpu <= elapsed * 0.01 else {
      throw TransferFailure.cost
    }
    return HelperCost(cpuPercent: 100 * cpu / elapsed, footprintBytes: usage.ri_phys_footprint,
                      bytesWritten: usage.ri_diskio_byteswritten,
                      idleWakeupsPerSecond: Double(usage.ri_pkg_idle_wkups) / elapsed)
  }
}

/// The monitor owns this object on its utility queue. Dispatch reads at most
/// one chunk per event so shutdown and the watchdog cannot starve.
final class NettopHelper {
  static let arguments = [
    "-n", "-x", "-P", "-d", "-L", "0", "-s", "15",
    "-t", "external", "-J", "bytes_in,bytes_out",
  ]
  private let process = Process()
  private var readers: [DispatchSourceRead] = []
  var pid: Int32 { process.processIdentifier }

  convenience init(queue: DispatchQueue, output: @escaping @Sendable ([UInt8]) -> Void,
                   failure: @escaping @Sendable (TransferFailure) -> Void) throws {
    try self.init(queue: queue, loopbackTest: false, output: output, failure: failure)
  }

  init(
    queue: DispatchQueue, loopbackTest: Bool, output: @escaping @Sendable ([UInt8]) -> Void,
    failure: @escaping @Sendable (TransferFailure) -> Void
  ) throws {
    let path = "/usr/bin/nettop"
    guard access(path, X_OK) == 0 else {
      throw errno == ENOENT ? TransferFailure.missing : TransferFailure.denied
    }

    // On macOS 26 nettop block-buffers a regular pipe for longer than the
    // watchdog timeout. A raw pseudo-terminal gives line-buffered CSV.
    var master: Int32 = -1
    var slave: Int32 = -1
    guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw TransferFailure.launch }
    let reader = FileHandle(fileDescriptor: master, closeOnDealloc: true)
    let writer = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
    defer { try? writer.close() }
    var settings = termios()
    guard tcgetattr(slave, &settings) == 0 else { throw TransferFailure.launch }
    cfmakeraw(&settings)
    guard tcsetattr(slave, TCSANOW, &settings) == 0,
      fcntl(master, F_SETFD, FD_CLOEXEC) == 0,
      fcntl(slave, F_SETFD, FD_CLOEXEC) == 0
    else { throw TransferFailure.launch }

    let errors = Pipe()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = loopbackTest ? Self.arguments.map { $0 == "external" ? "loopback" : $0 } : Self.arguments
    process.environment = ["LC_ALL": "C"]
    // Keep this private input pipe open and empty. On macOS 26 nettop
    // repeatedly polls EOF when its input is /dev/null.
    process.standardInput = Pipe()
    process.standardOutput = writer
    process.standardError = errors
    do {
      try process.run()
    } catch {
      throw TransferFailure.launch
    }
    for (handle, diagnostic) in [(reader, false), (errors.fileHandleForReading, true)] {
      let fd = handle.fileDescriptor
      let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
      source.setEventHandler {
        var buffer = [UInt8](repeating: 0, count: 8_192)
        let size = read(fd, &buffer, buffer.count)
        if size < 0 && (errno == EINTR || errno == EAGAIN) { return }
        guard size > 0 else {
          failure(.exited)
          return
        }
        if diagnostic {
          // Never log or forward raw stderr.
          let message = String(decoding: buffer.prefix(size), as: UTF8.self).lowercased()
          failure(
            message.contains("permission") || message.contains("permitted") ? .denied : .diagnostic)
        } else {
          output(Array(buffer.prefix(size)))
        }
      }
      source.setCancelHandler { try? handle.close() }
      readers.append(source)
      source.resume()
    }
  }

  func stop() {
    for source in readers { source.cancel() }
    readers.removeAll()
    if process.isRunning {
      process.terminate()
      // Wait on the utility queue only. Never wait indefinitely during app termination.
      for _ in 0..<50 where process.isRunning { usleep(10_000) }
      if process.isRunning, process.processIdentifier > 1 {
        kill(process.processIdentifier, SIGKILL)
        for _ in 0..<50 where process.isRunning { usleep(10_000) }
      }
    }
  }

  deinit { stop() }
}
