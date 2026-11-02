import SwiftData

enum BookImportTransaction {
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
