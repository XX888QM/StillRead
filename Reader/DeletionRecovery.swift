import Foundation
import SwiftData

/// A durable intent bridges the SwiftData commit and removal of the book's files.
struct DeletionRecovery {
    private struct Intent: Codable { let bookID: String; let ext: String }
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
        let intent = Intent(bookID: bookID, ext: ext)
        try JSONEncoder().encode(intent).write(to: directory.appendingPathComponent(bookID + ".json"), options: .atomic)
    }

    func recover(in container: ModelContainer) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        let context = ModelContext(container)
        let existing = Set(try context.fetch(FetchDescriptor<Book>()).map(\.bookID))
        for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let intent = try JSONDecoder().decode(Intent.self, from: Data(contentsOf: url))
            guard UUID(uuidString: intent.bookID) != nil, ["epub", "pdf", "txt"].contains(intent.ext),
                  url.lastPathComponent == intent.bookID + ".json" else { continue }
            if !existing.contains(intent.bookID) {
                for file in [books.appendingPathComponent("\(intent.bookID).\(intent.ext)"),
                             covers.appendingPathComponent("\(intent.bookID).png"),
                             cache.appendingPathComponent(intent.bookID)] where fm.fileExists(atPath: file.path) {
                    try fm.removeItem(at: file)
                }
            }
            try fm.removeItem(at: url)
        }
    }
}
