import Compression
import Foundation

/// Minimal streaming ZIP reader (stored + deflate, ZIP64 aware) so `.zip` ROM sets can be
/// imported directly. Only entries whose extension a console supports are extracted.
enum ZipArchiveExtractor {
    enum ZipError: LocalizedError {
        case notZip
        case corrupt
        case encrypted(String)
        case unsupportedMethod(String, UInt16)
        case noGames

        var errorDescription: String? {
            switch self {
            case .notZip: return "No es un archivo .zip válido"
            case .corrupt: return "El .zip está dañado o incompleto"
            case .encrypted(let name): return "\(name) está protegido con contraseña"
            case .unsupportedMethod(let name, let method): return "\(name) usa una compresión no compatible (\(method))"
            case .noGames: return "El .zip no contiene ningún juego compatible"
            }
        }
    }

    private struct Entry {
        let name: String
        let method: UInt16
        let flags: UInt16
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
    }

    private static let chunkSize = 1 << 20

    static func extract(_ archive: URL, into directory: URL) throws -> [URL] {
        try extract(archive, into: directory, extensions: Set(ConsoleSpec.ordered.flatMap(\.supportedFormats)))
    }

    /// Extracts every entry whose extension is in `extensions` (lowercased), flattened into `directory`.
    static func extract(_ archive: URL, into directory: URL, extensions supported: Set<String>) throws -> [URL] {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }

        let entries = try readCentralDirectory(handle).filter { entry in
            let leaf = (entry.name as NSString).lastPathComponent
            return !entry.name.hasSuffix("/")
                && !entry.name.hasPrefix("__MACOSX/")
                && !leaf.hasPrefix(".")
                && supported.contains((leaf as NSString).pathExtension.lowercased())
        }
        guard !entries.isEmpty else { throw ZipError.noGames }

