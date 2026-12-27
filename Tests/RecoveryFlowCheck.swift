import Foundation
import SwiftData

enum SettingsKey {
    static let theme = "read.theme"
    static let fontScale = "read.fontScale"
    static let lineHeight = "read.lineHeight"
    static let fontName = "read.fontName"
    static let speechRate = "read.speechRate"
    static let margin = "read.margin"
    static let autoScrollSpeed = "read.autoScrollSpeed"
    static let followSystemDark = "read.followSystemDark"
}

enum ReadTheme: String { case light, sepia, green, dark }
enum ReadFont: String { case system, songti, heiti, kaiti }

@main
struct RecoveryFlowCheck {
    @MainActor
    static func main() async throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
        precondition(home.lastPathComponent == "recovery-home")
        precondition(home.deletingLastPathComponent().lastPathComponent.hasPrefix("stillread-check."))
        let journal = RestoreRecovery.app
        for url in [Paths.documents, Paths.epubCache, journal.directory] {
            precondition(url.resolvingSymlinksInPath().path.hasPrefix(home.path + "/"))
            precondition(!fm.fileExists(atPath: url.path))
        }
        Paths.ensure()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Book.self, Highlight.self, configurations: config)
        let book = Book(bookID: UUID().uuidString, title: "恢复测试", author: "", ext: "txt", totalUnits: 1)
        let body = Data("第一章".utf8)
        try body.write(to: book.fileURL)
        let mark = Highlight(bookID: book.bookID, kind: "bookmark", chapterIndex: 0, text: "第一章")
        let plan = try BackupService.prepareExport(books: [book], highlights: [mark])
        let archive = try await BackupService.createArchive(from: plan)
        defer { try? fm.removeItem(at: archive) }
        try fm.removeItem(at: book.fileURL)

        let legacy = try journal.begin()
        let legacyID = UUID().uuidString
        let legacyFile = Paths.books.appendingPathComponent(legacyID + ".txt")
        try Data().write(to: legacyFile)
        guard let identity = try BookFileIdentity(legacyFile) else { preconditionFailure() }
        let record = legacy.appendingPathComponent(UUID().uuidString + ".json")
        try JSONSerialization.data(withJSONObject: ["bookID": legacyID, "ext": "txt", "cover": false,
                                                     "device": identity.device, "inode": identity.inode]).write(to: record)
        let replacement = Data("替换后的内容".utf8)
        let writer = try FileHandle(forWritingTo: legacyFile)
        try writer.write(contentsOf: replacement)
        try writer.close()

        let pending = try journal.begin()
        let id = UUID().uuidString
        let partial = Paths.books.appendingPathComponent(id + ".txt")
        let cover = Paths.covers.appendingPathComponent(id + ".png")
        for destination in [partial, cover] {
            let temporary = pending.appendingPathComponent(".restore-" + UUID().uuidString)
            try body.write(to: temporary)
            try journal.record(pending, bookID: id, ext: "txt", cover: destination == cover, temporary: temporary)
            try fm.moveItem(at: temporary, to: destination)
        }
        let saved = home.appendingPathComponent("saved-covers")
        try fm.moveItem(at: Paths.covers, to: saved)
        let blocker = URL(fileURLWithPath: Paths.covers.path, isDirectory: false)
        try body.write(to: blocker)

        let preview = try BackupService.prepareRestore(from: archive, existingBookIDs: [])
        defer { BackupService.discard(preview) }
        precondition(preview.conflictingBookCount == 0)
        let result = try await BackupService.apply(preview, existingBookIDs: [], context: ModelContext(container),
                                                   duplicateConflicts: false)
        precondition(result.restoredBookCount == 1 && result.restoredMarkCount == 1 && result.restoredAsCopies == 0)
        precondition(!fm.fileExists(atPath: preview.stagedDirectory.path) && !fm.fileExists(atPath: partial.path))
        let deferred = try fm.contentsOfDirectory(atPath: pending.path)
        precondition(deferred.contains("intent") && deferred.filter { $0.hasSuffix(".json") }.count == 1)
        let untouched = try Data(contentsOf: blocker)
        precondition(untouched == body)
        try fm.removeItem(at: blocker)
        try fm.moveItem(at: saved, to: Paths.covers)
        let previous = try Data(contentsOf: cover)
        precondition(previous == body)
        try replacement.write(to: cover, options: .atomic)
        try journal.recover(in: container)

        let verifier = ModelContext(container)
        let books = try verifier.fetch(FetchDescriptor<Book>())
        let marks = try verifier.fetch(FetchDescriptor<Highlight>())
        precondition(books.map(\.bookID) == [book.bookID] && marks.map(\.bookID) == [book.bookID])
        let restored = try Data(contentsOf: books[0].fileURL)
        let preserved = try [cover, legacyFile].map { try Data(contentsOf: $0) }
        precondition(restored == body && preserved == [replacement, replacement])
        let remaining = try fm.contentsOfDirectory(atPath: journal.directory.path)
        precondition(remaining == [legacy.lastPathComponent] && fm.fileExists(atPath: record.path))
    }
}
