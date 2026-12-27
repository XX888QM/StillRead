import Foundation
import SwiftData

/// Preserve files from a restore interrupted before its database commit.
struct RestoreRecovery {
    private struct Entry: Codable {
        let bookID: String; let ext: String; let cover: Bool
        let device: Int32; let inode: UInt64
        let identity: BookFileIdentity
        let generation: Data?
    }
    let directory: URL
    let books: URL
    let covers: URL
    let cache: URL
    private static var recoveredThisProcess = false

    static var app: Self {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return Self(directory: support.appendingPathComponent("Restore Intents", isDirectory: true),
                    books: Paths.books, covers: Paths.covers, cache: Paths.epubCache)
    }

    func begin() throws -> URL {
        let transaction = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: transaction, withIntermediateDirectories: true)
        try Data().write(to: transaction.appendingPathComponent("intent"), options: .atomic)
        return transaction
    }

    func record(_ transaction: URL, bookID: String, ext: String, cover: Bool, temporary: URL,
                readGeneration: (URL) throws -> Data = Self.generation(of:)) throws {
        guard UUID(uuidString: bookID) != nil, ["epub", "pdf", "txt"].contains(ext) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        guard let identity = try BookFileIdentity(temporary) else {
            throw CocoaError(.fileReadUnknown)
        }
        let entry = Entry(bookID: bookID, ext: ext, cover: cover,
                          device: identity.device, inode: identity.inode, identity: identity,
                          generation: try? readGeneration(temporary))
        try JSONEncoder().encode(entry).write(to: transaction.appendingPathComponent(UUID().uuidString + ".json"), options: .atomic)
    }

    private static func generation(of file: URL) throws -> Data {
        guard let value = try file.resourceValues(forKeys: [.generationIdentifierKey]).generationIdentifier,
              !(value is NSNull) else {
            throw CocoaError(.fileReadUnknown)
        }
        return try NSKeyedArchiver.archivedData(withRootObject: value, requiringSecureCoding: true)
    }

    @MainActor
    static func recoverOnce(in container: ModelContainer, journal: Self = .app) throws {
        guard !recoveredThisProcess else { return }
        try journal.recover(in: container)
        recoveredThisProcess = true
    }

    func recover(in container: ModelContainer) throws {
        let fm = FileManager.default
        let transactions: [URL]
        do { transactions = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile { return }
        let context = ModelContext(container)
        let existing = Set(try context.fetch(FetchDescriptor<Book>()).map(\.bookID))
        for transaction in transactions {
            try? rollback(transaction, keeping: existing)
        }
    }

    func rollback(_ transaction: URL, keeping existing: Set<String> = []) throws {
        let fm = FileManager.default
        guard transaction.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
              UUID(uuidString: transaction.lastPathComponent) != nil,
              try BookFileIdentity(transaction, directory: true) != nil else { return }
        let intent = transaction.appendingPathComponent("intent")
        let items = try fm.contentsOfDirectory(at: transaction, includingPropertiesForKeys: nil)
        var failure: Error?
        for item in items where item.lastPathComponent.hasPrefix(".restore-") {
            let suffix = String(item.lastPathComponent.dropFirst(".restore-".count))
            guard suffix == "book" || suffix == "cover" || UUID(uuidString: suffix) != nil else { continue }
            do { try BookFileIdentity(item)?.removeFile(at: item) }
            catch { if failure == nil { failure = error } }
        }
        if try BookFileIdentity(intent) != nil {
            let records = items.filter { $0.pathExtension == "json" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
            var hasUnreadableRecords = false
            for record in records {
                guard (try? BookFileIdentity(record)) != nil,
                      let entry = try? JSONDecoder().decode(Entry.self, from: Data(contentsOf: record)),
                      entry.generation?.isEmpty == false, entry.device == entry.identity.device, entry.inode == entry.identity.inode,
                      UUID(uuidString: entry.bookID) != nil, ["epub", "pdf", "txt"].contains(entry.ext) else {
                    hasUnreadableRecords = true
                    continue
                }
                do {
                    if !existing.contains(entry.bookID) { try removeUncommittedFile(entry) }
                    try fm.removeItem(at: record)
                } catch {
                    if failure == nil { failure = error }
                }
            }
            if !hasUnreadableRecords && failure == nil { try fm.removeItem(at: intent) }
        }
        if let failure { throw failure }
        if try fm.contentsOfDirectory(atPath: transaction.path).isEmpty { try fm.removeItem(at: transaction) }
    }

    private func removeUncommittedFile(_ entry: Entry) throws {
        let name = entry.bookID + "." + (entry.cover ? "png" : entry.ext)
        let source = (entry.cover ? covers : books).appendingPathComponent(name)
        guard let current = try BookFileIdentity(source, includingChangeTime: true),
              try BookFileIdentity(source) == entry.identity,
              try Self.generation(of: source) == entry.generation else { return }
        if !entry.cover {
            let folder = cache.appendingPathComponent(entry.bookID)
            if try BookFileIdentity(folder, directory: true) != nil { try FileManager.default.removeItem(at: folder) }
        }
        try current.removeFile(at: source, includingChangeTime: true)
    }
}
