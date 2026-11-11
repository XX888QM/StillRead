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
        // 上面写出的章节本来就是 UTF-8 且带声明，告诉 Epub.open 不用再转码
        fm.createFile(atPath: cacheDir.appendingPathComponent(Epub.utf8Marker).path, contents: nil)
        return chapters.count
    }

    private static func readText(_ url: URL) throws -> String {
        TextEncoding.decode(try Data(contentsOf: url))
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }
}

/// 按字节判断文本的真实编码。TXT 和 EPUB 章节共用这一套，免得两边口径不一。
enum TextEncoding {
    static let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))

    /// 顺序：UTF-16 BOM → 严格 UTF-8 → 基本是 UTF-8 → 文件自己声明的编码 → GB18030 → Latin-1。
    /// 先信字节、后信声明：中文书里「声明 gb2312、实际存 UTF-8」很常见
    static func decode(_ data: Data, declared: String? = nil) -> String {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]),
           let s = String(data: data, encoding: .utf16) { return s }
        if let s = String(data: data, encoding: .utf8) { return s }
        // 整体是 UTF-8、只夹着零星坏字节（下载截断、拼接）时，严格 UTF-8 会整篇拒掉，
        // 再交给 GB18030 就全成乱码。看非 ASCII 字符里坏的占比：真 GBK 文本几乎每个汉字都坏
        let lossy = String(decoding: data, as: UTF8.self)
        var bad = 0, nonASCII = 0
        for scalar in lossy.unicodeScalars where !scalar.isASCII {
            nonASCII += 1
            if scalar == "\u{FFFD}" { bad += 1 }
        }
        if nonASCII > 0, bad * 100 < nonASCII { return lossy }
        if let declared {
            let cf = CFStringConvertIANACharSetNameToEncoding(declared as CFString)
            if cf != kCFStringEncodingInvalidId,
               let s = String(data: data, encoding: String.Encoding(
                   rawValue: CFStringConvertEncodingToNSStringEncoding(cf))) { return s }
        }
        if let s = String(data: data, encoding: gb18030) { return s }
        return String(data: data, encoding: .isoLatin1) ?? lossy
    }

    /// 文件开头声明的编码：<?xml encoding="..."?> 或 <meta ... charset=...>
    static func declaredCharset(in data: Data) -> String? {
        let head = String(decoding: data.prefix(2048), as: UTF8.self)
        guard let r = head.range(of: #"(encoding|charset)\s*=\s*["']?[A-Za-z0-9_.:-]+"#,
                                 options: [.regularExpression, .caseInsensitive]) else { return nil }
        return head[r].split(whereSeparator: { "=\"' ".contains($0) }).last.map(String.init)
    }

    /// 把 HTML/XHTML 的编码声明统一改成 utf-8（XML 声明 + 一个 meta charset）
    static func declaringUTF8(_ html: String) -> String {
        var s = html.replacingOccurrences(of: #"<\?xml[^>]*\?>"#,
                                          with: #"<?xml version="1.0" encoding="utf-8"?>"#,
                                          options: .regularExpression)
        s = s.replacingOccurrences(of: #"<meta\s[^>]*charset\s*=[^>]*>"#, with: "",
                                   options: [.regularExpression, .caseInsensitive])
        let meta = #"<meta charset="utf-8"/>"#
        // 插在 <head> 后面；没有 head 就插在 <html> 后面，绝不放到 DOCTYPE 前面（会进怪异模式）
        if let tag = s.range(of: #"<head\b[^>]*>"#, options: [.regularExpression, .caseInsensitive])
            ?? s.range(of: #"<html\b[^>]*>"#, options: [.regularExpression, .caseInsensitive]) {
            s.insert(contentsOf: meta, at: tag.upperBound)
        } else {
            s = meta + s
        }
        return s
    }
}
