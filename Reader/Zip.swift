import Foundation
import Compression

/// 只读 ZIP 解包，够 EPUB 用（store + deflate）。
/// ponytail: 不支持 zip64 / 加密。真遇到这种书再换 ZIPFoundation。
enum Zip {

    enum ZipError: Error, LocalizedError {
        case notZip
        case corrupt(String)

        /// 给用户看的：一律说"文件无效"，别把内部条目名/偏移量甩给用户
        var errorDescription: String? {
            NSLocalizedString("Not a valid EPUB or ZIP file.", comment: "")
        }

        /// 给开发看的：坏在哪一条上。用户界面不显示，排查时打日志用
        var debugDetail: String {
            switch self {
            case .notZip: return "no end-of-central-directory record"
            case .corrupt(let what): return "corrupt: \(what)"
            }
        }
    }

    /// 把 zip 解到 dir（dir 会被创建）。返回解出来的文件数。
    @discardableResult
    static func extract(_ zipURL: URL, to dir: URL) throws -> Int {
        let data = try Data(contentsOf: zipURL, options: .mappedIfSafe)
        let entries = try centralDirectory(data)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        var written = 0
        for e in entries {
            // 目录项
            if e.name.hasSuffix("/") { continue }
            guard let safe = sanitize(e.name) else { continue }  // 挡住 ../ 路径穿越
            let out = dir.appendingPathComponent(safe)
            try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
            let bytes = try payload(data, e)
            try bytes.write(to: out, options: .atomic)
            written += 1
        }
        return written
    }

    // MARK: - 内部

    private struct Entry {
        let name: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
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
            let method = try u16(d, offset + 10)
            let cSize = Int(try u32(d, offset + 20))
            let uSize = Int(try u32(d, offset + 24))
            let nameLen = Int(try u16(d, offset + 28))
            let extraLen = Int(try u16(d, offset + 30))
            let commentLen = Int(try u16(d, offset + 32))
            let localOff = Int(try u32(d, offset + 42))
            let nameStart = d.startIndex + offset + 46
            guard nameStart + nameLen <= d.endIndex else { throw ZipError.corrupt("file name") }
            let name = String(decoding: d[nameStart..<(nameStart + nameLen)])
            result.append(Entry(name: name, method: method, compressedSize: cSize,
                                uncompressedSize: uSize, localHeaderOffset: localOff))
            offset += 46 + nameLen + extraLen + commentLen
        }
        return result
    }

    private static func payload(_ d: Data, _ e: Entry) throws -> Data {
        let h = e.localHeaderOffset
        guard try u32(d, h) == 0x0403_4b50 else { throw ZipError.corrupt(e.name) }
        let nameLen = Int(try u16(d, h + 26))
        let extraLen = Int(try u16(d, h + 28))
        let start = d.startIndex + h + 30 + nameLen + extraLen
        guard e.compressedSize >= 0, e.uncompressedSize >= 0,
              e.compressedSize <= maxEntrySize, e.uncompressedSize <= maxEntrySize,
              start >= d.startIndex, start + e.compressedSize <= d.endIndex
        else { throw ZipError.corrupt(e.name) }
        let raw = d[start..<(start + e.compressedSize)]

        switch e.method {
        case 0:
            return Data(raw)
        case 8:
            guard let out = inflate(Data(raw), expected: e.uncompressedSize) else {
                throw ZipError.corrupt(e.name)
            }
            return out
        default:
            throw ZipError.corrupt("\(e.name) (unsupported compression method \(e.method))")
        }
    }

    /// 单个条目解压后的上限。压缩包自报的大小是不可信输入：损坏或恶意文件写个
    /// 几 GB 进去，就会照着申请那么多内存，App 直接被系统杀掉（不是报错，是闪退）。
    /// 512MB 对一个 EPUB 章节/图片来说绰绰有余
    private static let maxEntrySize = 512 * 1024 * 1024

    /// 原始 deflate 解压（COMPRESSION_ZLIB 就是 raw deflate）
    private static func inflate(_ src: Data, expected: Int) -> Data? {
        guard expected > 0 else { return Data() }
        guard expected <= maxEntrySize else { return nil }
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
