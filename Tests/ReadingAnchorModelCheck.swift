import Foundation
import SwiftData

@main
struct ReadingAnchorModelCheck {
    @MainActor
    static func main() throws {
        let container = try ModelContainer(for: Book.self, Highlight.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let book = Book(bookID: "book", title: "Book", author: "", ext: "epub", totalUnits: 1)
        let bookmark = Highlight(bookID: book.bookID, kind: "bookmark", scrollRatio: 0.4, text: "Saved text")
        context.insert(book)
        context.insert(bookmark)
        try context.save()

        guard book.readingOffset == -1, bookmark.bookmarkOffset == -1 else {
            fatalError("new anchors must default to -1 so existing ratio-only records keep working")
        }
        book.readingOffset = 234
        bookmark.bookmarkOffset = 234
        try context.save()

        let restoredBook = try context.fetch(FetchDescriptor<Book>()).first
        let restoredBookmark = try context.fetch(FetchDescriptor<Highlight>()).first
        guard restoredBook?.readingOffset == 234, restoredBookmark?.bookmarkOffset == 234 else {
            fatalError("persisted text anchors did not survive a SwiftData save")
        }
        func matchingMarks() throws -> [Highlight] {
            try context.fetch(FetchDescriptor<Highlight>()).filter { !$0.isBookmark }
        }
        func line() -> Highlight {
            Highlight(bookID: book.bookID, kind: "highlight", text: "Saved", startOffset: 10, length: 5)
        }
        let older = line(), newer = line()
        older.createdAt = Date(timeIntervalSince1970: 1)
        older.colorRaw = HLColor.pink.rawValue
        newer.createdAt = Date(timeIntervalSince1970: 2)
        newer.colorRaw = HLColor.blue.rawValue
        context.insert(older)
        context.insert(newer)
        try context.save()
        for marks in [[older, newer, bookmark], [bookmark, newer, older]] {
            precondition(MarkStore.latestHighlights(in: marks).map(\.color) == [.blue])
            precondition(MarkStore.chapterHighlights(in: marks, chapter: 0).map(\.color) == [.blue])
            precondition(MarkStore.chapterHighlights(in: marks, chapter: 1).isEmpty)
        }
        book.readingOffset = 567
        try MarkStore.insert(line(), in: context)
        let saved = try matchingMarks()
        precondition(saved.count == 1 && saved[0].color == .blue)
        try MarkStore.setColor(.green, for: saved[0], in: context)
        let updated = try matchingMarks()
        precondition(updated.count == 1 && updated[0].color == .green)
        let replacement = line()
        replacement.text = "Other"
        try MarkStore.insert(replacement, in: context)
        let distinct = try matchingMarks()
        precondition(distinct.count == 2 && Set(distinct.map(\.text)) == ["Saved", "Other"])
        let list = MarkStore.latestHighlights(in: distinct)
        precondition(list.map(\.text) == ["Other", "Saved"])
        precondition(MarkStore.chapterHighlights(in: distinct, chapter: 0).map(\.text) == ["Other"])
        try MarkStore.setColor(.pink, for: list[0], in: context)
        let recolored = try matchingMarks()
        precondition(recolored.first { $0.text == "Other" }?.color == .pink)
        precondition(recolored.first { $0.text == "Saved" }?.color == .green)
        try MarkStore.delete(list[0], in: context)
        do {
            try MarkStore.delete(updated[0], in: context) { _ in throw CocoaError(.fileWriteOutOfSpace) }
            preconditionFailure("failed deletion must throw")
        } catch CocoaError.fileWriteOutOfSpace {}
        let retained = try matchingMarks()
        precondition(retained.count == 1 && retained[0].color == .green)
        precondition(book.readingOffset == 567 && context.hasChanges)
        let persisted = try ModelContext(container).fetch(FetchDescriptor<Book>()).first
        precondition(persisted?.readingOffset == 234)
        try MarkStore.delete(retained[0], in: context)
        try MarkStore.insert(Highlight(bookID: book.bookID, kind: "bookmark", scrollRatio: 0.8), in: context)
        let remaining = try context.fetch(FetchDescriptor<Highlight>())
        precondition(remaining.count == 2 && remaining.allSatisfy(\.isBookmark))
        try MarkStore.delete(bookmark, in: context)
        let survivor = try context.fetch(FetchDescriptor<Highlight>())
        precondition(survivor.count == 1 && survivor[0].scrollRatio == 0.8)
        func longLine(_ text: String) -> Highlight {
            Highlight(bookID: book.bookID, kind: "highlight", text: text, startOffset: 42, length: 600)
        }
        let prefix = String(repeating: "甲", count: 500)
        let legacy = longLine(prefix)
        legacy.colorRaw = HLColor.green.rawValue
        try MarkStore.insert(legacy, in: context)
        let other = String(repeating: "乙", count: 600)
        try MarkStore.insert(longLine(other), in: context)
        let full = prefix + String(repeating: "甲", count: 100)
        try MarkStore.insert(longLine(full), in: context)
        let completed = try matchingMarks()
        precondition(completed.count == 2 && completed.first { $0.text == full }?.color == .green)
        precondition(completed.contains { $0.text == other })
        let latest = MarkStore.chapterHighlights(in: completed, chapter: 0)
        precondition(latest.map(\.text) == [full])
        let completedAt = latest[0].createdAt
        try MarkStore.insert(longLine(full), in: context)
        let repeated = try matchingMarks()
        precondition(repeated.count == 2 && repeated.first { $0.text == full }?.createdAt == completedAt)
        try MarkStore.insert(longLine(prefix + String(repeating: "丙", count: 100)), in: context)
        let samePrefix = try matchingMarks()
        precondition(samePrefix.count == 3)
        try MarkStore.insert(longLine(full), in: context)
        let resumed = try matchingMarks()
        precondition(resumed.count == 3 && MarkStore.chapterHighlights(in: resumed, chapter: 0).map(\.color) == [.green])
        print("PASS: default ratio fallback and persisted text anchors")
    }
}
