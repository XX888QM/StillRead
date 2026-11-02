import Foundation
import Darwin

@main
struct ContentFingerprintCheck {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stillread-fingerprint-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = directory.appendingPathComponent("first.epub")
        let second = directory.appendingPathComponent("renamed.pdf")
        let changed = directory.appendingPathComponent("changed.epub")
        try Data("same book bytes".utf8).write(to: first)
        try Data("same book bytes".utf8).write(to: second)
        try Data("a changed book".utf8).write(to: changed)

        let firstDigest = try ContentFingerprint.digest(of: first)
        let secondDigest = try ContentFingerprint.digest(of: second)
        let changedDigest = try ContentFingerprint.digest(of: changed)
        let snapshot = directory.appendingPathComponent("snapshot.txt")
        let copiedDigest = try ContentFingerprint.copySnapshot(of: first, to: snapshot)
        try Data("changed after copying".utf8).write(to: first)
        let copiedBytes = try Data(contentsOf: snapshot)
        precondition(copiedDigest == firstDigest && copiedBytes == Data("same book bytes".utf8),
                     "snapshot must keep the bytes used for the fingerprint")

        precondition(firstDigest == secondDigest, "identical imports must be detected even after renaming")
        precondition(firstDigest != changedDigest, "different book contents must not be merged")
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
        do { _ = try ContentFingerprint.digest(of: link); preconditionFailure("symlink must be rejected") }
        catch { }
        let pipe = directory.appendingPathComponent("pipe")
        precondition(mkfifo(pipe.path, 0o600) == 0)
        do { _ = try ContentFingerprint.digest(of: pipe); preconditionFailure("FIFO must be rejected without waiting") }
        catch { }
        print("Content fingerprint checks passed")
    }
}
