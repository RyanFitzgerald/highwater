// Private pipe protocol for disk-stress. Only this process is measured.
import Darwin
import DiskKit
import Foundation

func emit(_ fields: [String: Any]) {
    var message = try! JSONSerialization.data(withJSONObject: fields)
    message.append(10)
    FileHandle.standardOutput.write(message)
}

func sample() {
    var usage = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &usage) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    var scale = mach_timebase_info_data_t()
    guard result == 0, mach_timebase_info(&scale) == KERN_SUCCESS else { exit(1) }
    let ticks = usage.ri_user_time + usage.ri_system_time
    emit(["time": DispatchTime.now().uptimeNanoseconds,
          "cpu": Double(ticks) * Double(scale.numer) / Double(scale.denom) / 1e9,
          "footprint": usage.ri_phys_footprint, "peak": usage.ri_lifetime_max_phys_footprint,
          "written": usage.ri_diskio_byteswritten])
}

let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
let database = base.appendingPathComponent("store/disk.sqlite")
let monitor = DiskMonitor(databaseURL: database) { s in
    let d = s.diagnostics
    emit(["time": DispatchTime.now().uptimeNanoseconds, "id": s.id, "health": s.health.rawValue,
          "reason": s.reason ?? "", "bytes": s.totalBytes, "delta": s.deltaBytes,
          "files": s.filesVisited, "dirs": s.directoriesVisited, "depth": d.queueDepth,
          "peakDepth": d.peakQueueDepth, "coalesced": d.coalesced, "lost": d.lost,
          "store": d.databaseBytes + d.walBytes, "memoryOnly": d.memoryOnly])
}

emit(["lowPower": ProcessInfo.processInfo.isLowPowerModeEnabled,
      "thermal": ProcessInfo.processInfo.thermalState.rawValue])
while let request = readLine() {
    if request == "sample" {
        sample()
    } else {
        monitor.setRoots(request.split(separator: " ").map {
            DiskRoot(id: String($0), path: base.appendingPathComponent(String($0)).path)
        })
    }
}
let closed = DispatchSemaphore(value: 0)
monitor.stop { closed.signal() }
if closed.wait(timeout: .now() + 10) == .timedOut { exit(1) }
