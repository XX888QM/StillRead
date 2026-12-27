import Foundation
import SwiftData

private enum ExpectedFailure: Error { case save }

@main
struct BookImportTransactionCheck {
    @MainActor
    static func main() async throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Book.self, Highlight.self, configurations: configuration)
        let shelf = ModelContext(container)
        let existing = Book(bookID: "existing", title: "Existing", author: "", ext: "txt", totalUnits: 1)
        shelf.insert(existing)
        try shelf.save()
        existing.readingOffset = 123
        let imported = Book(bookID: "imported", title: "Imported", author: "", ext: "txt", totalUnits: 1)
        do {
            try BookImportTransaction.insert([imported], in: container) { _ in throw ExpectedFailure.save }
            preconditionFailure("save failure must escape")
        } catch ExpectedFailure.save { }
        precondition(existing.readingOffset == 123, "failed import must not roll back unsaved progress")
        try shelf.save()
        let check = ModelContext(container)
        let books = try check.fetch(FetchDescriptor<Book>())
        precondition(books.first(where: { $0.bookID == "existing" })?.readingOffset == 123)
        precondition(!books.contains(where: { $0.bookID == "imported" }))
        try BookImportTransaction.insert([Book(bookID: "success", title: "Success", author: "", ext: "txt", totalUnits: 1)], in: container)
        let refreshed = try shelf.fetch(FetchDescriptor<Book>())
        precondition(refreshed.contains(where: { $0.bookID == "success" }))
        var order = [Int]()
        BookImportTransaction.enqueue {
            order.append(1)
            await Task.yield()
            try! BookImportTransaction.insert([Book(bookID: "queued", title: "Queued", author: "", ext: "txt", totalUnits: 1)], in: container)
            order.append(2)
        }
        await BookImportTransaction.enqueue {
            let query = FetchDescriptor<Book>(predicate: #Predicate { $0.bookID == "queued" })
            let count = try? ModelContext(container).fetchCount(query)
            precondition(count == 1)
            order.append(3)
        }.value
        precondition(order == [1, 2, 3])
        let fm = FileManager.default
        let environment = ProcessInfo.processInfo.environment
        guard let home = environment["CFFIXED_USER_HOME"], let temp = environment["TMPDIR"],
              URL(fileURLWithPath: home).resolvingSymlinksInPath().path == Paths.documents.deletingLastPathComponent().resolvingSymlinksInPath().path,
              URL(fileURLWithPath: home).resolvingSymlinksInPath().path == URL(fileURLWithPath: temp).appendingPathComponent("import-home").resolvingSymlinksInPath().path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        Paths.ensure()
        try await checkReplacedInput(container)
        try await checkFinderFailures()
        try checkCovers(container)
        let transactions = try fm.contentsOfDirectory(atPath: RestoreRecovery.app.directory.path)
        precondition(transactions.isEmpty)
        print("Book import transaction check passed")
    }

    @MainActor
    static func checkReplacedInput(_ container: ModelContainer) async throws {
        let fm = FileManager.default
        let inbox = Paths.documents.appendingPathComponent("Inbox", isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        let file = inbox.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? fm.removeItem(at: file) }
        var active = Set<ImportService.StagedSource>()
        let old = Data("one transfer".utf8)
        let new = Data("new transfer".utf8)
        try old.write(to: file)
        let first = ImportService.receive(file, active: &active, captureImmediately: true)!
        precondition(ImportService.receive(file, active: &active, captureImmediately: true) == nil)
        try new.write(to: file, options: .atomic)
        let second = ImportService.receive(file, active: &active, captureImmediately: true)!
        precondition(active.count == 2)
        let a = try await first.snapshot.value
        let b = try await second.snapshot.value
        defer {
            ImportService.discardStagedDuplicate(a.url)
            ImportService.discardStagedDuplicate(b.url)
            let session = a.url.deletingLastPathComponent().deletingLastPathComponent()
            precondition(rmdir(session.path) == 0)
        }
        precondition((try? Data(contentsOf: a.url)) == old && (try? Data(contentsOf: b.url)) == new)
        precondition(a.digest != b.digest)
        do {
            _ = try ImportService.prepare(from: a.url, digest: b.digest)
            preconditionFailure()
        } catch Epub.EpubError.sourceChanged { }
        for (candidate, snapshot) in [(first, a), (second, b)] {
            let draft = try ImportService.prepare(from: snapshot.url, digest: snapshot.digest, stagedSource: candidate.source)
            try BookImportTransaction.insert(draft, in: container)
            let books = try ModelContext(container).fetch(FetchDescriptor<Book>())
            let book = books.first { $0.bookID == draft.bookID }!
            defer { book.deleteFiles() }
            precondition(book.sourceDigest == snapshot.digest && (try? ContentFingerprint.digest(of: book.fileURL)) == snapshot.digest)
            ImportService.markStagedSourceHandled(candidate.source!, matching: snapshot.digest, bookID: draft.bookID)
            precondition(fm.fileExists(atPath: file.path) == (candidate.source == first.source))
        }
    }

    static func checkFinderFailures() async throws {
        let fm = FileManager.default
        for ext in ["epub", "pdf"] {
            let file = Paths.documents.appendingPathComponent(UUID().uuidString + "." + ext)
            defer { try? fm.removeItem(at: file) }
            try Data("broken".utf8).write(to: file)
            let source = ImportService.StagedSource(file)!
            let digest = try ContentFingerprint.digest(of: file)
            func pending() -> Bool { ImportService.inboxURLs().contains { $0.lastPathComponent == file.lastPathComponent } }
            for error: Error in [Zip.ZipError.insufficientBookSpace, Epub.EpubError.sourceChanged, CocoaError(.fileReadUnknown),
                                  CocoaError(.fileWriteOutOfSpace), CocoaError(.fileReadNoPermission)] {
                ImportService.markStagedSourceFailed(source, matching: digest, error: error)
                precondition(pending())
            }
            ImportService.markStagedSourceFailed(source, matching: nil, error: CocoaError(.fileReadCorruptFile))
            precondition(pending())
            do {
                _ = try ImportService.prepare(from: file, digest: digest, stagedSource: source)
                preconditionFailure()
            } catch Zip.ZipError.notZip { }
              catch ImportService.ImportError.unreadablePDF { }
            precondition(!pending() && !pending())
            try Data("broken".utf8).write(to: file, options: .atomic)
            precondition(pending())
            ImportService.markStagedSourceFailed(ImportService.StagedSource(file)!, matching: digest, error: CocoaError(.fileReadCorruptFile))
            precondition(!pending())
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: UInt64(UInt32.max))
            try handle.close()
            precondition(pending())
            var active = Set<ImportService.StagedSource>()
            let input = ImportService.receive(file, active: &active, captureImmediately: false)!
            do {
                _ = try await input.snapshot.value
                preconditionFailure()
            } catch CocoaError.fileReadTooLarge { }
            precondition(!pending() && !pending())
            try Data("retry".utf8).write(to: file, options: .atomic)
            precondition(pending())
        }
    }

    @MainActor
    static func checkCovers(_ container: ModelContainer) throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let index = dir.appendingPathComponent("container.xml")
        let package = dir.appendingPathComponent("book.opf")
        let chapter = dir.appendingPathComponent("chapter.xhtml")
        let cover = dir.appendingPathComponent("cover.png")
        try Data(#"<container><rootfile full-path="book.opf"/></container>"#.utf8).write(to: index)
        try Data(#"<package><manifest><item id="text" href="chapter.xhtml" media-type="application/xhtml+xml"/><item id="cover" href="cover.png" media-type="image/png"/></manifest><spine><itemref idref="text"/></spine></package>"#.utf8).write(to: package)
        try Data("<html><body>text</body></html>".utf8).write(to: chapter)
        try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=")!.write(to: cover)
        func prepare(_ name: String) throws -> ImportService.BookDraft {
            let epub = dir.appendingPathComponent(UUID().uuidString + ".epub")
            try Zip.createStored(entries: [(index, "META-INF/container.xml"), (package, "book.opf"),
                                           (chapter, "chapter.xhtml"), (cover, name)], to: epub)
            return try ImportService.prepare(from: epub, digest: ContentFingerprint.digest(of: epub))
        }
        let fake = try prepare("cover.png/hidden.png")
        precondition(!fm.fileExists(atPath: Paths.covers.appendingPathComponent(fake.bookID + ".png").path))
        ImportService.discardPrepared(fake)
        let real = try prepare("cover.png")
        precondition(fm.fileExists(atPath: Paths.covers.appendingPathComponent(real.bookID + ".png").path))
        ImportService.discardPrepared(real)
        guard rmdir(Paths.covers.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let blocker = Paths.documents.appendingPathComponent("Covers", isDirectory: false)
        let retained = Data("existing file".utf8)
        try retained.write(to: blocker, options: .withoutOverwriting)
        defer {
            try? fm.removeItem(at: blocker)
            Paths.ensure()
        }
        let blocked = try prepare("cover.png")
        ImportService.discardPrepared(blocked)
        let draft = try prepare("cover.png")
        let digest = try ContentFingerprint.digest(of: Paths.books.appendingPathComponent(draft.bookID + ".epub"))
        try BookImportTransaction.insert(draft, in: container)
        let books = try ModelContext(container).fetch(FetchDescriptor<Book>())
        let book = books.first { $0.bookID == draft.bookID }!
        defer { book.deleteFiles() }
        precondition(book.sourceDigest == digest && (try? Data(contentsOf: blocker)) == retained)
        for id in [fake.bookID, real.bookID, blocked.bookID] {
            precondition(!fm.fileExists(atPath: Paths.books.appendingPathComponent(id + ".epub").path))
            precondition(!fm.fileExists(atPath: Paths.epubCache.appendingPathComponent(id).path))
        }
    }
}
