import Foundation
import SwiftData

private enum ExpectedFailure: Error { case save }

@main
struct BookImportTransactionCheck {
    static func main() throws {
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
        print("Book import transaction check passed")
    }
}
