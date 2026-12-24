import Foundation
import PDFKit
import UIKit
import UniformTypeIdentifiers

/// 导书：拷进沙盒 -> 读书名作者 -> 存封面
enum ImportService {

    enum ImportError: LocalizedError {
        case unsupported(String)
        case unreadablePDF

        var errorDescription: String? {
            switch self {
            case .unsupported(let ext):
                return String(format: NSLocalizedString(
                    ".%@ isn't supported yet — only EPUB, PDF, and TXT for now.", comment: ""), ext)
            case .unreadablePDF:
                return NSLocalizedString("Can't Open This PDF", comment: "")
            }
        }
    }

    static let supportedExtensions: Set<String> = ["epub", "pdf", "txt"]
    private static let stagingRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("StillRead Import Choices", isDirectory: true)
    private static let duplicateStaging = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private static let inboxStateQueue = DispatchQueue(label: "com.yunxin.stillread.inbox-state")
    private static let handledInboxKey = "stillread.handled-inbox-fingerprints"

    /// Only UUID-named folders from prior app processes are eligible for cleanup.
    static func cleanupOldImportSnapshots() {
        guard let sessions = try? FileManager.default.contentsOfDirectory(at: stagingRoot, includingPropertiesForKeys: nil) else { return }
        for session in sessions where session != duplicateStaging && UUID(uuidString: session.lastPathComponent) != nil {
            try? FileManager.default.removeItem(at: session)
        }
    }

    /// 一本书导好之后的元信息。@Model 对象不能跨线程传，所以后台线程只产出这个纯数据，
    /// 由主线程照它建 Book 入库
    struct BookDraft: Sendable {
        let bookID: String
        let title: String
        let author: String
        let ext: String
        let totalUnits: Int
        var textLayout = 0
    }

    /// SwiftData 入库失败时，撤销本次 prepare() 留下的 App 私有副本。
    /// 只接收本服务刚生成的 draft，绝不根据外部文件名删除任何用户文件。
    static func discardPrepared(_ draft: BookDraft) {
        guard supportedExtensions.contains(draft.ext) else { return }
        let fm = FileManager.default
        let book = Paths.books.appendingPathComponent("\(draft.bookID).\(draft.ext)")
        let cache = Paths.epubCache.appendingPathComponent(draft.bookID)
        let cover = Paths.covers.appendingPathComponent("\(draft.bookID).png")
        try? fm.removeItem(at: book)
        try? fm.removeItem(at: cache)
        try? fm.removeItem(at: cover)
    }

    /// 需要用户决定是否保留两份同内容书籍时，先放在 App 自己的临时目录，绝不碰原文件。
    static func stageDuplicate(from source: URL) throws -> (url: URL, digest: String) {
        let staging = duplicateStaging
        let folder = staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(source.lastPathComponent)
        do {
            return (destination, try ContentFingerprint.copySnapshot(of: source, to: destination))
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    static func discardStagedDuplicate(_ url: URL) {
        let folder = url.standardizedFileURL.deletingLastPathComponent()
        guard folder.deletingLastPathComponent() == duplicateStaging.standardizedFileURL,
              UUID(uuidString: folder.lastPathComponent) != nil else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// 导一本书：拷进沙盒 + 解包 + 读元信息 + 存封面。**重活都在这儿，调用方要放后台线程**
    static func prepare(from source: URL) throws -> BookDraft {
        Paths.ensure()
        let sourceExt = source.pathExtension.lowercased()
        let ext = !supportedExtensions.contains(sourceExt) &&
            UTType(filenameExtension: sourceExt)?.conforms(to: .plainText) == true ? "txt" : sourceExt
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
                let chapters = try TextBook.build(from: dest, into: cache, title: fallbackTitle, layout: Book.textLayouts.upperBound)
                return BookDraft(bookID: bookID, title: fallbackTitle, author: "",
                                 ext: ext, totalUnits: chapters, textLayout: Book.textLayouts.upperBound)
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
                guard let doc = PDFDocument(url: dest) else { throw ImportError.unreadablePDF }
                let meta = doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String
                let author = doc.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String
                if let page = doc.page(at: 0) {
                    let img = page.thumbnail(of: CGSize(width: 320, height: 460), for: .cropBox)
                    try? img.pngData()?.write(to: coverDest, options: .atomic)
                }
                return BookDraft(bookID: bookID,
                                 title: (meta?.isEmpty == false ? meta! : fallbackTitle),
                                 author: author ?? "",
                                 ext: ext,
                                 totalUnits: max(doc.pageCount, 1))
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
    private static var scannedInbox: [String: String] = [:]

    static func inboxURLs() -> [URL] {
        Paths.ensure()
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: Paths.documents,
                                                  includingPropertiesForKeys: nil)) ?? []
        let handled = inboxStateQueue.sync { UserDefaults.standard.dictionary(forKey: handledInboxKey) as? [String: [String: String]] ?? [:] }
        return items.filter { url in
            guard supportedExtensions.contains(url.pathExtension.lowercased()) else { return false }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let stamp = "\(values?.fileSize ?? -1)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
            guard inboxStateQueue.sync(execute: { scannedInbox.updateValue(stamp, forKey: url.lastPathComponent) != stamp }) else { return false }
            guard let digest = handled[url.lastPathComponent]?["digest"] else { return true }
            return (try? ContentFingerprint.digest(of: url)) != digest
        }
    }

    /// Finder 和 Inbox 文件可能在导入时被替换；永远不自动删除用户可见的原文件。
    /// 记住已处理的内容，避免 Finder 文件每次启动都重复导入；内容改变后会再次处理。
    static func markStagedSourceHandled(_ source: URL, matching digest: String, bookID: String) {
        ContentFingerprint.removeFile(source, ifDirectChildOf: Paths.documents.appendingPathComponent("Inbox", isDirectory: true),
                                      matching: digest)
        recordHandled(source, matching: digest, bookID: bookID)
    }

    static func markStagedSourceFailed(_ source: URL, matching digest: String, error: Error) {
        switch error {
        case is ImportError, is Epub.EpubError, Zip.ZipError.notZip, Zip.ZipError.corrupt:
            recordHandled(source, matching: digest, bookID: "")
        default:
            break
        }
    }

    private static func recordHandled(_ source: URL, matching digest: String, bookID: String) {
        let url = source.standardizedFileURL
        let documents = Paths.documents.standardizedFileURL
        guard url.deletingLastPathComponent() == documents else { return }
        inboxStateQueue.sync {
            var handled = UserDefaults.standard.dictionary(forKey: handledInboxKey) as? [String: [String: String]] ?? [:]
            handled[url.lastPathComponent] = ["digest": digest, "bookID": bookID]
            UserDefaults.standard.set(handled, forKey: handledInboxKey)
        }
    }

    /// 封面直接拷原图（后缀统一 .png，UIImage 按内容解码，不看后缀）
    /// ponytail: 不缩图。封面就几十 KB，等真有几 MB 的封面拖慢书架再说。
    private static func saveCover(from source: URL?, to dest: URL) {
        guard let source else { return }
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.copyItem(at: source, to: dest)
    }
}
