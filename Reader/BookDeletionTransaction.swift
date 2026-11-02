import Foundation
import SwiftData

/// 将书籍和关联标记作为一个 SwiftData 事务删除。
/// 保存失败必须回滚，否则同一 context 后续保存会意外提交这次未完成的删除。
enum BookDeletionTransaction {
    /// 在自己的 context 里按稳定 ID 查找并提交，不能回滚书架界面中别的待保存改变。
    @discardableResult
    static func delete(bookID: String,
                       in container: ModelContainer,
                       save: ((ModelContext) throws -> Void)? = nil) throws -> Bool {
        let context = ModelContext(container)
        do {
            let books = try context.fetch(FetchDescriptor<Book>(
                predicate: #Predicate { $0.bookID == bookID }
            ))
            guard let book = books.first else { return false }
            let marks = try context.fetch(FetchDescriptor<Highlight>(
                predicate: #Predicate { $0.bookID == bookID }
            ))
            marks.forEach(context.delete)
            context.delete(book)
            if let save {
                try save(context)
            } else {
                try context.save()
            }
            return true
        } catch {
            context.rollback()
            throw error
        }
    }
}
