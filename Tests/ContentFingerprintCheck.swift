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

        let inbox = directory.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let imported = inbox.appendingPathComponent("imported.pdf")
        let replaced = inbox.appendingPathComponent("replaced.pdf")
        let linked = inbox.appendingPathComponent("linked.pdf")
        try Data("same book bytes".utf8).write(to: imported)
        try Data("replaced while importing".utf8).write(to: replaced)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: second)
        ContentFingerprint.removeFile(second, ifDirectChildOf: inbox, matching: secondDigest)
        ContentFingerprint.removeFile(replaced, ifDirectChildOf: inbox, matching: secondDigest)
        ContentFingerprint.removeFile(linked, ifDirectChildOf: inbox, matching: secondDigest)
        ContentFingerprint.removeFile(imported, ifDirectChildOf: directory, matching: secondDigest)
        precondition(FileManager.default.fileExists(atPath: second.path) &&
                     FileManager.default.fileExists(atPath: replaced.path) &&
                     FileManager.default.fileExists(atPath: imported.path) &&
                     (try? FileManager.default.destinationOfSymbolicLink(atPath: linked.path)) != nil,
                     "only an unchanged file directly inside the inbox may be removed")
        let privateSpelling = URL(fileURLWithPath: "/private" + imported.path)
        let plainSpelling = URL(fileURLWithPath: imported.path.replacingOccurrences(of: "/private/var/", with: "/var/"))
        precondition(FileManager.default.fileExists(atPath: privateSpelling.path) || imported.path.hasPrefix("/private"),
                     "the check needs a temp directory that is reachable with and without /private")
        ContentFingerprint.removeFile(imported.path.hasPrefix("/private") ? plainSpelling : privateSpelling,
                                      ifDirectChildOf: inbox, matching: secondDigest)
        precondition(!FileManager.default.fileExists(atPath: imported.path),
                     "the imported inbox copy must be removed whichever way its path is spelled")
        print("Content fingerprint checks passed")
    }
}
