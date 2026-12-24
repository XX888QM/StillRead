import Foundation
import SwiftData

enum BookFormat: String {
    case epub, pdf, txt

    /// TXT 导入时就被转成 EPUB 那套目录结构了，所以按 EPUB 一样渲染
    var readsLikeEpub: Bool { self != .pdf }
}

@Model
final class Book {
    /// 一本书一个 id，文件名、解包目录、封面都用它
    var bookID: String = UUID().uuidString
    var title: String = ""
    var author: String = ""
    var ext: String = "epub"
    var addedAt: Date = Date()
    var lastOpenedAt: Date?

    // 阅读进度
    var chapterIndex: Int = 0        // EPUB 读到第几章
    var scrollRatio: Double = 0      // 该章滚到哪（0~1）
    /// EPUB 当前可见文字的章内字符偏移；-1 表示旧数据，回退到 scrollRatio。
    var readingOffset: Int = -1
    var pdfPage: Int = 0             // PDF 读到第几页
    var totalUnits: Int = 1          // EPUB 章数 / PDF 页数
    static let textLayouts = 0...1
    var textLayout: Int = 0
    var textTitle: String = ""

    init(bookID: String, title: String, author: String, ext: String, totalUnits: Int, textLayout: Int = 0) {
        self.bookID = bookID
        self.title = title
        self.author = author
        self.ext = ext
        self.totalUnits = max(totalUnits, 1)
        self.textLayout = textLayout
        self.addedAt = Date()
    }

    var format: BookFormat { BookFormat(rawValue: ext) ?? .epub }
    var fileURL: URL { Paths.books.appendingPathComponent("\(bookID).\(ext)") }
    var cacheDir: URL { Paths.epubCache.appendingPathComponent(bookID) }
    var coverURL: URL { Paths.covers.appendingPathComponent("\(bookID).png") }

    /// 0~1；没打开过就是 0（第一页不算"已读"）
    var progress: Double {
        guard lastOpenedAt != nil else { return 0 }
        let total = Double(max(totalUnits, 1))
        switch format {
        case .epub, .txt:
            return min(1, (Double(chapterIndex) + scrollRatio) / total)
        case .pdf:
            return min(1, Double(pdfPage + 1) / total)
        }
    }

    /// 删书：数据库记录之外的文件也一起清掉
    func deleteFiles() {
        let fm = FileManager.default
        try? fm.removeItem(at: fileURL)
        try? fm.removeItem(at: cacheDir)
        try? fm.removeItem(at: coverURL)
    }
}

enum Paths {
    static let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    static let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]

    static let books = documents.appendingPathComponent("Books", isDirectory: true)
    static let covers = documents.appendingPathComponent("Covers", isDirectory: true)
    static let epubCache = caches.appendingPathComponent("Epub", isDirectory: true)

    static func ensure() {
        for dir in [books, covers, epubCache] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
