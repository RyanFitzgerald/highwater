import Foundation
import Metal

/// Query only on request. Enumerating devices does not switch the active GPU.
public struct GraphicsSnapshot: Sendable, Equatable {
    public struct Device: Sendable, Equatable {
        public let name: String
        public let unifiedMemory: Bool
        public let recommendedWorkingSetBytes: UInt64?
    }

    public let sampledAt: Date
    public let elapsedSeconds: TimeInterval
    public let devices: [Device]

    public static func read() -> Self {
        let start = ProcessInfo.processInfo.systemUptime
        // Metal counter samples and command-buffer timings describe submitted work.
        // Neither they nor the working-set recommendation measure system GPU load.
        let devices = MTLCopyAllDevices().map { device in
            let limit = device.recommendedMaxWorkingSetSize
            return Device(name: device.name, unifiedMemory: device.hasUnifiedMemory,
                          recommendedWorkingSetBytes: limit > 0 ? limit : nil)
        }
        return Self(sampledAt: Date(), elapsedSeconds: ProcessInfo.processInfo.systemUptime - start,
                    devices: devices)
    }
}
