import Foundation

/// 把一个 .txt 转成 EPUB 那套目录结构（container.xml + content.opf + 分好段的 xhtml），
/// 转完之后 Epub.open 能直接打开它，划线/朗读/搜索/剩余时长全都白拿。
/// ponytail: 不做智能章节识别（"第一章"这种标题匹配），按字数硬切。
/// 真有人抱怨章节切得难看，再加个正则识别常见章节标题的分支
enum TextBook {
    /// 一章大约多少字符：太小则目录冗长，太大则单页 WebView 渲染卡
    private static let charsPerChapter = 6000

    /// 返回切出来的章数
    @discardableResult
    static func build(from txtURL: URL, into cacheDir: URL, title: String) throws -> Int {
        let text = try readText(txtURL)
        let paragraphs = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let fm = FileManager.default
        try? fm.removeItem(at: cacheDir)
        try fm.createDirectory(at: cacheDir.appendingPathComponent("META-INF"),
                               withIntermediateDirectories: true)
        try fm.createDirectory(at: cacheDir.appendingPathComponent("Text"),
                               withIntermediateDirectories: true)

        // 按字数把段落攒成章
        var chapters: [[String]] = []
        var current: [String] = []
        var count = 0
        for p in paragraphs {
            current.append(p)
            count += p.count
            if count >= charsPerChapter {
                chapters.append(current)
                current = []
                count = 0
            }
        }
        if !current.isEmpty { chapters.append(current) }
        if chapters.isEmpty { chapters = [[title]] }

        for (i, paras) in chapters.enumerated() {
            let body = paras.map { "<p>\(escape($0))</p>" }.joined(separator: "\n")
            let heading = chapters.count > 1
                ? "<h1>\(escape(title)) (\(i + 1)/\(chapters.count))</h1>\n"
                : "<h1>\(escape(title))</h1>\n"
            let xhtml = """
            <?xml version="1.0" encoding="utf-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml"><head><title>\(escape(title))</title></head>
            <body>
            \(heading)\(body)
            </body></html>
            """
            try Data(xhtml.utf8).write(to: cacheDir.appendingPathComponent("Text/ch\(i).xhtml"))
        }

        let manifest = chapters.indices
            .map { "<item id=\"c\($0)\" href=\"Text/ch\($0).xhtml\" media-type=\"application/xhtml+xml\"/>" }
            .joined(separator: "\n")
        let spine = chapters.indices.map { "<itemref idref=\"c\($0)\"/>" }.joined(separator: "\n")
        let opf = """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        <dc:identifier id="id">\(UUID().uuidString)</dc:identifier>
        <dc:title>\(escape(title))</dc:title>
        </metadata>
        <manifest>
        \(manifest)
        </manifest>
        <spine>
        \(spine)
        </spine>
        </package>
        """
        try Data(opf.utf8).write(to: cacheDir.appendingPathComponent("content.opf"))

        let container = """
        <?xml version="1.0"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
        <rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>
        """
        try Data(container.utf8).write(to: cacheDir.appendingPathComponent("META-INF/container.xml"))
        // Epub.open 靠这个标记文件判断"已经解包过"，写上它就不会再去当 zip 解一遍
        fm.createFile(atPath: cacheDir.appendingPathComponent(".ok").path, contents: nil)
        return chapters.count
    }

    /// 中文 TXT 十有八九是 GBK/GB18030，UTF-8 读不出来就退回去试
    private static func readText(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        if let s = String(data: data, encoding: .utf8) { return s }
        let gbk = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let s = String(data: data, encoding: gbk) { return s }
        if let s = String(data: data, encoding: .isoLatin1) { return s }
        return String(decoding: data, as: UTF8.self)
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }
}