        var extracted: [URL] = []
        for entry in entries {
            let leaf = LocalLibrary.safeFileName((entry.name as NSString).lastPathComponent)
            let destination = LocalLibrary.uniqueURL(in: directory, name: leaf)
            do {
                try extract(entry, from: handle, to: destination)
                extracted.append(destination)
            } catch {
                try? FileManager.default.removeItem(at: destination)
                for url in extracted { try? FileManager.default.removeItem(at: url) }
                throw error
            }
        }
        return extracted
    }

    /// Extracts every file keeping its folders (used for KernelPlay backups).
    /// Entries with absolute paths or `..` components are skipped.
    static func extractPreservingPaths(_ archive: URL, into directory: URL) throws -> [URL] {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }

        var extracted: [URL] = []
        for entry in try readCentralDirectory(handle) where !entry.name.hasSuffix("/") {
            let parts = entry.name.split(separator: "/").map(String.init)
            guard !parts.isEmpty,
                  !entry.name.hasPrefix("/"),
                  !entry.name.hasPrefix("__MACOSX/"),
                  !parts.contains(".."),
                  !parts.contains(".") else { continue }
            let destination = parts.reduce(directory) { $0.appendingPathComponent($1) }
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try extract(entry, from: handle, to: destination)
            extracted.append(destination)
        }
        return extracted
    }

    // MARK: - Central directory

    private static func readCentralDirectory(_ handle: FileHandle) throws -> [Entry] {
        let fileSize = try handle.seekToEnd()
        guard fileSize >= 22 else { throw ZipError.notZip }

        let tailLength = UInt64(min(fileSize, 22 + 65_535 + 20))
        let tail = try read(handle, at: fileSize - tailLength, count: Int(tailLength))
        guard let eocd = lastIndex(of: 0x06054b50, in: tail) else { throw ZipError.notZip }

        var entryCount = UInt64(u16(tail, eocd + 10))
        var directorySize = UInt64(u32(tail, eocd + 12))
        var directoryOffset = UInt64(u32(tail, eocd + 16))

        // ZIP64: the locator sits right before the classic end record.
        if (entryCount == 0xFFFF || directoryOffset == 0xFFFF_FFFF || directorySize == 0xFFFF_FFFF),
           eocd >= 20, u32(tail, eocd - 20) == 0x07064b50 {
            let recordOffset = u64(tail, eocd - 20 + 8)
            let record = try read(handle, at: recordOffset, count: 56)
            guard u32(record, 0) == 0x06064b50 else { throw ZipError.corrupt }
            entryCount = u64(record, 32)
            directorySize = u64(record, 40)
            directoryOffset = u64(record, 48)
        }
        guard directorySize < 64 * 1024 * 1024, directoryOffset + directorySize <= fileSize else {
            throw ZipError.corrupt
        }

        let directory = try read(handle, at: directoryOffset, count: Int(directorySize))
        var entries: [Entry] = []
        var cursor = 0
        for _ in 0..<entryCount {
            guard cursor + 46 <= directory.count, u32(directory, cursor) == 0x02014b50 else { throw ZipError.corrupt }
            let flags = u16(directory, cursor + 8)
            let method = u16(directory, cursor + 10)
            var compressed = UInt64(u32(directory, cursor + 20))
            var uncompressed = UInt64(u32(directory, cursor + 24))
            let nameLength = Int(u16(directory, cursor + 28))
            let extraLength = Int(u16(directory, cursor + 30))
            let commentLength = Int(u16(directory, cursor + 32))
            var localOffset = UInt64(u32(directory, cursor + 42))

            let nameStart = cursor + 46
            guard nameStart + nameLength + extraLength <= directory.count else { throw ZipError.corrupt }
            let nameBytes = directory[nameStart..<nameStart + nameLength]
            let name = String(bytes: nameBytes, encoding: .utf8) ?? String(decoding: nameBytes, as: UTF8.self)

            // ZIP64 extended information extra field (0x0001).
            var extraCursor = nameStart + nameLength
            let extraEnd = extraCursor + extraLength
            while extraCursor + 4 <= extraEnd {
                let tag = u16(directory, extraCursor)
                let size = Int(u16(directory, extraCursor + 2))
                var field = extraCursor + 4
                if tag == 0x0001 {
                    if uncompressed == 0xFFFF_FFFF, field + 8 <= extraEnd { uncompressed = u64(directory, field); field += 8 }
                    if compressed == 0xFFFF_FFFF, field + 8 <= extraEnd { compressed = u64(directory, field); field += 8 }
                    if localOffset == 0xFFFF_FFFF, field + 8 <= extraEnd { localOffset = u64(directory, field) }
                }
                extraCursor += 4 + size
            }

            entries.append(Entry(
                name: name,
                method: method,
                flags: flags,
                compressedSize: compressed,
                uncompressedSize: uncompressed,
                localHeaderOffset: localOffset
            ))
            cursor = nameStart + nameLength + extraLength + commentLength
        }
        return entries
    }

    // MARK: - Entry extraction

    private static func extract(_ entry: Entry, from handle: FileHandle, to destination: URL) throws {
        let leaf = (entry.name as NSString).lastPathComponent
        if entry.flags & 0x1 != 0 { throw ZipError.encrypted(leaf) }
        guard entry.method == 0 || entry.method == 8 else { throw ZipError.unsupportedMethod(leaf, entry.method) }

        let local = try read(handle, at: entry.localHeaderOffset, count: 30)
        guard u32(local, 0) == 0x04034b50 else { throw ZipError.corrupt }
        let dataOffset = entry.localHeaderOffset + 30 + UInt64(u16(local, 26)) + UInt64(u16(local, 28))

        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else { throw ZipError.corrupt }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        try handle.seek(toOffset: dataOffset)

        if entry.method == 0 {
            var remaining = entry.compressedSize
            while remaining > 0 {
                let count = Int(min(UInt64(chunkSize), remaining))
                guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { throw ZipError.corrupt }
                try output.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }
            return
        }

        try inflate(from: handle, compressedSize: entry.compressedSize, into: output)
    }

    /// Raw DEFLATE (what ZIP stores) through `COMPRESSION_ZLIB`, which expects no zlib header.
    private static func inflate(from input: FileHandle, compressedSize: UInt64, into output: FileHandle) throws {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ZipError.corrupt
        }
        defer { compression_stream_destroy(stream) }

        let outputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { outputBuffer.deallocate() }

        var remaining = compressedSize
        var finished = false
        while !finished {
            let count = Int(min(UInt64(chunkSize), remaining))
            let chunk = count > 0 ? (try input.read(upToCount: count) ?? Data()) : Data()
            if count > 0 && chunk.isEmpty { throw ZipError.corrupt }
            remaining -= UInt64(chunk.count)
            let flags = remaining == 0 ? Int32(bitPattern: COMPRESSION_STREAM_FINALIZE.rawValue) : 0

            try chunk.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                stream.pointee.src_ptr = raw.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(outputBuffer)
                stream.pointee.src_size = chunk.count
                repeat {
                    stream.pointee.dst_ptr = outputBuffer
                    stream.pointee.dst_size = chunkSize
                    let status = compression_stream_process(stream, flags)
                    let produced = chunkSize - stream.pointee.dst_size
                    if produced > 0 {
                        try output.write(contentsOf: Data(bytes: outputBuffer, count: produced))
                    }
                    switch status {
                    case COMPRESSION_STATUS_END:
                        finished = true
                    case COMPRESSION_STATUS_OK:
                        break
                    default:
                        throw ZipError.corrupt
                    }
                    // Keep draining while the decoder fills the whole output buffer.
                    if finished || (stream.pointee.src_size == 0 && produced < chunkSize) { break }
                } while true
            }
            if remaining == 0 && !finished && chunk.isEmpty {
                throw ZipError.corrupt
            }
        }
    }

    // MARK: - Byte helpers (little endian)

    private static func read(_ handle: FileHandle, at offset: UInt64, count: Int) throws -> [UInt8] {
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: count), data.count == count else { throw ZipError.corrupt }
        return [UInt8](data)
    }

    private static func lastIndex(of signature: UInt32, in bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        var index = bytes.count - 22
        while index >= 0 {
            if u32(bytes, index) == signature { return index }
            index -= 1
        }
        return nil
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }

    private static func u64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        UInt64(u32(bytes, offset)) | UInt64(u32(bytes, offset + 4)) << 32
    }
}
