import Foundation
import SwiftData

private enum ExpectedSaveFailure: Error { case forced }

@main
struct BookDeletionTransactionCheck {
    static func main() throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Book.self, Highlight.self, configurations: configuration)
        let setupContext = ModelContext(container)
        let book = Book(bookID: "rollback-book", title: "Keep me", author: "", ext: "epub", totalUnits: 1)
        let mark = Highlight(bookID: book.bookID, kind: "bookmark", text: "Keep this too")
        setupContext.insert(book)
        setupContext.insert(mark)
        try setupContext.save()

        // 模拟书架此刻还有用户刚导入、尚未保存的数据。删除失败不许回滚它。
        let shelfContext = ModelContext(container)
        let pendingBook = Book(bookID: "pending-book", title: "Keep pending", author: "", ext: "epub", totalUnits: 1)
        shelfContext.insert(pendingBook)
        let target = try shelfContext.fetch(FetchDescriptor<Book>())
            .first { $0.bookID == book.bookID }!
        target.scrollRatio = 0.42
        target.readingOffset = 64

        // 模拟 BookshelfView 删除前的 preflight：先落盘阅读页尚未保存的进度。
        try shelfContext.save()

        do {
            try BookDeletionTransaction.delete(bookID: book.bookID, in: container) { _ in
                throw ExpectedSaveFailure.forced
            }
            preconditionFailure("the injected save failure must escape")
        } catch ExpectedSaveFailure.forced {
            // expected
        }

        let books = try shelfContext.fetch(FetchDescriptor<Book>())
        let marks = try shelfContext.fetch(FetchDescriptor<Highlight>())
        precondition(books.contains(where: { $0.bookID == book.bookID }),
                     "failed deletion must not remain pending in the context")
        precondition(marks.contains(where: { $0.bookID == book.bookID }),
                     "failed deletion must keep associated marks")

        try shelfContext.save()
        let verificationContext = ModelContext(container)
        let persistedBooks = try verificationContext.fetch(FetchDescriptor<Book>())
        let persistedMarks = try verificationContext.fetch(FetchDescriptor<Highlight>())
        precondition(persistedBooks.contains(where: { $0.bookID == book.bookID }),
                     "a later save must not commit the previously failed deletion")
        precondition(persistedMarks.contains(where: { $0.bookID == book.bookID }),
                     "a later save must not commit the previously failed mark deletion")
        let persistedTarget = persistedBooks.first { $0.bookID == book.bookID }
        precondition(persistedTarget?.scrollRatio == 0.42 && persistedTarget?.readingOffset == 64,
                     "deletion preflight must retain a just-saved reading position")

        let didDelete = try BookDeletionTransaction.delete(bookID: book.bookID, in: container)
        precondition(didDelete, "persisted book must be deleted by its stable ID")
        let refreshedBooks = try shelfContext.fetch(FetchDescriptor<Book>())
        precondition(!refreshedBooks.contains(where: { $0.bookID == book.bookID }),
                     "bookshelf context must observe the committed deletion")
        precondition(refreshedBooks.contains(where: { $0.bookID == pendingBook.bookID }),
                     "bookshelf refresh must retain its separately saved book")
        let refreshedMarks = try shelfContext.fetch(FetchDescriptor<Highlight>())
        precondition(!refreshedMarks.contains(where: { $0.bookID == book.bookID }),
                     "bookshelf context must observe associated mark deletion")

        try shelfContext.save()
        let finalContext = ModelContext(container)
        let finalBooks = try finalContext.fetch(FetchDescriptor<Book>())
        precondition(!finalBooks.contains(where: { $0.bookID == book.bookID }),
                     "a later bookshelf save must not resurrect the deleted book")
        print("Book deletion rollback check passed")
    }
}
