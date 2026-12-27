import Foundation
import PDFKit
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import UniformTypeIdentifiers

/// 导书：拷进沙盒 -> 读书名作者 -> 存封面
enum ImportService {

    enum ImportError: LocalizedError {
        case unsupported(String)
        case unreadablePDF
        case lockedPDF

        var errorDescription: String? {
            switch self {
            case .unsupported(let ext):
                return String(format: NSLocalizedString(
                    ".%@ isn't supported yet — only EPUB, PDF, and TXT for now.", comment: ""), ext)
            case .unreadablePDF:
                return NSLocalizedString("Can't Open This PDF", comment: "")
            case .lockedPDF:
                return String(localized: "Unlock this PDF before importing it.")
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
        let transaction: URL
        let bookID: String
        let title: String
        let author: String
        let ext: String
        let totalUnits: Int
        var textLayout = 0
        var sourceDigest: String?
    }

    /// SwiftData 入库失败时，撤销本次 prepare() 留下的 App 私有副本。
    /// 只接收本服务刚生成的 draft，绝不根据外部文件名删除任何用户文件。
    static func discardPrepared(_ draft: BookDraft) {
        try? RestoreRecovery.app.rollback(draft.transaction)
    }

    static func finishPrepared(_ draft: BookDraft) {
        try? FileManager.default.removeItem(at: draft.transaction)
    }

    struct PendingImport: Sendable {
        let url: URL
        let source: StagedSource?
        let snapshot: Task<(url: URL, digest: String), Error>
    }

    /// 需要用户决定是否保留两份同内容书籍时，先放在 App 自己的临时目录，绝不碰原文件。
    static func receive(_ url: URL, active: inout Set<StagedSource>, captureImmediately: Bool) -> PendingImport? {
        let needsScope = url.startAccessingSecurityScopedResource()
        let source = StagedSource(url)
        if let source, !active.insert(source).inserted {
            if needsScope { url.stopAccessingSecurityScopedResource() }
            return nil
        }
        let folder = duplicateStaging.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = folder.appendingPathComponent(url.lastPathComponent)
        @Sendable func capture() throws -> ContentFingerprint.Input? {
            let input = try ContentFingerprint.Input(url, matching: source?.version)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try input.clone(to: destination) ? nil : input
        }
        let captured = captureImmediately ? Result(catching: capture) : nil
        let snapshot = Task.detached(priority: .userInitiated) { () throws -> (url: URL, digest: String) in
            defer { if needsScope { url.stopAccessingSecurityScopedResource() } }
            do {
                if let input = try (captured ?? Result(catching: capture)).get() {
                    return (destination, try ContentFingerprint.copySnapshot(of: input, to: destination))
                }
                return (destination, try ContentFingerprint.digest(of: destination))
            } catch {
                try? FileManager.default.removeItem(at: folder)
                if let source { markStagedSourceFailed(source, matching: nil, error: error) }
                throw error
            }
        }
        return PendingImport(url: url, source: source, snapshot: snapshot)
    }

    static func discardStagedDuplicate(_ url: URL) {
        let folder = url.standardizedFileURL.deletingLastPathComponent()
        guard folder.deletingLastPathComponent() == duplicateStaging.standardizedFileURL,
              UUID(uuidString: folder.lastPathComponent) != nil else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// 导一本书：拷进沙盒 + 解包 + 读元信息 + 存封面。**重活都在这儿，调用方要放后台线程**
    static func prepare(from source: URL, digest: String, stagedSource: StagedSource? = nil) throws -> BookDraft {
        Paths.ensure()
        let sourceExt = source.pathExtension.lowercased()
        let ext = !supportedExtensions.contains(sourceExt) &&
            UTType(filenameExtension: sourceExt)?.conforms(to: .plainText) == true ? "txt" : sourceExt
        guard supportedExtensions.contains(ext) else { throw ImportError.unsupported(ext) }
        guard try BookFileIdentity(source) != nil else { throw CocoaError(.fileReadUnknown) }

        let bookID = UUID().uuidString
        let dest = Paths.books.appendingPathComponent("\(bookID).\(ext)")
        let recovery = RestoreRecovery.app
        let transaction = try recovery.begin()
        let fallbackTitle = source.deletingPathExtension().lastPathComponent

        do {
            let temporary = transaction.appendingPathComponent(".restore-book")
            let coverDest = transaction.appendingPathComponent(".restore-cover")
            let fm = FileManager.default
            try fm.copyItem(at: source, to: temporary)
            try recovery.record(transaction, bookID: bookID, ext: ext, cover: false, temporary: temporary)
            try fm.moveItem(at: temporary, to: dest)
            let draft: BookDraft
            switch ext {
            case "txt":
                // TXT 就地转成 EPUB 结构，后面全按 EPUB 那套渲染，
                // 划线/朗读/搜索/剩余时长全都白拿，不用为 TXT 单独写一个阅读器
                let cache = Paths.epubCache.appendingPathComponent(bookID)
                let epub = try Epub.open(fileURL: dest, cacheDir: cache, title: fallbackTitle,
                                         textLayout: Book.textLayouts.upperBound, expectedDigest: digest)
                draft = BookDraft(transaction: transaction, bookID: bookID, title: fallbackTitle, author: "",
                                  ext: ext, totalUnits: epub.chapters.count, textLayout: Book.textLayouts.upperBound,
                                  sourceDigest: digest)
            case "epub":
                let epub = try Epub.open(fileURL: dest,
                                         cacheDir: Paths.epubCache.appendingPathComponent(bookID), expectedDigest: digest)
                let untitled = NSLocalizedString("Untitled", comment: "")
                saveCover(from: epub.coverURL, to: coverDest)
                draft = BookDraft(transaction: transaction, bookID: bookID,
                                  title: epub.title == untitled ? fallbackTitle : epub.title,
                                  author: epub.author, ext: ext, totalUnits: epub.chapters.count, sourceDigest: digest)
            default:
                guard let doc = PDFDocument(url: dest) else { throw ImportError.unreadablePDF }
                guard !doc.isLocked else { throw ImportError.lockedPDF }
                guard doc.pageCount > 0, let page = doc.page(at: 0) else { throw ImportError.unreadablePDF }
                let meta = doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String
                let author = doc.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String
                let img = page.thumbnail(of: CGSize(width: 320, height: 460), for: .cropBox)
                #if canImport(UIKit)
                let data = img.pngData()
                #else
                let data = img.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:])
                #endif
                try? data?.write(to: coverDest, options: .atomic)
                draft = BookDraft(transaction: transaction, bookID: bookID,
                                  title: (meta?.isEmpty == false ? meta! : fallbackTitle),
                                  author: author ?? "", ext: ext, totalUnits: doc.pageCount)
            }
            if (try? BookFileIdentity(coverDest)) != nil, (try? BookFileIdentity(Paths.covers, directory: true)) != nil {
                try recovery.record(transaction, bookID: bookID, ext: ext, cover: true, temporary: coverDest)
                try fm.moveItem(at: coverDest, to: Paths.covers.appendingPathComponent("\(bookID).png"))
            }
            return draft
        } catch {
            // 导入失败别留垃圾文件
            try? recovery.rollback(transaction)
            if let stagedSource { markStagedSourceFailed(stagedSource, matching: digest, error: error) }
            throw error
        }
    }

