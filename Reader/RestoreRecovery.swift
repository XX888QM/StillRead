import Foundation
import SwiftData
import Darwin

/// Preserve files from a restore interrupted before its database commit.
struct RestoreRecovery {
    private struct Entry: Codable {
        let bookID: String; let ext: String; let cover: Bool
        let device: Int32; let inode: UInt64
    }
    let directory: URL
    let books: URL
    let covers: URL
    private static var recoveredThisProcess = false

    static var app: Self {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return Self(directory: support.appendingPathComponent("Restore Intents", isDirectory: true),
                    books: Paths.books, covers: Paths.covers)
    }

    func begin() throws -> URL {
        let transaction = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: transaction, withIntermediateDirectories: true)
        try Data().write(to: transaction.appendingPathComponent("intent"), options: .atomic)
        return transaction
    }

    func record(_ transaction: URL, bookID: String, ext: String, cover: Bool, temporary: URL) throws {
        guard UUID(uuidString: bookID) != nil, ["epub", "pdf", "txt"].contains(ext) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        var info = stat()
        guard lstat(temporary.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw CocoaError(.fileReadUnknown)
        }
        let entry = Entry(bookID: bookID, ext: ext, cover: cover, device: info.st_dev, inode: info.st_ino)
        try JSONEncoder().encode(entry).write(to: transaction.appendingPathComponent(UUID().uuidString + ".json"), options: .atomic)
    }

    @MainActor
    static func recoverOnce(in container: ModelContainer) throws {
        guard !recoveredThisProcess else { return }
        try app.recover(in: container)
        recoveredThisProcess = true
    }

    func recover(in container: ModelContainer) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        let context = ModelContext(container)
        let existing = Set(try context.fetch(FetchDescriptor<Book>()).map(\.bookID))
        for transaction in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            guard UUID(uuidString: transaction.lastPathComponent) != nil else { continue }
            let intent = transaction.appendingPathComponent("intent")
            guard fm.fileExists(atPath: intent.path) else { continue }
            let records = try fm.contentsOfDirectory(at: transaction, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
            for record in records {
                let entry = try JSONDecoder().decode(Entry.self, from: Data(contentsOf: record))
                guard UUID(uuidString: entry.bookID) != nil, ["epub", "pdf", "txt"].contains(entry.ext) else { continue }
                guard !existing.contains(entry.bookID) else { continue }
                let name = entry.bookID + "." + (entry.cover ? "png" : entry.ext)
                let source = (entry.cover ? covers : books).appendingPathComponent(name)
                var info = stat()
                if lstat(source.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                   info.st_dev == entry.device, info.st_ino == entry.inode {
                    try fm.removeItem(at: source)
                }
            }
            for record in records { try fm.removeItem(at: record) }
            try fm.removeItem(at: intent)
            for item in try fm.contentsOfDirectory(at: transaction, includingPropertiesForKeys: nil)
                where item.lastPathComponent.hasPrefix(".restore-") {
                try fm.removeItem(at: item)
            }
            if try fm.contentsOfDirectory(atPath: transaction.path).isEmpty { try fm.removeItem(at: transaction) }
        }
    }
}
