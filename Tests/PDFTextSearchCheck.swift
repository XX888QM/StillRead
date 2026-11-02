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
        print("✅ 全部通过：PDF 单字搜索 / 100 页结果截断 / 文字层识别 / 损坏文件区分")
    }

    private static func makePDF(text: String, at url: URL, pages: Int = 1) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let font = CTFontCreateWithName("Helvetica" as CFString, 18, nil)
        let attributed = NSAttributedString(string: text, attributes: [
            kCTFontAttributeName as NSAttributedString.Key: font,
            kCTForegroundColorAttributeName as NSAttributedString.Key: NSColor.black.cgColor
        ])
        for _ in 0..<pages {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 40, y: 500)
            CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
            context.endPDFPage()
        }
        context.closePDF()
    }
}
