import Foundation
import Compression
import CryptoKit
import Darwin

/// 只读 ZIP 解包，够 EPUB 用（store + deflate）。
/// ponytail: 不支持 zip64 / 加密。真遇到这种书再换 ZIPFoundation。
enum Zip {

    enum ZipError: Error, LocalizedError {
        case notZip
        case corrupt(String)
        case insufficientSpace
        case insufficientBookSpace

        /// 给用户看的：一律说"文件无效"，别把内部条目名/偏移量甩给用户
        var errorDescription: String? {
            switch self {
            case .insufficientBookSpace:
                return NSLocalizedString("Not enough storage to open this book.", comment: "")
            case .insufficientSpace:
                return NSLocalizedString("Not enough storage to restore this backup.", comment: "")
            case .notZip, .corrupt:
                return NSLocalizedString("Not a valid EPUB or ZIP file.", comment: "")
            }
        }

        /// 给开发看的：坏在哪一条上。用户界面不显示，排查时打日志用
        var debugDetail: String {
            switch self {
            case .notZip: return "no end-of-central-directory record"
            case .corrupt(let what): return "corrupt: \(what)"
            case .insufficientSpace: return "insufficient storage"
            case .insufficientBookSpace: return "insufficient storage for book"
            }
        }
    }

    /// 用户备份恢复的资源上限；必须在写出任何条目之前完成目录校验。
    struct Limits {
        let maxArchiveBytes: Int
        let maxEntries: Int
        let maxEntryBytes: Int
        let maxTotalBytes: Int
        let maxDirectoryBytes: Int
        let maxManifestBytes: Int

        /// 备份只接收本应用写出的 Zip32 store 格式；恢复时按 64KB 流式拷贝，
        /// 不因单本大 PDF 分配同等大小内存。Zip32 本身的上限约为 4GB。
        static let backup = Limits(maxArchiveBytes: Int(UInt32.max) - 1,
                                   maxEntries: 10_001,
                                   maxEntryBytes: Int(UInt32.max) - 1,
                                   maxTotalBytes: Int(UInt32.max) - 1,
                                   maxDirectoryBytes: 16 * 1024 * 1024,
                                   maxManifestBytes: 16 * 1024 * 1024)
    }

    /// 把 zip 解到 dir（dir 会被创建）。返回解出来的文件数。
    @discardableResult
    static func extract(_ zipURL: URL, to dir: URL) throws -> Int {
        let data = try Data(contentsOf: zipURL, options: .mappedIfSafe)
        let entries = try centralDirectory(data)
        let fm = FileManager.default
        guard entries.count <= 10_000 else { throw ZipError.corrupt("too many entries") }
        var total = 0
        for entry in entries {
            guard entry.uncompressedSize <= maxEntrySize else { throw ZipError.corrupt("entry too large") }
            let (next, overflow) = total.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow, next <= 1024 * 1024 * 1024 else { throw ZipError.corrupt("expanded too large") }
            total = next
        }
        do { try requireFreeSpace(at: dir.deletingLastPathComponent(), bytes: total) }
        catch ZipError.insufficientSpace { throw ZipError.insufficientBookSpace }
        let existed = fm.fileExists(atPath: dir.path)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        var written = 0
        do {
            for e in entries {
                if e.name.hasSuffix("/") { continue }
                guard let safe = sanitize(e.name) else { continue }
                let out = dir.appendingPathComponent(safe)
                try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
                let bytes = try payload(data, e)
                try bytes.write(to: out, options: .atomic)
                written += 1
            }
        } catch {
            if !existed { try? fm.removeItem(at: dir) }
            throw error
        }
        return written
    }

    /// 仅给备份恢复用：白名单、总量和每项上限均在解压前校验。
    static func readStoredEntry(_ zipURL: URL, named name: String, limits: Limits,
                                allowingName: (String) -> Bool) throws -> Data {
        let archiveSize = try zipURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        guard archiveSize >= 0, archiveSize <= limits.maxArchiveBytes else {
            throw ZipError.corrupt("archive too large")
        }
        let input = try FileHandle(forReadingFrom: zipURL)
        defer { try? input.close() }
        let entries = try storedBackupEntries(input: input, archiveSize: archiveSize,
                                              limits: limits, allowingName: allowingName)
        guard let entry = entries.first(where: { $0.entry.name == name }) else {
            throw ZipError.corrupt("missing entry")
        }
        let data = try readExactly(input, offset: entry.payloadOffset, count: entry.entry.uncompressedSize)
        guard checksum(data) == entry.entry.crc else { throw ZipError.corrupt(entry.entry.name) }
        return data
    }

