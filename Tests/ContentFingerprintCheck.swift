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
        let input = try ContentFingerprint.Input(first)
        try Data("changed before copying".utf8).write(to: first, options: .atomic)
        let copiedDigest = try ContentFingerprint.copySnapshot(of: input, to: snapshot)
        let copiedBytes = try Data(contentsOf: snapshot)
        precondition(copiedDigest == firstDigest && copiedBytes == Data("same book bytes".utf8),
                     "snapshot must keep the bytes used for the fingerprint")

        var stamp = stat()
        precondition(lstat(second.path, &stamp) == 0)
        let modified = try ContentFingerprint.Input(second)
        let writer = try FileHandle(forWritingTo: second)
        try writer.write(contentsOf: Data("other".utf8))
        let times = [stamp.st_atimespec, stamp.st_mtimespec]
        precondition(futimens(writer.fileDescriptor, times) == 0)
        try writer.close()
        do {
            _ = try ContentFingerprint.copySnapshot(of: modified, to: directory.appendingPathComponent("unstable"))
            preconditionFailure()
        } catch CocoaError.fileReadUnknown { }
        try Data("same book bytes".utf8).write(to: second)

        precondition(firstDigest == secondDigest, "identical imports must be detected even after renaming")
        precondition(firstDigest != changedDigest, "different book contents must not be merged")
        let finder = directory.appendingPathComponent("finder.txt")
        try Data("same book bytes".utf8).write(to: finder)
        var handled: [String: [String: String]] = [:]
        precondition(ContentFingerprint.pendingFiles([finder], handled: &handled) == [finder])
        precondition(ContentFingerprint.pendingFiles([finder], handled: &handled) == [finder])
        handled[finder.lastPathComponent] = ["digest": firstDigest, "bookID": UUID().uuidString]
        precondition(ContentFingerprint.pendingFiles([finder], handled: &handled).isEmpty)
        precondition(handled[finder.lastPathComponent]?["version"] != nil)
        precondition(ContentFingerprint.pendingFiles([finder], handled: &handled).isEmpty)
        let originalVersion = ContentFingerprint.version(of: finder)
        handled[finder.lastPathComponent]?["version"] = originalVersion
        precondition(ContentFingerprint.pendingFiles([finder], handled: &handled).isEmpty)
        precondition(handled[finder.lastPathComponent]?["version"] == ContentFingerprint.transferVersion(of: finder))
        precondition(chmod(finder.path, 0o640) == 0)
        precondition(ContentFingerprint.version(of: finder) != originalVersion)
        let currentVersion = ContentFingerprint.transferVersion(of: finder)!
        precondition(ContentFingerprint.sameTransfer(at: finder, version: originalVersion, digest: firstDigest, current: currentVersion))
        precondition(!ContentFingerprint.sameTransfer(at: finder, version: originalVersion, digest: changedDigest, current: currentVersion))
        precondition(ContentFingerprint.pendingFiles([finder], handled: &handled).isEmpty)
        precondition(handled[finder.lastPathComponent]?["version"] == currentVersion)
        precondition(lstat(finder.path, &stamp) == 0)
        let resubmission = try FileHandle(forWritingTo: finder)
        try resubmission.write(contentsOf: Data("same book bytes".utf8))
        precondition(futimens(resubmission.fileDescriptor, [stamp.st_atimespec, stamp.st_mtimespec]) == 0)
        try resubmission.close()
        precondition(ContentFingerprint.pendingFiles([finder], handled: &handled) == [finder])
        handled[finder.lastPathComponent]?["version"] = ContentFingerprint.transferVersion(of: finder)
        precondition(ContentFingerprint.pendingFiles([finder], handled: &handled).isEmpty)
        try Data("same book bytes".utf8).write(to: finder, options: .atomic)
        precondition(ContentFingerprint.pendingFiles([finder], handled: &handled) == [finder])
        handled[finder.lastPathComponent]?["version"] = ContentFingerprint.version(of: finder)
        precondition(ContentFingerprint.pendingFiles([finder], handled: &handled).isEmpty)
        precondition(ContentFingerprint.pendingFiles([], handled: &handled).isEmpty && handled.isEmpty)
        precondition(ContentFingerprint.pendingFiles([finder], handled: &handled) == [finder])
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
        let internalLink = inbox.appendingPathComponent("internal.pdf")
        try FileManager.default.createSymbolicLink(at: internalLink, withDestinationURL: imported)
        let oldVersion = ContentFingerprint.transferVersion(of: imported)!
        try Data("same book bytes".utf8).write(to: imported, options: .atomic)
        let newVersion = ContentFingerprint.transferVersion(of: imported)!
        precondition(oldVersion != newVersion)
        ContentFingerprint.removeFile(imported, ifDirectChildOf: inbox, version: oldVersion, matching: secondDigest)
        precondition(FileManager.default.fileExists(atPath: imported.path))
        ContentFingerprint.removeFile(internalLink, ifDirectChildOf: inbox, version: newVersion, matching: secondDigest)
        precondition(FileManager.default.fileExists(atPath: imported.path))
        ContentFingerprint.removeFile(second, ifDirectChildOf: inbox, version: ContentFingerprint.transferVersion(of: second)!, matching: secondDigest)
        ContentFingerprint.removeFile(replaced, ifDirectChildOf: inbox, version: ContentFingerprint.transferVersion(of: replaced)!, matching: secondDigest)
        ContentFingerprint.removeFile(linked, ifDirectChildOf: inbox, version: newVersion, matching: secondDigest)
        ContentFingerprint.removeFile(imported, ifDirectChildOf: directory, version: newVersion, matching: secondDigest)
        let fakeInbox = directory.appendingPathComponent("fake", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: fakeInbox, withDestinationURL: inbox)
        ContentFingerprint.removeFile(imported, ifDirectChildOf: fakeInbox, version: newVersion, matching: secondDigest)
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
                                      ifDirectChildOf: inbox, version: newVersion, matching: secondDigest)
        precondition(!FileManager.default.fileExists(atPath: imported.path),
                     "the imported inbox copy must be removed whichever way its path is spelled")
        print("Content fingerprint checks passed")
    }
}
