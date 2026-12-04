import Foundation

/// Minimal ZIP writer (stored, no compression) for backups. Save files are small and
/// mostly incompressible state blobs, so storing keeps it fast and dependency-free.
final class ZipArchiveWriter {
    enum WriterError: LocalizedError {
        case tooLarge

        var errorDescription: String? {
            "La copia supera 4 GB. Borra estados guardados antiguos e inténtalo otra vez."
        }
    }

    private struct CentralEntry {
        let name: Data
        let crc: UInt32
        let size: UInt32
        let offset: UInt32
        let time: UInt16
        let date: UInt16
    }

    private let handle: FileHandle
    private var entries: [CentralEntry] = []
    private var offset: UInt64 = 0
    private static let chunkSize = 1 << 20

    init(url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)
    }

    deinit {
        try? handle.close()
    }

    func add(data: Data, as name: String, modified: Date = Date()) throws {
        try writeEntry(name: name, size: UInt64(data.count), crc: Self.crc32(0, data), modified: modified) {
            try handle.write(contentsOf: data)
        }
    }

    func add(file: URL, as name: String) throws {
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = UInt64(values.fileSize ?? 0)
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }

        var crc: UInt32 = 0
        while let chunk = try input.read(upToCount: Self.chunkSize), !chunk.isEmpty {
            crc = Self.crc32(crc, chunk)
        }
        try input.seek(toOffset: 0)

        try writeEntry(name: name, size: size, crc: crc, modified: values.contentModificationDate ?? Date()) {
            var remaining = size
            while remaining > 0, let chunk = try input.read(upToCount: Self.chunkSize), !chunk.isEmpty {
                let part = chunk.prefix(Int(min(UInt64(chunk.count), remaining)))
                try handle.write(contentsOf: part)
                remaining -= UInt64(part.count)
            }
            guard remaining == 0 else { throw CocoaError(.fileReadUnknown) }
        }
    }

    func finish() throws {
        let directoryOffset = offset
        var directory = Data()
        for entry in entries {
            directory.appendLE(UInt32(0x02014b50))
            directory.appendLE(UInt16(20))            // version made by
            directory.appendLE(UInt16(20))            // version needed
            directory.appendLE(UInt16(0x0800))        // UTF-8 names
            directory.appendLE(UInt16(0))             // stored
            directory.appendLE(entry.time)
            directory.appendLE(entry.date)
            directory.appendLE(entry.crc)
            directory.appendLE(entry.size)
            directory.appendLE(entry.size)
            directory.appendLE(UInt16(entry.name.count))
            directory.appendLE(UInt16(0))             // extra
            directory.appendLE(UInt16(0))             // comment
            directory.appendLE(UInt16(0))             // disk
            directory.appendLE(UInt16(0))             // internal attrs
            directory.appendLE(UInt32(0))             // external attrs
            directory.appendLE(entry.offset)
            directory.append(entry.name)
        }
        let directorySize = directory.count
        guard entries.count < 0xFFFF,
              directoryOffset + UInt64(directorySize) < UInt64(UInt32.max) else { throw WriterError.tooLarge }

        directory.appendLE(UInt32(0x06054b50))
        directory.appendLE(UInt16(0))                 // this disk
        directory.appendLE(UInt16(0))                 // directory disk
        directory.appendLE(UInt16(entries.count))
        directory.appendLE(UInt16(entries.count))
        directory.appendLE(UInt32(directorySize))
        directory.appendLE(UInt32(directoryOffset))
        directory.appendLE(UInt16(0))                 // comment length
        try handle.write(contentsOf: directory)
        try handle.close()
    }

    private func writeEntry(name: String, size: UInt64, crc: UInt32, modified: Date, body: () throws -> Void) throws {
        let nameData = Data(name.utf8)
        guard size < UInt64(UInt32.max), offset + size + 30 + UInt64(nameData.count) < UInt64(UInt32.max) else {
            throw WriterError.tooLarge
        }
        let (time, date) = Self.dosDateTime(modified)
        var header = Data()
        header.appendLE(UInt32(0x04034b50))
        header.appendLE(UInt16(20))
        header.appendLE(UInt16(0x0800))
        header.appendLE(UInt16(0))
        header.appendLE(time)
        header.appendLE(date)
        header.appendLE(crc)
        header.appendLE(UInt32(size))
        header.appendLE(UInt32(size))
        header.appendLE(UInt16(nameData.count))
        header.appendLE(UInt16(0))
        header.append(nameData)
        try handle.write(contentsOf: header)
        try body()

        entries.append(CentralEntry(name: nameData, crc: crc, size: UInt32(size), offset: UInt32(offset), time: time, date: date))
        offset += UInt64(header.count) + size
    }

    // MARK: - Helpers

    private static let crcTable: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 {
            value = (value & 1) != 0 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1
        }
        return value
    }

    static func crc32(_ crc: UInt32, _ data: Data) -> UInt32 {
        var value = ~crc
        crcTable.withUnsafeBufferPointer { table in
            data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                for byte in bytes {
                    value = table[Int((value ^ UInt32(byte)) & 0xFF)] ^ (value >> 8)
                }
            }
        }
        return ~value
    }

    private static func dosDateTime(_ date: Date) -> (UInt16, UInt16) {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year: Int = max((c.year ?? 1980) - 1980, 0)
        let hour: Int = c.hour ?? 0
        let minute: Int = c.minute ?? 0
        let second: Int = c.second ?? 0
        let month: Int = c.month ?? 1
        let dayOfMonth: Int = c.day ?? 1
        let timeBits: Int = (hour << 11) | (minute << 5) | (second / 2)
        let dateBits: Int = (year << 9) | (month << 5) | dayOfMonth
        return (UInt16(truncatingIfNeeded: timeBits), UInt16(truncatingIfNeeded: dateBits))
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8(value >> 8))
    }

    mutating func appendLE(_ value: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) {
            append(UInt8((value >> UInt32(shift)) & 0xFF))
        }
    }
}
