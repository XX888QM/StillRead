import Foundation
import CryptoKit
import Darwin

enum ContentFingerprint {
    /// 按内容而非文件名判断是否重复导入；分块读取避免大 PDF 一次占满内存。
    static func digest(of url: URL) throws -> String {
        try process(url, copyTo: nil)
    }

    static func copySnapshot(of url: URL, to destination: URL) throws -> String {
        try process(url, copyTo: destination)
    }

    static func removeFile(_ url: URL, ifDirectChildOf directory: URL, matching digest: String) {
        let file = url.resolvingSymlinksInPath()
        guard file.deletingLastPathComponent().path == directory.resolvingSymlinksInPath().path,
              (try? self.digest(of: file)) == digest else { return }
        try? FileManager.default.removeItem(at: file)
    }

    private static func process(_ url: URL, copyTo destination: URL?) throws -> String {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        var before = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG,
              before.st_size >= 0, before.st_size < off_t(UInt32.max) else {
            close(fd)
            throw CocoaError(.fileReadUnknown)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var output: FileHandle?
        if let destination {
            guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            output = try FileHandle(forWritingTo: destination)
        }
        defer { try? output?.close() }

        var hasher = SHA256()
        var remaining = before.st_size
        while remaining > 0 {
            let chunk = try handle.read(upToCount: min(Int(remaining), 1_048_576)) ?? Data()
            guard !chunk.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            hasher.update(data: chunk)
            try output?.write(contentsOf: chunk)
            remaining -= off_t(chunk.count)
        }
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
