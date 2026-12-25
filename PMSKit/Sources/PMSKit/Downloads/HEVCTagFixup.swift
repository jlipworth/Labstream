import Foundation

/// #83: rewrite an MP4's HEVC sample-entry FourCC from `hev1` to `hvc1`.
///
/// AVFoundation decodes only `hvc1`-tagged HEVC; an `hev1`-tagged track renders black / "not
/// supported". When Jellyfin/Emby stream-COPY HEVC into a progressive MP4 they preserve the
/// source's `hev1` tag (the `hvc1`-forcing only happens on the HLS/fMP4 path). The two tags
/// describe the same bitstream — `hvc1` keeps the parameter sets in the sample description
/// (`hvcC`), `hev1` allows them inline — and for a stream-copied file from these servers the
/// `hvcC` box is already present, so flipping the FourCC is a lossless, byte-length-preserving
/// fixup (no re-encode, original video quality kept).
///
/// This is a deliberately MINIMAL, targeted edit: it finds occurrences of the ASCII bytes `hev1`
/// that are immediately followed (within the sample entry header) by an `hvcC` configuration box
/// and rewrites only those four bytes in place. It does NOT reparse the full box tree, so it
/// cannot corrupt offsets (every byte length is preserved) and it leaves non-HEVC files untouched.
public enum HEVCTagFixup {
    private static let hev1: [UInt8] = Array("hev1".utf8)
    private static let hvc1: [UInt8] = Array("hvc1".utf8)
    private static let hvcC: [UInt8] = Array("hvcC".utf8)
    private static let searchWindow = 256
    private static let fileChunkSize = 1024 * 1024
    internal static let defaultMetadataScanWindowSize: UInt64 = 64 * 1024 * 1024

    private static func hasConfigBox(in bytes: UnsafeBufferPointer<UInt8>, near start: Int, window: Int) -> Bool {
        var j = start
        let limit = min(bytes.count - 4, start + window)
        while j <= limit {
            if bytes[j] == hvcC[0], bytes[j + 1] == hvcC[1],
               bytes[j + 2] == hvcC[2], bytes[j + 3] == hvcC[3] {
                return true
            }
            j += 1
        }
        return false
    }

    /// Apply the fixup to a completed download file on disk. MP4 sample descriptions live in the
    /// `moov` metadata, not in the multi-GB `mdat` media payload. To keep headset finalization
    /// bounded, scan the union of the first and last 64 MiB windows and every top-level
    /// `moov` payload. Skip the header walk when the windows already cover the whole file.
    /// Returns the number of entries rewritten; 0 when nothing matched. Throws only on I/O.
    @discardableResult
    public static func rewriteFile(at url: URL) throws -> Int {
        try rewriteFile(at: url, metadataScanWindowSize: defaultMetadataScanWindowSize)
    }

    @discardableResult
    internal static func rewriteFile(at url: URL, metadataScanWindowSize: UInt64) throws -> Int {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }

        let fileSize = try handle.seekToEnd()
        guard fileSize > 0 else { return 0 }

        let window = min(metadataScanWindowSize, fileSize)
        let tailStart = fileSize - window
        var buffer = [UInt8](repeating: 0, count: fileChunkSize + carrySize)
        var rewritten = 0
        var pending = UInt64(0)..<window

        // The box walk yields payloads in file order. Flush only when a gap is certain.
        func include(_ range: Range<UInt64>) throws {
            guard !range.isEmpty else { return }
            if range.lowerBound <= pending.upperBound {
                pending = pending.lowerBound..<max(pending.upperBound, range.upperBound)
            } else {
                rewritten += try scanAndRewrite(handle: handle, range: pending, buffer: &buffer)
                pending = range
            }
        }

        if window < tailStart {
            try visitMovieBoxes(handle: handle, fileSize: fileSize, before: tailStart, visit: include)
        }
        try include(tailStart..<fileSize)
        rewritten += try scanAndRewrite(handle: handle, range: pending, buffer: &buffer)
        if rewritten > 0 {
            try handle.synchronize()
        }
        return rewritten
    }

    /// Read only headers while skipping media. Extended lengths and final size-zero boxes are
    /// valid; every malformed/truncated length stops the walk before seeking outside the file.
    private static func visitMovieBoxes(handle: FileHandle, fileSize: UInt64, before tailStart: UInt64,
                                        visit: (Range<UInt64>) throws -> Void) throws {
        var offset: UInt64 = 0
        while offset < tailStart {
            guard fileSize - offset >= 8 else { break }
            try handle.seek(toOffset: offset)
            let header = [UInt8](try handle.read(upToCount: 8) ?? Data())
            guard header.count == 8 else { break }
            let shortSize = header.prefix(4).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            var headerSize: UInt64 = 8
            let size: UInt64
            if shortSize == 1 {
                guard fileSize - offset >= 16 else { break }
                let extended = [UInt8](try handle.read(upToCount: 8) ?? Data())
                guard extended.count == 8 else { break }
                size = extended.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                headerSize = 16
            } else {
                size = shortSize == 0 ? fileSize - offset : shortSize
            }
            guard size >= headerSize, size <= fileSize - offset else { break }
            let end = offset + size // bounded by subtraction above; strictly advances
            if offset + headerSize < tailStart, header[4..<8].elementsEqual("moov".utf8) {
                try visit((offset + headerSize)..<end)
            }
            offset = end
        }
    }

    // A candidate needs both FourCCs and up to 256 intervening bytes. Defer incomplete
    // candidates until the next read so each marker is considered exactly once.
    private static let carrySize = 4 + searchWindow + 4 - 1

    private static func scanAndRewrite(handle: FileHandle, range: Range<UInt64>,
                                       buffer: inout [UInt8]) throws -> Int {
        var rewritten = 0
        var offset = range.lowerBound
        var carried = 0
        while offset < range.upperBound {
            let size = Int(min(UInt64(fileChunkSize), range.upperBound - offset))
            let base = offset - UInt64(carried)
            // Positional reads are independent of the header walk and in-place writes.
            try buffer.withUnsafeMutableBufferPointer { storage in
                let start = storage.baseAddress!
                let count = pread(handle.fileDescriptor, start + carried, size, off_t(offset))
                if count < 0 {
                    if errno == EINTR { return }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard count > 0 else { throw CocoaError(.fileReadUnknown) }
                offset += UInt64(count)
                let bytes = UnsafeBufferPointer(start: start, count: carried + count)
                carried = offset == range.upperBound ? 0 : min(carrySize, bytes.count)
                let limit = bytes.count - carried
                for i in 0..<limit where i + 4 <= bytes.count {
                    if bytes[i] == hev1[0], bytes[i + 1] == hev1[1],
                       bytes[i + 2] == hev1[2], bytes[i + 3] == hev1[3],
                       hasConfigBox(in: bytes, near: i + 4, window: searchWindow) {
                        try handle.seek(toOffset: base + UInt64(i))
                        try handle.write(contentsOf: Data(hvc1))
                        rewritten += 1
                    }
                }
                if carried > 0 {
                    memmove(start, start + limit, carried)
                }
            }
        }
        return rewritten
    }
}
