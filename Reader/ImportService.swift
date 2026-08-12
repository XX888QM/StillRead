import Foundation
import PDFKit
import UIKit

/// 导书：拷进沙盒 -> 读书名作者 -> 存封面
enum ImportService {

    enum ImportError: LocalizedError {
        case unsupported(String)

        var errorDescription: String? {
            switch self {
            case .unsupported(let ext):
                return String(format: NSLocalizedString(
                    ".%@ isn't supported yet — only EPUB, PDF, and TXT for now.", comment: ""), ext)
            }
        }
    }

    static let supportedExtensions: Set<String> = ["epub", "pdf", "txt"]

    /// 一本书导好之后的元信息。@Model 对象不能跨线程传，所以后台线程只产出这个纯数据，
    /// 由主线程照它建 Book 入库
    struct BookDraft: Sendable {
        let bookID: String
        let title: String
        let author: String
        let ext: String
        let totalUnits: Int
    }

    /// 导一本书：拷进沙盒 + 解包 + 读元信息 + 存封面。**重活都在这儿，调用方要放后台线程**
    static func prepare(from source: URL) throws -> BookDraft {
        Paths.ensure()
        let ext = source.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else { throw ImportError.unsupported(ext) }

        let bookID = UUID().uuidString
        let dest = Paths.books.appendingPathComponent("\(bookID).\(ext)")
        try FileManager.default.copyItem(at: source, to: dest)

        let fallbackTitle = source.deletingPathExtension().lastPathComponent

        do {
            let coverDest = Paths.covers.appendingPathComponent("\(bookID).png")
            switch ext {
            case "txt":
                // TXT 就地转成 EPUB 结构，后面全按 EPUB 那套渲染，
                // 划线/朗读/搜索/剩余时长全都白拿，不用为 TXT 单独写一个阅读器
                let cache = Paths.epubCache.appendingPathComponent(bookID)
                let chapters = try TextBook.build(from: dest, into: cache, title: fallbackTitle)
                return BookDraft(bookID: bookID, title: fallbackTitle, author: "",
                                 ext: ext, totalUnits: chapters)
            case "epub":
                let epub = try Epub.open(fileURL: dest,
                                         cacheDir: Paths.epubCache.appendingPathComponent(bookID))
                let untitled = NSLocalizedString("Untitled", comment: "")
                saveCover(from: epub.coverURL, to: coverDest)
                return BookDraft(bookID: bookID,
                                 title: epub.title == untitled ? fallbackTitle : epub.title,
                                 author: epub.author,
                                 ext: ext,
                                 totalUnits: epub.chapters.count)
            default:
                let doc = PDFDocument(url: dest)
                let meta = doc?.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String
                let author = doc?.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String
                if let page = doc?.page(at: 0) {
                    let img = page.thumbnail(of: CGSize(width: 320, height: 460), for: .cropBox)
                    try? img.pngData()?.write(to: coverDest, options: .atomic)
                }
                return BookDraft(bookID: bookID,
                                 title: (meta?.isEmpty == false ? meta! : fallbackTitle),
                                 author: author ?? "",
                                 ext: ext,
                                 totalUnits: doc?.pageCount ?? 1)
            }
        } catch {
            // 导入失败别留垃圾文件
            try? FileManager.default.removeItem(at: dest)
            try? FileManager.default.removeItem(at: Paths.epubCache.appendingPathComponent(bookID))
            throw error
        }
    }

    /// 扫 Documents 根目录：电脑用「访达 - 文件共享」拖进来的书会落在这儿。
    /// 其他 App 交来的 URL 由 onOpenURL 直接处理，避免丢失安全作用域权限。
    /// **重活，调用方要放后台线程**
    static func scanInbox() -> (added: [BookDraft], failures: [String]) {
        Paths.ensure()
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: Paths.documents,
                                                  includingPropertiesForKeys: nil)) ?? []
        var added: [BookDraft] = []
        var failures: [String] = []
        for url in items {
            let ext = url.pathExtension.lowercased()
            guard supportedExtensions.contains(ext) else { continue }
            do {
                added.append(try prepare(from: url))
                try? fm.removeItem(at: url)
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return (added, failures)
    }

    /// 系统有时把「打开方式」交来的文件暂存在 Documents/Inbox；复制成功后只清理这种
    /// App 自己的暂存文件，绝不删除 iCloud Drive 或第三方文件提供器里的原件。
    static func removeStagedSource(_ source: URL) {
        let url = source.standardizedFileURL
        let documents = Paths.documents.standardizedFileURL
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true).path + "/"
        let isDirectChild = url.deletingLastPathComponent() == documents
        guard isDirectChild || url.path.hasPrefix(inbox) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 封面直接拷原图（后缀统一 .png，UIImage 按内容解码，不看后缀）
    /// ponytail: 不缩图。封面就几十 KB，等真有几 MB 的封面拖慢书架再说。
    private static func saveCover(from source: URL?, to dest: URL) {
        guard let source else { return }
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.copyItem(at: source, to: dest)
    }
}
