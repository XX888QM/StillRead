import Foundation
import PDFKit
import AppKit
import CoreText

@main
struct PDFTextSearchCheck {
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stillread-pdf-search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let textPDF = directory.appendingPathComponent("text.pdf")
        try makePDF(text: "Apple reader Apple", at: textPDF)
        let oneCharacter = await PDFTextSearch.find("A", in: textPDF)
        assert(oneCharacter.isAvailable, "可打开的 PDF 不该报损坏")
        assert(oneCharacter.hasSearchableText && oneCharacter.hits.count == 1, "单字应能搜索")
        assert(oneCharacter.hits[0].page == 0, "命中页码不正确")

        let manyMatches = directory.appendingPathComponent("many.pdf")
        try makePDF(text: "needle", at: manyMatches, pages: 101)
        let capped = await PDFTextSearch.find("needle", in: manyMatches)
        assert(capped.hits.count == 100 && capped.isTruncated,
               "第 101 个命中时应保留前 100 页并提示结果已截断")

        let imagePDF = directory.appendingPathComponent("image.pdf")
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                      bitsPerPixel: 0)!
        let image = NSImage(size: NSSize(width: 40, height: 40))
        image.addRepresentation(bitmap)
        guard let page = PDFPage(image: image) else { fatalError("无法创建图片 PDF") }
        let imageDocument = PDFDocument()
        imageDocument.insert(page, at: 0)
        guard imageDocument.write(to: imagePDF) else { fatalError("无法写入图片 PDF") }
        let noText = await PDFTextSearch.find("a", in: imagePDF)
        assert(noText.isAvailable && !noText.hasSearchableText && noText.hits.isEmpty,
               "图片 PDF 应提示没有可搜索文字")

        let unavailable = await PDFTextSearch.find("a", in: directory.appendingPathComponent("missing.pdf"))
        assert(!unavailable.isAvailable, "无法打开的文件不能被误报为扫描 PDF")

        let wrappedPDF = directory.appendingPathComponent("wrapped.pdf")
        try makePDF(lines: ["山里面住着一群人，他们每", "天都要上山砍柴。", "The quick fox jumps over", "the lazy dog."],
                    at: wrappedPDF, fontName: "PingFang SC")
        let wrappedChinese = await PDFTextSearch.find("每天都要上山", in: wrappedPDF)
        assert(wrappedChinese.hits.count == 1 && wrappedChinese.hits[0].snippet.contains("他们每天都要上山"),
               "中文跨行的词应能搜到")
        let wrappedEnglish = await PDFTextSearch.find("over the lazy", in: wrappedPDF)
        assert(wrappedEnglish.hits.count == 1, "英文跨行的短语应能搜到")
        let gluedEnglish = await PDFTextSearch.find("overthe", in: wrappedPDF)
        assert(gluedEnglish.hasSearchableText && gluedEnglish.hits.isEmpty, "英文不该把两行首尾拼成一个词")

        let mixedPDF = directory.appendingPathComponent("mixed.pdf")
        try makePDF(lines: ["Every", "day 读", "书", "你好，", "世界", "第", "1章", "版本 1.", "2"], at: mixedPDF, fontName: "PingFang SC")
        for query in ["Every day 读书", "你好，世界", "第1章", "版本 1.2"] {
            let mixed = await PDFTextSearch.find(query, in: mixedPDF)
            assert(mixed.hits.count == 1 && mixed.hits[0].snippet.contains(query))
        }
        guard let version = try BookFileIdentity(mixedPDF), let opened = PDFDocument(url: mixedPDF) else {
            fatalError("缺少测试 PDF")
        }
        assert(PDFProgressAction(document: nil, version: nil, url: mixedPDF, page: 0, total: 1) == .skip,
               "首次打开失败或加载中应能直接返回")
        assert(PDFProgressAction(document: opened, version: version, url: mixedPDF, page: 0, total: 1) == .save)
        assert(PDFProgressAction(document: opened, version: version, url: mixedPDF, page: 1, total: 1) == .confirmExit)
        try Data(contentsOf: textPDF).write(to: mixedPDF, options: .atomic)
        assert(PDFProgressAction(document: opened, version: version, url: mixedPDF, page: 0, total: 1) == .confirmExit,
               "返回时才发现同页数 PDF 已被替换，不能覆盖进度或静默退出")
        assert(PDFProgressAction(document: nil, version: version, url: mixedPDF, page: 0, total: 1) == .confirmExit,
               "阅读时已经发现文件失效，返回时仍需确认")
        try FileManager.default.removeItem(at: mixedPDF)
        assert(PDFProgressAction(document: opened, version: version, url: mixedPDF, page: 0, total: 1) == .confirmExit,
               "返回时才发现文件已被删除，不能写入进度")
        try Data(contentsOf: manyMatches).write(to: mixedPDF, options: .atomic)
        let replaced = await PDFTextSearch.find("needle", in: mixedPDF, matching: version)
        assert(!replaced.isAvailable && replaced.hits.isEmpty)

        let lastPagePDF = directory.appendingPathComponent("last-page.pdf")
        try makePDF(lines: ["filler"], at: lastPagePDF, pages: 250, lastPageLines: ["needle"])
        let lastPage = await PDFTextSearch.find("needle", in: lastPagePDF)
        assert(lastPage.hits.map(\.page) == [249] && !lastPage.isTruncated, "分段读取后页码应仍是整本书里的页码")

        let lockedPDF = directory.appendingPathComponent("locked.pdf")
        guard let source = PDFDocument(url: textPDF),
              source.write(to: lockedPDF, withOptions: [.userPasswordOption: "secret", .ownerPasswordOption: "owner"]) else {
            fatalError("无法写入加密 PDF")
        }
        let locked = await PDFTextSearch.find("Apple", in: lockedPDF)
        assert(locked.isAvailable && locked.isLocked && locked.hits.isEmpty, "加密 PDF 应报已锁定而不是扫描版")
        assert(!oneCharacter.isLocked && !noText.isLocked, "未加密的 PDF 不该报已锁定")
        assert(PDFDocument(url: lockedPDF)?.readerPage(at: 0) == nil)
        assert(PDFDocument().readerPage(at: 0) == nil)
        assert(source.readerPage(at: -1) == nil && source.readerPage(at: source.pageCount) == nil)
        let root = PDFOutline()
        source.outlineRoot = root
        var parent = root
        for level in 1...6 {
            let node = PDFOutline()
            parent.insertChild(node, at: 0)
            node.label = "Chapter \(level)"
            node.destination = PDFDestination(page: source.readerPage(at: 0)!, at: .zero)
            parent = node
        }
        let outline = source.readerOutline
        assert(outline.count == 6 && outline.last?.title.hasSuffix("Chapter 6") == true)
        assert(outline.allSatisfy { $0.page == 0 })
        print("✅ 全部通过：PDF 单字搜索 / 100 页结果截断 / 文字层识别 / 损坏文件区分 / 跨行匹配 / 分段页码 / 加密识别")
    }

    private static func makePDF(text: String, at url: URL, pages: Int = 1) throws {
        try makePDF(lines: [text], at: url, pages: pages)
    }

    private static func makePDF(lines: [String], at url: URL, pages: Int = 1,
                                lastPageLines: [String]? = nil, fontName: String = "Helvetica") throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let font = CTFontCreateWithName(fontName as CFString, 18, nil)
        for page in 0..<pages {
            context.beginPDFPage(nil)
            var y: CGFloat = 500
            for line in (page == pages - 1 ? lastPageLines : nil) ?? lines {
                let attributed = NSAttributedString(string: line, attributes: [
                    kCTFontAttributeName as NSAttributedString.Key: font,
                    kCTForegroundColorAttributeName as NSAttributedString.Key: NSColor.black.cgColor
                ])
                context.textPosition = CGPoint(x: 40, y: y)
                CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
                y -= 24
            }
            context.endPDFPage()
        }
        context.closePDF()
    }
}