    @discardableResult
    static func extract(_ zipURL: URL, to dir: URL, limits: Limits, expectedDigests: [String: String] = [:],
                        allowingName: (String) -> Bool) throws -> Int {
        let archiveSize = try zipURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        guard archiveSize >= 0, archiveSize <= limits.maxArchiveBytes else {
            throw ZipError.corrupt("archive too large")
        }
        let input = try FileHandle(forReadingFrom: zipURL)
        defer { try? input.close() }
        let entries = try storedBackupEntries(input: input, archiveSize: archiveSize,
                                              limits: limits, allowingName: allowingName)

        // 所有 central/local header 都核对完才创建输出目录，拒绝时绝不留下半份恢复结果。
        let fm = FileManager.default
        let requiredBytes = entries.reduce(0) { $0 + $1.entry.uncompressedSize }
        try requireFreeSpace(at: dir.deletingLastPathComponent(), bytes: requiredBytes)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            for entry in entries {
                try streamStoredPayload(input: input, entry: entry, to: dir, expectedDigest: expectedDigests[entry.entry.name])
            }
            return entries.count
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    /// 创建 store 模式 ZIP，按块复制文件，避免导出大 PDF 时占满内存。
    static func createStored(entries: [(source: URL, name: String)], to output: URL,
                             expectedDigests: [String: String] = [:]) throws {
        guard !entries.isEmpty else { throw ZipError.corrupt("no entries") }
        let fm = FileManager.default
        let temporary = output.deletingLastPathComponent()
            .appendingPathComponent(".\(output.lastPathComponent).\(UUID().uuidString)")
        try? fm.removeItem(at: temporary)
        fm.createFile(atPath: temporary.path, contents: nil)
        var central: [(name: Data, crc: UInt32, size: UInt32, offset: UInt32)] = []
        var offset: UInt64 = 0
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            defer { try? handle.close() }
            for entry in entries {
                let source = try openRegularSource(entry.source)
                defer { try? source.handle.close() }
                let size = source.size
                guard let safe = sanitize(entry.name), safe == entry.name,
                      source.size <= Int(UInt32.max), offset <= UInt64(UInt32.max) else {
                    throw ZipError.corrupt("invalid source")
                }
                let name = Data(entry.name.utf8)
                guard name.count <= Int(UInt16.max) else { throw ZipError.corrupt("name too long") }
                let crc = try crc32(of: source.handle)
                try handle.write(contentsOf: localHeader(name: name, crc: crc, size: UInt32(size)))
                try source.handle.seek(toOffset: 0)
                let copiedCRC = try copy(source.handle, to: handle, count: source.size, expectedDigest: expectedDigests[entry.name])
                guard copiedCRC == crc else { throw ZipError.corrupt("source changed during backup") }
                central.append((name, crc, UInt32(size), UInt32(offset)))
                offset += UInt64(30 + name.count + size)
            }
            let centralOffset = offset
            for entry in central {
                let header = centralHeader(name: entry.name, crc: entry.crc, size: entry.size, offset: entry.offset)
                try handle.write(contentsOf: header)
                offset += UInt64(header.count)
            }
            guard central.count <= Int(UInt16.max), centralOffset <= UInt64(UInt32.max),
                  offset - centralOffset <= UInt64(UInt32.max) else { throw ZipError.corrupt("archive too large") }
            try handle.write(contentsOf: endRecord(count: UInt16(central.count),
                                                   size: UInt32(offset - centralOffset),
                                                   offset: UInt32(centralOffset)))
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
        try? fm.removeItem(at: output)
        try fm.moveItem(at: temporary, to: output)
    }

    // MARK: - 内部

    private struct Entry {
        let name: String
        let flags: UInt16
        let method: UInt16
        let crc: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private struct StoredEntry {
        let entry: Entry
        let payloadOffset: UInt64
    }

    /// 只允许相对路径，剔掉 ".." 和绝对路径
    private static func sanitize(_ name: String) -> String? {
        let parts = name.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return nil }
        for p in parts where p == ".." || p == "." || p.isEmpty { return nil }
        if name.hasPrefix("/") { return nil }
        return parts.joined(separator: "/")
    }

    private static func u16(_ d: Data, _ o: Int) throws -> UInt16 {
        guard o >= 0, o + 2 <= d.count else { throw ZipError.corrupt("out of bounds") }
        return UInt16(d[d.startIndex + o]) | (UInt16(d[d.startIndex + o + 1]) << 8)
    }

    private static func u32(_ d: Data, _ o: Int) throws -> UInt32 {
        guard o >= 0, o + 4 <= d.count else { throw ZipError.corrupt("out of bounds") }
        let b = d.startIndex
        return UInt32(d[b + o]) | (UInt32(d[b + o + 1]) << 8)
            | (UInt32(d[b + o + 2]) << 16) | (UInt32(d[b + o + 3]) << 24)
    }

    private static func centralDirectory(_ d: Data) throws -> [Entry] {
        // EOCD 在文件尾部，最多往前找 64KB + 22
        let maxBack = min(d.count, 65_557)
        var eocd = -1
        var i = d.count - 22
        let stop = d.count - maxBack
        while i >= stop, i >= 0 {
            if try u32(d, i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw ZipError.notZip }

        let count = Int(try u16(d, eocd + 10))
        var offset = Int(try u32(d, eocd + 16))
        var result: [Entry] = []
        result.reserveCapacity(count)

        for _ in 0..<count {
            guard try u32(d, offset) == 0x0201_4b50 else { throw ZipError.corrupt("central directory") }
            let flags = try u16(d, offset + 8)
            let method = try u16(d, offset + 10)
            let crc = try u32(d, offset + 16)
            let cSize = Int(try u32(d, offset + 20))
            let uSize = Int(try u32(d, offset + 24))
            let nameLen = Int(try u16(d, offset + 28))
            let extraLen = Int(try u16(d, offset + 30))
            let commentLen = Int(try u16(d, offset + 32))
            let localOff = Int(try u32(d, offset + 42))
            let nameStart = d.startIndex + offset + 46
            guard nameStart + nameLen <= d.endIndex else { throw ZipError.corrupt("file name") }
            let name = String(decoding: d[nameStart..<(nameStart + nameLen)])
            result.append(Entry(name: name, flags: flags, method: method, crc: crc, compressedSize: cSize,
                                uncompressedSize: uSize, localHeaderOffset: localOff))
            offset += 46 + nameLen + extraLen + commentLen
        }
        return result
    }

    /// 备份格式只接受本应用 createStored 生成的 Zip32/store 包。中心目录最多读 16MB，
    /// 大书内容始终从文件句柄按块读，不把整份归档映射进内存。
    private static func storedBackupEntries(input: FileHandle, archiveSize: Int, limits: Limits,
                                            allowingName: (String) -> Bool) throws -> [StoredEntry] {
        let tailCount = min(archiveSize, 65_557)
        let tail = try readExactly(input, offset: UInt64(archiveSize - tailCount), count: tailCount)
        var eocd = -1
        var index = tail.count - 22
        while index >= 0 {
            if try u32(tail, index) == 0x0605_4b50 { eocd = index; break }
            index -= 1
        }
        guard eocd >= 0,
              try u16(tail, eocd + 4) == 0, try u16(tail, eocd + 6) == 0 else {
            throw ZipError.notZip
        }
        let count = Int(try u16(tail, eocd + 10))
        let centralSize = Int(try u32(tail, eocd + 12))
        let centralOffset = Int(try u32(tail, eocd + 16))
        let commentLength = Int(try u16(tail, eocd + 20))
        guard count <= limits.maxEntries, count < Int(UInt16.max),
              centralSize <= limits.maxDirectoryBytes,
              eocd + 22 + commentLength == tail.count,
              centralOffset >= 0, centralSize >= 0,
              centralOffset <= archiveSize, centralSize <= archiveSize - centralOffset,
              centralOffset + centralSize == archiveSize - tailCount + eocd else {
            throw ZipError.corrupt("invalid central directory")
        }
        let directory = try readExactly(input, offset: UInt64(centralOffset), count: centralSize)
        let entries = try parseCentralDirectory(directory, count: count)

        var total = 0
        var seen = Set<String>()
        var result: [StoredEntry] = []
        var expectedLocalOffset = 0
        result.reserveCapacity(entries.count)
        for entry in entries {
            guard !entry.name.hasSuffix("/"), entry.flags == 0, entry.method == 0,
                  sanitize(entry.name) == entry.name, allowingName(entry.name),
                  seen.insert(entry.name).inserted,
                  entry.compressedSize == entry.uncompressedSize,
                  entry.uncompressedSize >= 0, entry.uncompressedSize <= limits.maxEntryBytes,
                  (!entry.name.hasPrefix("covers/") || entry.uncompressedSize <= 32 * 1024 * 1024) else {
                throw ZipError.corrupt("unsafe entry")
            }
            if entry.name == "manifest.json", entry.uncompressedSize > limits.maxManifestBytes {
                throw CocoaError(.fileReadTooLarge)
            }
            let (next, overflow) = total.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow, next <= limits.maxTotalBytes else { throw ZipError.corrupt("expanded too large") }
            total = next
            // createStored 的 local records 必须从 0 开始紧密排列且全部位于 central directory 前。
            // 这样拒绝多个 central entry 指向同一 payload 或额外未声明数据。
            guard entry.localHeaderOffset == expectedLocalOffset else { throw ZipError.corrupt("overlapping local records") }
            let payloadOffset = try validateStoredLocalHeader(input: input, entry: entry, payloadLimit: centralOffset)
            let end = Int(payloadOffset) + entry.compressedSize
            guard end <= centralOffset else { throw ZipError.corrupt("payload overlaps central directory") }
            expectedLocalOffset = end
            result.append(StoredEntry(entry: entry, payloadOffset: payloadOffset))
        }
        guard expectedLocalOffset == centralOffset else { throw ZipError.corrupt("noncontiguous local records") }
        return result
    }

    private static func parseCentralDirectory(_ data: Data, count: Int) throws -> [Entry] {
        var offset = 0
        var result: [Entry] = []
        result.reserveCapacity(count)
        for _ in 0..<count {
            guard try u32(data, offset) == 0x0201_4b50 else { throw ZipError.corrupt("central directory") }
            let flags = try u16(data, offset + 8)
            let method = try u16(data, offset + 10)
            let crc = try u32(data, offset + 16)
            let compressedSize = Int(try u32(data, offset + 20))
            let uncompressedSize = Int(try u32(data, offset + 24))
            let nameLength = Int(try u16(data, offset + 28))
            let extraLength = Int(try u16(data, offset + 30))
            let commentLength = Int(try u16(data, offset + 32))
            let localOffset = Int(try u32(data, offset + 42))
            let nameStart = offset + 46
            guard nameStart + nameLength <= data.count else { throw ZipError.corrupt("file name") }
            let name = String(decoding: data[nameStart..<(nameStart + nameLength)])
            result.append(Entry(name: name, flags: flags, method: method, crc: crc,
                                compressedSize: compressedSize, uncompressedSize: uncompressedSize,
                                localHeaderOffset: localOffset))
            let next = nameStart + nameLength + extraLength + commentLength
            guard next <= data.count else { throw ZipError.corrupt("central entry") }
            offset = next
        }
        guard offset == data.count else { throw ZipError.corrupt("central directory length") }
        return result
    }

    private static func validateStoredLocalHeader(input: FileHandle, entry: Entry,
                                                  payloadLimit: Int) throws -> UInt64 {
        guard entry.localHeaderOffset >= 0, entry.localHeaderOffset <= payloadLimit - 30 else {
            throw ZipError.corrupt(entry.name)
        }
        let header = try readExactly(input, offset: UInt64(entry.localHeaderOffset), count: 30)
        guard try u32(header, 0) == 0x0403_4b50,
              try u16(header, 6) == entry.flags, try u16(header, 8) == entry.method,
              try u32(header, 14) == entry.crc,
              try u32(header, 18) == UInt32(entry.compressedSize),
              try u32(header, 22) == UInt32(entry.uncompressedSize) else {
            throw ZipError.corrupt(entry.name)
        }
        let nameLength = Int(try u16(header, 26))
        let extraLength = Int(try u16(header, 28))
        let nameOffset = entry.localHeaderOffset + 30
        guard extraLength == 0, nameOffset <= payloadLimit, nameLength <= payloadLimit - nameOffset else {
            throw ZipError.corrupt(entry.name)
        }
        let localName = try readExactly(input, offset: UInt64(nameOffset), count: nameLength)
        guard String(decoding: localName) == entry.name else { throw ZipError.corrupt(entry.name) }
        let payloadOffset = nameOffset + nameLength + extraLength
        guard payloadOffset <= payloadLimit, entry.compressedSize <= payloadLimit - payloadOffset else {
            throw ZipError.corrupt(entry.name)
        }
        return UInt64(payloadOffset)
    }

    private static func streamStoredPayload(input: FileHandle, entry: StoredEntry, to directory: URL, expectedDigest: String?) throws {
        let fm = FileManager.default
        guard let safe = sanitize(entry.entry.name) else { throw ZipError.corrupt("unsafe path") }
        let output = directory.appendingPathComponent(safe)
        let temporary = output.deletingLastPathComponent()
            .appendingPathComponent(".\(output.lastPathComponent).\(UUID().uuidString)")
        try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: temporary.path, contents: nil)
        do {
            let writer = try FileHandle(forWritingTo: temporary)
            defer { try? writer.close() }
            try input.seek(toOffset: entry.payloadOffset)
            let crc = try copy(input, to: writer, count: entry.entry.uncompressedSize, expectedDigest: expectedDigest)
            guard crc == entry.entry.crc else { throw ZipError.corrupt(entry.entry.name) }
            try fm.moveItem(at: temporary, to: output)
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }

    private static func readExactly(_ input: FileHandle, offset: UInt64, count: Int) throws -> Data {
        try input.seek(toOffset: offset)
        guard let data = try input.read(upToCount: count), data.count == count else {
            throw ZipError.corrupt("short archive")
        }
        return data
    }

    private static func requireFreeSpace(at destination: URL, bytes: Int) throws {
        guard bytes >= 0 else { throw ZipError.corrupt("negative required size") }
        let values = try? destination.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let available = values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)
        let reserve = max(Int64(256 * 1024 * 1024), Int64(bytes) / 10)
        guard let available, available >= Int64(bytes) + reserve else {
            throw ZipError.insufficientSpace
        }
    }

    private static func payload(_ d: Data, _ e: Entry, maximumSize: Int = maxEntrySize) throws -> Data {
        let h = e.localHeaderOffset
        guard try u32(d, h) == 0x0403_4b50 else { throw ZipError.corrupt(e.name) }
        guard try u16(d, h + 6) == e.flags, try u16(d, h + 8) == e.method else { throw ZipError.corrupt(e.name) }
        if e.flags & 0x08 == 0 {
            guard try u32(d, h + 14) == e.crc,
                  try u32(d, h + 18) == UInt32(e.compressedSize),
                  try u32(d, h + 22) == UInt32(e.uncompressedSize)
            else { throw ZipError.corrupt(e.name) }
        }
        let nameLen = Int(try u16(d, h + 26))
        let extraLen = Int(try u16(d, h + 28))
        let start = d.startIndex + h + 30 + nameLen + extraLen
        guard h + 30 + nameLen <= d.endIndex,
              String(decoding: Data(d[(h + 30)..<(h + 30 + nameLen)])) == e.name,
              e.compressedSize >= 0, e.uncompressedSize >= 0,
              e.compressedSize <= maximumSize, e.uncompressedSize <= maximumSize,
              start >= d.startIndex, start + e.compressedSize <= d.endIndex
        else { throw ZipError.corrupt(e.name) }
        let raw = d[start..<(start + e.compressedSize)]

        switch e.method {
        case 0:
            let output = Data(raw)
            guard checksum(output) == e.crc else { throw ZipError.corrupt(e.name) }
            return output
        case 8:
            guard let out = inflate(Data(raw), expected: e.uncompressedSize, maximumSize: maximumSize) else {
                throw ZipError.corrupt(e.name)
            }
            guard checksum(out) == e.crc else { throw ZipError.corrupt(e.name) }
            return out
        default:
            throw ZipError.corrupt("\(e.name) (unsupported compression method \(e.method))")
        }
    }

    /// 单个条目解压后的上限。压缩包自报的大小是不可信输入：损坏或恶意文件写个
    /// 几 GB 进去，就会照着申请那么多内存，App 直接被系统杀掉（不是报错，是闪退）。
    /// shortcut: 单条 128MB 上限，遇到合法超大资源时改用流式解压。
    private static let maxEntrySize = 128 * 1024 * 1024

    private static func checksum(_ data: Data) -> UInt32 {
        updatedCRC32(0xffff_ffff, data: data) ^ 0xffff_ffff
    }

    private static func updatedCRC32(_ value: UInt32, data: Data) -> UInt32 {
        var value = value
        for byte in data { value = (value >> 8) ^ crcTable[Int((value ^ UInt32(byte)) & 0xff)] }
        return value
    }

    private static func localHeader(name: Data, crc: UInt32, size: UInt32) -> Data {
        var data = Data()
        data.appendLE(UInt32(0x0403_4b50)); data.appendLE(UInt16(10)); data.appendLE(UInt16(0)); data.appendLE(UInt16(0))
        data.appendLE(UInt16(0)); data.appendLE(UInt16(0)); data.appendLE(crc); data.appendLE(size); data.appendLE(size)
        data.appendLE(UInt16(name.count)); data.appendLE(UInt16(0)); data.append(name)
        return data
    }

    private static func centralHeader(name: Data, crc: UInt32, size: UInt32, offset: UInt32) -> Data {
        var data = Data()
        data.appendLE(UInt32(0x0201_4b50)); data.appendLE(UInt16(20)); data.appendLE(UInt16(10)); data.appendLE(UInt16(0)); data.appendLE(UInt16(0))
        data.appendLE(UInt16(0)); data.appendLE(UInt16(0)); data.appendLE(crc); data.appendLE(size); data.appendLE(size)
        data.appendLE(UInt16(name.count)); data.appendLE(UInt16(0)); data.appendLE(UInt16(0)); data.appendLE(UInt16(0)); data.appendLE(UInt16(0))
        data.appendLE(UInt32(0)); data.appendLE(offset); data.append(name)
        return data
    }

    private static func endRecord(count: UInt16, size: UInt32, offset: UInt32) -> Data {
        var data = Data()
        data.appendLE(UInt32(0x0605_4b50)); data.appendLE(UInt16(0)); data.appendLE(UInt16(0))
        data.appendLE(count); data.appendLE(count); data.appendLE(size); data.appendLE(offset); data.appendLE(UInt16(0))
        return data
    }

    private struct RegularSource {
        let handle: FileHandle
        let size: Int
    }

    private static func openRegularSource(_ source: URL) throws -> RegularSource {
        let descriptor = open(source.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw ZipError.corrupt("unsafe source") }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, info.st_size <= off_t(Int.max) else {
            close(descriptor)
            throw ZipError.corrupt("unsafe source")
        }
        return RegularSource(handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true),
                             size: Int(info.st_size))
    }