    /// 扫 Documents 根目录：电脑用「访达 - 文件共享」拖进来的书会落在这儿。
    /// 其他 App 交来的 URL 由 onOpenURL 直接处理，避免丢失安全作用域权限。
    /// **重活，调用方要放后台线程**
    static func inboxURLs() -> [URL] {
        Paths.ensure()
        return inboxStateQueue.sync {
            guard let items = try? FileManager.default.contentsOfDirectory(at: Paths.documents,
                                                                           includingPropertiesForKeys: nil) else { return [] }
            let files = items.filter { supportedExtensions.contains($0.pathExtension.lowercased()) }
            let previous = UserDefaults.standard.dictionary(forKey: handledInboxKey) as? [String: [String: String]] ?? [:]
            var handled = previous
            let pending = ContentFingerprint.pendingFiles(files, handled: &handled)
            if handled != previous { UserDefaults.standard.set(handled, forKey: handledInboxKey) }
            return pending
        }
    }

    struct StagedSource: Hashable, Sendable {
        let url: URL
        let version: String

        init?(_ url: URL) {
            guard let version = ContentFingerprint.transferVersion(of: url) else { return nil }
            self.url = url.standardizedFileURL
            self.version = version
        }
    }

    /// Finder 和 Inbox 文件可能在导入时被替换；永远不自动删除用户可见的原文件。
    /// 记住已处理的内容，避免 Finder 文件每次启动都重复导入；内容改变后会再次处理。
    static func markStagedSourceHandled(_ source: StagedSource, matching digest: String, bookID: String) {
        ContentFingerprint.removeFile(source.url, ifDirectChildOf: Paths.documents.appendingPathComponent("Inbox", isDirectory: true),
                                      version: source.version, matching: digest)
        recordHandled(source, matching: digest, bookID: bookID)
    }

    static func markStagedSourceFailed(_ source: StagedSource, matching digest: String?, error: Error) {
        guard digest != nil || (error as? CocoaError)?.code == .fileReadTooLarge else { return }
        switch error {
        case is ImportError, Epub.EpubError.noContainer, Epub.EpubError.noSpine, Epub.EpubError.drmProtected,
             Epub.EpubError.invalidPackage, Zip.ZipError.notZip, Zip.ZipError.corrupt,
             CocoaError.fileReadCorruptFile, CocoaError.fileReadTooLarge:
            recordHandled(source, matching: digest, bookID: "")
        default:
            break
        }
    }

    private static func recordHandled(_ source: StagedSource, matching digest: String?, bookID: String) {
        let url = source.url.standardizedFileURL
        let documents = Paths.documents.standardizedFileURL
        guard url.deletingLastPathComponent().path == documents.path else { return }
        inboxStateQueue.sync {
            guard let current = ContentFingerprint.transferVersion(of: url),
                  ContentFingerprint.sameTransfer(at: url, version: source.version, digest: digest, current: current) else { return }
            var handled = UserDefaults.standard.dictionary(forKey: handledInboxKey) as? [String: [String: String]] ?? [:]
            handled[url.lastPathComponent] = ["bookID": bookID, "version": current]
            handled[url.lastPathComponent]?["digest"] = digest
            UserDefaults.standard.set(handled, forKey: handledInboxKey)
        }
    }

    /// 封面直接拷原图（后缀统一 .png，UIImage 按内容解码，不看后缀）
    /// ponytail: 不缩图。封面就几十 KB，等真有几 MB 的封面拖慢书架再说。
    private static func saveCover(from source: URL?, to dest: URL) {
        guard let source, (try? BookFileIdentity(source)) != nil else { return }
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.copyItem(at: source, to: dest)
    }
}
