import Foundation
import SwiftData

@main
struct DeletionRecoveryCheck {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("stillread-deletion-test-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Book.self, Highlight.self, configurations: config)
        let context = ModelContext(container)
        let id = UUID().uuidString
        let book = Book(bookID: id, title: "book", author: "", ext: "txt", totalUnits: 1)
        context.insert(book)
        try context.save()
        let file = root.appendingPathComponent("\(id).txt")
        try Data("content".utf8).write(to: file)
        let journal = DeletionRecovery(directory: root.appendingPathComponent("journal"),
                                       books: root, covers: root, cache: root)
        try journal.record(bookID: id, ext: "txt")
        try journal.recover(in: container)
        precondition(fm.fileExists(atPath: file.path), "interruption before database commit must retain the book")
        try journal.record(bookID: id, ext: "txt")
        context.delete(book)
        try context.save()
        try journal.recover(in: container)
        precondition(!fm.fileExists(atPath: file.path), "interruption after database commit must finish cleanup")
        print("Deletion crash recovery check passed")
    }
}