    private static func copy(_ input: FileHandle, to output: FileHandle, count: Int, expectedDigest: String?) throws -> UInt32 {
        var hasher = expectedDigest == nil ? nil : SHA256()
        var remaining = count
        var crc: UInt32 = 0xffff_ffff
        while remaining > 0 {
            let size = min(remaining, 64 * 1024)
            guard let data = try input.read(upToCount: size), data.count == size else {
                throw ZipError.corrupt("short source")
            }
            crc = updatedCRC32(crc, data: data)
            hasher?.update(data: data)
            try output.write(contentsOf: data)
            remaining -= data.count
        }
        if let hasher, hasher.finalize().map({ String(format: "%02x", $0) }).joined() != expectedDigest {
            throw ZipError.corrupt("book digest mismatch")
        }
        return crc ^ 0xffff_ffff
    }

    private static func crc32(of input: FileHandle) throws -> UInt32 {
        try input.seek(toOffset: 0)
        var value: UInt32 = 0xffff_ffff
        while let data = try input.read(upToCount: 64 * 1024), !data.isEmpty {
            value = updatedCRC32(value, data: data)
        }
        return value ^ 0xffff_ffff
    }

    private static let crcTable: [UInt32] = (0..<256).map { seed in
        var value = UInt32(seed)
        for _ in 0..<8 { value = value & 1 == 1 ? (value >> 1) ^ 0xedb8_8320 : value >> 1 }
        return value
    }

    /// 原始 deflate 解压（COMPRESSION_ZLIB 就是 raw deflate）
    private static func inflate(_ src: Data, expected: Int, maximumSize: Int = maxEntrySize) -> Data? {
        guard expected > 0 else { return Data() }
        guard expected <= maximumSize else { return nil }
        guard !src.isEmpty else { return nil }
        var out = Data(count: expected)
        let n: Int = out.withUnsafeMutableBytes { dst -> Int in
            src.withUnsafeBytes { s -> Int in
                guard let dp = dst.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let sp = s.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return compression_decode_buffer(dp, expected, sp, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        return n == expected ? out : nil
    }
}

private extension String {
    /// zip 文件名多数是 UTF-8，个别老文件是 GBK
    init(decoding bytes: Data) {
        if let s = String(data: bytes, encoding: .utf8) {
            self = s
        } else if let s = String(data: bytes, encoding: String.Encoding(rawValue:
                    CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))) {
            self = s
        } else {
            self = String(decoding: bytes, as: UTF8.self)
        }
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var littleEndian = value.littleEndian
        append(Data(bytes: &littleEndian, count: MemoryLayout<T>.size))
    }
}
