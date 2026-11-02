import Foundation
import SwiftData

@main
struct ReadingAnchorModelCheck {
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
        print("PASS: default ratio fallback and persisted text anchors")
    }
}
