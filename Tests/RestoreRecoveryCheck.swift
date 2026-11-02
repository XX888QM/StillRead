import Foundation
import SwiftData

@main
struct RestoreRecoveryCheck {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("stillread-restore-test-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Book.self, Highlight.self, configurations: config)
        let manager = RestoreRecovery(directory: root.appendingPathComponent("journals"), books: root, covers: root)
        let id = UUID().uuidString
        let pending = try manager.begin()
        let temporary = pending.appendingPathComponent(".restore-test")
        try Data("restored text".utf8).write(to: temporary)
        try manager.record(pending, bookID: id, ext: "txt", cover: false, temporary: temporary)
        let file = root.appendingPathComponent("\(id).txt")
        try fm.moveItem(at: temporary, to: file)
        try manager.recover(in: container)
        precondition(!fm.fileExists(atPath: file.path), "uncommitted restore must not block a later restore")
        let committed = UUID().uuidString
        let second = try manager.begin()
        let secondTemporary = second.appendingPathComponent(".restore-test")
        try Data("keep me".utf8).write(to: secondTemporary)
        try manager.record(second, bookID: committed, ext: "txt", cover: false, temporary: secondTemporary)
        let committedFile = root.appendingPathComponent("\(committed).txt")
        try fm.moveItem(at: secondTemporary, to: committedFile)
        let context = ModelContext(container)
        context.insert(Book(bookID: committed, title: "book", author: "", ext: "txt", totalUnits: 1))
        try context.save()
        try manager.recover(in: container)
        precondition(fm.fileExists(atPath: committedFile.path), "committed restore must remain accessible")
        let unrelated = UUID().uuidString
        let third = try manager.begin()
        let thirdTemporary = third.appendingPathComponent(".restore-test")
        try Data("partial".utf8).write(to: thirdTemporary)
        try manager.record(third, bookID: unrelated, ext: "txt", cover: false, temporary: thirdTemporary)
        let unrelatedFile = root.appendingPathComponent("\(unrelated).txt")
        try Data("someone else's file".utf8).write(to: unrelatedFile)
        try manager.recover(in: container)
        precondition(fm.fileExists(atPath: unrelatedFile.path), "recovery must not remove a different file at the same path")
        print("Restore crash recovery check passed")
    }
}
