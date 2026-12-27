import SwiftData

enum BookImportTransaction {
    @MainActor private static var lastBatch: Task<Void, Never>?

    @MainActor
    @discardableResult
    static func enqueue(_ batch: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = lastBatch
        let task = Task {
            await previous?.value
            await batch()
        }
        lastBatch = task
        return task
    }

    @MainActor
    static func insert(_ draft: ImportService.BookDraft, in container: ModelContainer) throws {
        do {
            let book = Book(bookID: draft.bookID, title: draft.title, author: draft.author,
                            ext: draft.ext, totalUnits: draft.totalUnits, textLayout: draft.textLayout)
            book.sourceDigest = draft.sourceDigest
            try insert([book], in: container)
            ImportService.finishPrepared(draft)
        } catch {
            ImportService.discardPrepared(draft)
            throw error
        }
    }

    static func insert(_ books: [Book], in container: ModelContainer,
                       save: ((ModelContext) throws -> Void)? = nil) throws {
        let context = ModelContext(container)
        books.forEach(context.insert)
        do {
            if let save { try save(context) } else { try context.save() }
        } catch {
            context.rollback()
            throw error
        }
    }
}
