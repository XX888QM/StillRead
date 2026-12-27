import Foundation
import SwiftData

/// A durable intent bridges the SwiftData commit and removal of the book's files.
struct DeletionRecovery {
    private struct Intent: Codable {
        let bookID: String
        let ext: String
        let book: BookFileIdentity?
        let cover: BookFileIdentity?
        let cache: BookFileIdentity?
    }
    let directory: URL
    let books: URL
    let covers: URL
    let cache: URL

    static var app: Self {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return Self(directory: support.appendingPathComponent("Deletion Intents", isDirectory: true),
                    books: Paths.books, covers: Paths.covers, cache: Paths.epubCache)
    }

    func record(bookID: String, ext: String) throws {
        guard UUID(uuidString: bookID) != nil, ["epub", "pdf", "txt"].contains(ext) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let hasCovers = try BookFileIdentity(covers, directory: true) != nil
        let intent = try Intent(bookID: bookID, ext: ext,
                                book: BookFileIdentity(books.appendingPathComponent("\(bookID).\(ext)"), includingChangeTime: true),
                                cover: hasCovers ? BookFileIdentity(covers.appendingPathComponent("\(bookID).png"), includingChangeTime: true) : nil,
                                cache: BookFileIdentity(cache.appendingPathComponent(bookID), directory: true, includingChangeTime: true))
        try JSONEncoder().encode(intent).write(to: directory.appendingPathComponent(bookID + ".json"), options: .atomic)
    }

    func recover(in container: ModelContainer) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        let context = ModelContext(container)
        let existing = Set(try context.fetch(FetchDescriptor<Book>()).map(\.bookID))
        var failure: Error?
        for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let id = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "json", UUID(uuidString: id) != nil else { continue }
            do {
                guard try BookFileIdentity(url) != nil else { continue }
                let intent = try JSONDecoder().decode(Intent.self, from: Data(contentsOf: url))
                guard id == intent.bookID, ["epub", "pdf", "txt"].contains(intent.ext) else { continue }
                if !existing.contains(id) {
                    try intent.book?.removeFile(at: books.appendingPathComponent("\(id).\(intent.ext)"), includingChangeTime: true)
                    try intent.cover?.removeFile(at: covers.appendingPathComponent("\(id).png"), includingChangeTime: true)
                    let folder = cache.appendingPathComponent(id)
                    if let expected = intent.cache, try BookFileIdentity(folder, directory: true, includingChangeTime: true) == expected {
                        try fm.removeItem(at: folder)
                    }
                }
                try fm.removeItem(at: url)
            } catch {
                if failure == nil { failure = error }
            }
        }
        if let failure { throw failure }
    }
}
