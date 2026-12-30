import Foundation
import CoreServices

struct Event {
    let path: String
    let flags: UInt32
    let cursor: UInt64

    func has(_ flag: Int) -> Bool { flags & UInt32(flag) != 0 }
    var dropped: Bool {
        has(kFSEventStreamEventFlagUserDropped) || has(kFSEventStreamEventFlagKernelDropped)
    }
}

private final class Handler {
    let receive: (Event) -> Void
    init(_ receive: @escaping (Event) -> Void) { self.receive = receive }
}

final class Stream {
    private let reference: FSEventStreamRef
    private var running = false

    init(location: Location, since cursor: UInt64?, queue: DispatchQueue,
         receive: @escaping (Event) -> Void) throws {
        let handler = Handler(receive)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(handler).toOpaque(),
            retain: { UnsafeRawPointer(Unmanaged<Handler>.fromOpaque($0!).retain().toOpaque()) },
            release: { Unmanaged<Handler>.fromOpaque($0!).release() },
            copyDescription: nil
        )
        let flags = UInt32(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)
        let stream = withExtendedLifetime(handler) {
            FSEventStreamCreateRelativeToDevice(
                nil, { _, context, count, raw, flags, ids in
                    guard let context else { return }
                    let handler = Unmanaged<Handler>.fromOpaque(context).takeUnretainedValue()
                    let paths = raw.assumingMemoryBound(to: UnsafePointer<CChar>.self)
                    for i in 0..<count {
                        handler.receive(Event(path: String(cString: paths[i]), flags: flags[i], cursor: ids[i]))
                    }
                }, &context, location.device, [location.relative] as CFArray,
                cursor ?? UInt64.max, 0.25, flags
            )
        }
        guard let stream else { throw DiskError.stream }
        reference = stream
        FSEventStreamSetDispatchQueue(reference, queue)
        running = FSEventStreamStart(reference)
        if !running { throw DiskError.stream }
    }

    func flush() { FSEventStreamFlushAsync(reference) }

    deinit {
        if running { FSEventStreamStop(reference) }
        FSEventStreamInvalidate(reference)
        FSEventStreamRelease(reference)
    }
}
