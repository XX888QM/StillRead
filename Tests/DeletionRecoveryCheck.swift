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
        precondition(book.sourceDigest == nil)
        book.sourceDigest = String(repeating: "a", count: 64)
        context.insert(book)
        try context.save()
        let file = root.appendingPathComponent("\(id).txt")
        try Data("content".utf8).write(to: file)
        let journal = DeletionRecovery(directory: root.appendingPathComponent("journal"),
                                       books: root, covers: root, cache: root)
        try journal.record(bookID: id, ext: "txt")
        try journal.recover(in: container)
        let retained = try ModelContext(container).fetch(FetchDescriptor<Book>()).first
        precondition(retained?.sourceDigest == book.sourceDigest)
        precondition(fm.fileExists(atPath: file.path), "interruption before database commit must retain the book")
        try journal.record(bookID: id, ext: "txt")
        context.delete(book)
        try context.save()
        try journal.recover(in: container)
        precondition(!fm.fileExists(atPath: file.path), "interruption after database commit must finish cleanup")

        let cover = root.appendingPathComponent("\(id).png")
        let cache = root.appendingPathComponent(id)
        let intent = journal.directory.appendingPathComponent("\(id).json")
        let original = Data("original".utf8)
        let replacement = Data("replacement".utf8)
        let sameLength = Data("modified".utf8)
        func writeKeepingDate(_ data: Data) throws -> [BookFileIdentity?] {
            try [file, cover].map { url in
                try data.write(to: url)
                try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: url.path)
                return try BookFileIdentity(url)
            }
        }
        let previous = try writeKeepingDate(original)
        try journal.record(bookID: id, ext: "txt")
        let current = try writeKeepingDate(sameLength)
        precondition(previous == current)
        try journal.recover(in: container)
        let kept = try [file, cover].map { try Data(contentsOf: $0) }
        precondition(kept == [sameLength, sameLength] && !fm.fileExists(atPath: intent.path))

        try fm.createDirectory(at: cache, withIntermediateDirectories: false)
        var oldIntent: [String: Any] = ["bookID": id, "ext": "txt"]
        oldIntent["book"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(current[0]))
        oldIntent["cover"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(current[1]))
        oldIntent["cache"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(BookFileIdentity(cache, directory: true)))
        try JSONSerialization.data(withJSONObject: oldIntent).write(to: intent)
        try journal.recover(in: container)
        precondition(fm.fileExists(atPath: file.path) && fm.fileExists(atPath: cover.path))
        precondition(fm.fileExists(atPath: cache.path) && !fm.fileExists(atPath: intent.path))
        try journal.record(bookID: id, ext: "txt")
        try journal.recover(in: container)
        precondition(!fm.fileExists(atPath: file.path) && !fm.fileExists(atPath: cover.path))
        precondition(!fm.fileExists(atPath: cache.path))

        let coversFile = root.appendingPathComponent("Covers")
        try original.write(to: coversFile)
        try original.write(to: file)
        let noCovers = DeletionRecovery(directory: journal.directory, books: root, covers: coversFile, cache: root)
        try noCovers.record(bookID: id, ext: "txt")
        try noCovers.recover(in: container)
        precondition(!fm.fileExists(atPath: file.path) && fm.fileExists(atPath: coversFile.path))

        try original.write(to: file)
        try original.write(to: cover)
        try fm.createDirectory(at: cache, withIntermediateDirectories: false)
        try journal.record(bookID: id, ext: "txt")
        try replacement.write(to: file, options: .atomic)
        try fm.moveItem(at: cover, to: root.appendingPathComponent("old.png"))
        try fm.createDirectory(at: cover, withIntermediateDirectories: false)
        try replacement.write(to: cover.appendingPathComponent("keep"))
        try fm.moveItem(at: cache, to: root.appendingPathComponent("old-cache"))
        try fm.createDirectory(at: cache, withIntermediateDirectories: false)
        try journal.recover(in: container)
        let preserved = try Data(contentsOf: file)
        precondition(preserved == replacement && fm.fileExists(atPath: cover.appendingPathComponent("keep").path))
        precondition(fm.fileExists(atPath: cache.path) && !fm.fileExists(atPath: intent.path))

        try journal.record(bookID: id, ext: "txt")
        try original.write(to: file)
        try journal.recover(in: container)
        precondition(fm.fileExists(atPath: file.path) && !fm.fileExists(atPath: cache.path))

        let legacy = try JSONEncoder().encode(["bookID": id, "ext": "txt"])
        try legacy.write(to: intent)
        try journal.recover(in: container)
        precondition(fm.fileExists(atPath: file.path) && !fm.fileExists(atPath: intent.path))

        let missingID = UUID().uuidString
        let lateFile = root.appendingPathComponent("\(missingID).txt")
        try journal.record(bookID: missingID, ext: "txt")
        try replacement.write(to: lateFile)
        try journal.recover(in: container)
        precondition(fm.fileExists(atPath: lateFile.path))

        try journal.record(bookID: id, ext: "txt")
        let validIntent = try Data(contentsOf: intent)
        try Data().write(to: intent)
        try journal.record(bookID: missingID, ext: "txt")
        do {
            try journal.recover(in: container)
            preconditionFailure("unreadable intent must be reported")
        } catch is DecodingError {}
        precondition(fm.fileExists(atPath: file.path) && fm.fileExists(atPath: intent.path))
        precondition(!fm.fileExists(atPath: lateFile.path))
        try validIntent.write(to: intent)
        try journal.recover(in: container)
        precondition(!fm.fileExists(atPath: file.path) && !fm.fileExists(atPath: intent.path))

        try original.write(to: file)
        try journal.record(bookID: id, ext: "txt")
        try fm.moveItem(at: file, to: lateFile)
        try fm.createSymbolicLink(at: file, withDestinationURL: lateFile)
        try journal.recover(in: container)
        let target = try fm.destinationOfSymbolicLink(atPath: file.path)
        precondition(target == lateFile.path && fm.fileExists(atPath: lateFile.path))
        print("Deletion crash recovery check passed")
    }
}
