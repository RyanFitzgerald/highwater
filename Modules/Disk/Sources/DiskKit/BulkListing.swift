import Darwin

/// The kernel delivers one packed record per child, including its name. Request
/// just the metadata we use. Unsupported filesystems keep the readdir path.
final class BulkListing {
    private static let common = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) |
        attrgroup_t(ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE |
                    ATTR_CMN_MODTIME | ATTR_CMN_FLAGS | ATTR_CMN_FILEID)
    private let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 32 * 1024, alignment: 8)
    private var offset = 0
    private var remaining: Int32 = 0
    private var started = false
    private var attributes = attrlist()

    init(countLinks: Bool) {
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = Self.common
        attributes.fileattr = attrgroup_t(ATTR_FILE_ALLOCSIZE)
        if countLinks { attributes.fileattr |= attrgroup_t(ATTR_FILE_LINKCOUNT) }
    }

    deinit { buffer.deallocate() }

    enum Result {
        case end, skip
        case entry(String, stat)
    }

    func next(_ fd: Int32) throws -> Result? {
        if remaining == 0 {
            remaining = getattrlistbulk(fd, &attributes, buffer.baseAddress!, buffer.count,
                                        UInt64(FSOPT_PACK_INVAL_ATTRS))
            if remaining < 0 {
                if !started && (errno == ENOTSUP || errno == EINVAL || errno == ENOSYS) { return nil }
                throw DiskError.access
            }
            if remaining == 0 { return .end }
            started = true
            offset = 0
        }
        let begin = offset
        guard begin <= buffer.count - 4 else { throw DiskError.mapping }
        let size = Int(buffer.loadUnaligned(fromByteOffset: begin, as: UInt32.self))
        guard size >= 32, size <= buffer.count - begin else { throw DiskError.mapping }
        remaining -= 1
        offset += size
        // getattrlistbulk packs fields in bitmap order with 4-byte alignment,
        // including the 64-bit fields. Invalid common fields still occupy space.
        var cursor = begin + 4
        func read<T: BitwiseCopyable>(_ type: T.Type) throws -> T {
            guard cursor + MemoryLayout<T>.size <= offset else { throw DiskError.mapping }
            defer { cursor += MemoryLayout<T>.size }
            return buffer.loadUnaligned(fromByteOffset: cursor, as: type)
        }
        let returned = try read(attribute_set_t.self)
        guard returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 else { throw DiskError.mapping }
        let nameField = cursor
        let ref = try read(attrreference_t.self)
        let start = nameField + Int(ref.attr_dataoffset)
        let end = start + Int(ref.attr_length) - 1
        guard start >= cursor, end > start, end < offset, buffer[end] == 0,
              let name = String(bytes: buffer[start..<end], encoding: .utf8),
              !name.contains("/"), !name.utf8.contains(0) else { throw DiskError.mapping }
        if name == "." || name == ".." { return .skip }
        var info = stat()
        if returned.commonattr & Self.common == Self.common {
            info.st_dev = try read(dev_t.self)
            let type = try read(UInt32.self)
            info.st_mtimespec = try read(timespec.self)
            info.st_flags = try read(UInt32.self)
            info.st_ino = try read(ino_t.self)
            switch type {
            case 2: // VDIR
                info.st_mode = S_IFDIR
                return .entry(name, info)
            case 1: // VREG
                if returned.fileattr & attributes.fileattr == attributes.fileattr {
                    if attributes.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 {
                        info.st_nlink = nlink_t(clamping: try read(UInt32.self))
                    }
                    let allocation = try read(off_t.self)
                    if allocation >= 0 && allocation % 512 == 0 {
                        info.st_mode = S_IFREG
                        info.st_blocks = allocation / 512
                        return .entry(name, info)
                    }
                }
            default: return .skip
            }
        }
        // Never interpret incomplete metadata as a deletion.
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return .skip }
            throw DiskError.access
        }
        return .entry(name, info)
    }
}
