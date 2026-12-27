import Foundation
import CryptoKit
import Darwin

enum ContentFingerprint {
    /// 按内容而非文件名判断是否重复导入；分块读取避免大 PDF 一次占满内存。
    static func digest(of url: URL) throws -> String {
        try process(Input(url), copyTo: nil)
    }

    static func copySnapshot(of input: Input, to destination: URL) throws -> String {
        try process(input, copyTo: destination)
    }

    static func version(of url: URL) -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return version(info)
    }

    static func transferVersion(of url: URL) -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return version(info, generation: generation(.url(url)))
    }

    private static func version(_ info: stat, generation: UInt32? = nil) -> String {
        let modified = info.st_mtimespec
        let changed = info.st_ctimespec
        let stamp = "\(info.st_dev):\(info.st_ino):\(info.st_size):\(modified.tv_sec):\(modified.tv_nsec):\(changed.tv_sec):\(changed.tv_nsec)"
        return generation.map { stamp + ":\($0)" } ?? stamp
    }

    private enum Source {
        case url(URL)
        case descriptor(Int32)
    }

    private static func generation(_ source: Source) -> UInt32? {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_GEN_COUNT)
        var result = (size: UInt32(0), value: UInt32(0))
        let size = MemoryLayout.size(ofValue: result)
        let status: Int32
        switch source {
        case .url(let url):
            status = getattrlist(url.path, &attributes, &result, size, UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW))
        case .descriptor(let fd):
            status = fgetattrlist(fd, &attributes, &result, size, UInt32(FSOPT_ATTR_CMN_EXTENDED))
        }
        return status == 0 && result.size == size ? result.value : nil
    }

    static func sameTransfer(at url: URL, version: String?, digest: String?, current: String) -> Bool {
        if let version {
            if version == current { return true }
            let previous = version.split(separator: ":")
            let latest = current.split(separator: ":")
            guard previous.prefix(5) == latest.prefix(5) else { return false }
            if previous.count == 8, latest.count == 8 {
                guard previous.last == latest.last else { return false }
                if digest == nil { return true }
            }
        }
        guard let digest else { return false }
        return (try? self.digest(of: url)) == digest
    }

    static func pendingFiles(_ files: [URL], handled: inout [String: [String: String]]) -> [URL] {
        let names = Set(files.map(\.lastPathComponent))
        handled = handled.filter { names.contains($0.key) }
        return files.filter { url in
            let name = url.lastPathComponent
            guard let stamp = transferVersion(of: url) else { return false }
            guard let record = handled[name] else { return true }
            guard sameTransfer(at: url, version: record["version"], digest: record["digest"], current: stamp) else { return true }
            handled[name]?["version"] = stamp
            return false
        }
    }

    static func removeFile(_ url: URL, ifDirectChildOf directory: URL, version expected: String, matching digest: String) {
        var info = stat()
        guard lstat(directory.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              url.deletingLastPathComponent().resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path,
              transferVersion(of: url) == expected, (try? self.digest(of: url)) == digest, transferVersion(of: url) == expected else { return }
        unlink(url.path)
    }

    struct Input: Sendable {
        fileprivate let handle: FileHandle
        fileprivate let before: stat
        private let generation: UInt32?

        init(_ url: URL, matching expected: String? = nil) throws {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            generation = ContentFingerprint.generation(.descriptor(fd))
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0,
                  expected == nil || version(info, generation: generation) == expected else { throw CocoaError(.fileReadUnknown) }
            guard info.st_size < off_t(UInt32.max) else { throw CocoaError(.fileReadTooLarge) }
            before = info
        }

        func clone(to destination: URL) throws -> Bool {
            guard fclonefileat(handle.fileDescriptor, AT_FDCWD, destination.path, UInt32(CLONE_NOOWNERCOPY)) == 0 else { return false }
            try checkUnchanged()
            return true
        }

        fileprivate func checkUnchanged() throws {
            var after = stat()
            guard fstat(handle.fileDescriptor, &after) == 0, after.st_size == before.st_size,
                  after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else { throw CocoaError(.fileReadUnknown) }
            if let generation {
                guard ContentFingerprint.generation(.descriptor(handle.fileDescriptor)) == generation else { throw CocoaError(.fileReadUnknown) }
            } else if after.st_nlink > 0 && (after.st_ctimespec.tv_sec != before.st_ctimespec.tv_sec ||
                                           after.st_ctimespec.tv_nsec != before.st_ctimespec.tv_nsec) {
                throw CocoaError(.fileReadUnknown)
            }
        }
    }

    private static func process(_ input: Input, copyTo destination: URL?) throws -> String {
        let handle = input.handle
        let before = input.before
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
            guard !chunk.isEmpty else { throw CocoaError(.fileReadUnknown) }
            hasher.update(data: chunk)
            try output?.write(contentsOf: chunk)
            remaining -= off_t(chunk.count)
        }
        try input.checkUnchanged()
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
