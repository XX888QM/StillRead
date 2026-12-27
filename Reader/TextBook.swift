import Foundation

/// 把一个 .txt 转成 EPUB 那套目录结构（container.xml + content.opf + 分好段的 xhtml），
/// 转完之后 Epub.open 能直接打开它，划线/朗读/搜索/剩余时长全都白拿。
/// ponytail: 不做智能章节识别（"第一章"这种标题匹配），按字数硬切。
/// 真有人抱怨章节切得难看，再加个正则识别常见章节标题的分支
enum TextBook {
    /// 一章大约多少字符：太小则目录冗长，太大则单页 WebView 渲染卡
    private static let charsPerChapter = 6000

    private static let charsPerHeadedChapter = 20000
    private static let maxTitleBytes = 4_096

    /// 返回切出来的章数
    @discardableResult
    static func build(from txtURL: URL, into cacheDir: URL, title: String, layout: Int = 0) throws -> Int {
        try Epub.open(fileURL: txtURL, cacheDir: cacheDir, title: title, textLayout: layout).chapters.count
    }

    static func render(from txtURL: URL, into cacheDir: URL, title: String, layout: Int) throws {
        guard title.utf8.count <= maxTitleBytes else { throw CocoaError(.fileReadCorruptFile) }
        let text = TextEncoding.decode(try Data(contentsOf: txtURL), legacy: layout < 2)
        let paragraphs = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let visible = CharacterSet.whitespacesAndNewlines.union(.controlCharacters).union(.illegalCharacters).inverted
        guard paragraphs.contains(where: { $0.rangeOfCharacter(from: visible) != nil }) else {
            throw Epub.EpubError.noSpine
        }

        let fm = FileManager.default
        try fm.createDirectory(at: cacheDir.appendingPathComponent("META-INF"),
                               withIntermediateDirectories: true)
        try fm.createDirectory(at: cacheDir.appendingPathComponent("Text"),
                               withIntermediateDirectories: true)

        let sections = layout >= 1 ? headedChapters(paragraphs, title: title) : nil
        let limit = sections == nil ? charsPerChapter : charsPerHeadedChapter
        let chapters = (sections ?? [(title, paragraphs)]).flatMap {
            chunks($0, limit: limit, layout: layout)
        }

        for (i, chapter) in chapters.enumerated() {
            var attributes = chapter.continuation ? " data-txt-continuation=\"1\"" : ""
            if i + 1 < chapters.count, chapters[i + 1].continuation {
                attributes += " data-txt-continues=\"1\""
            }
            let body = chapter.paragraphs.map { line in
                let speech = layout >= 2 ? splitParagraph(line, limit: 500) : [line]
                return "<p>" + speech.map(escape).joined(separator: "<br style=\"display:none\"/>") + "</p>"
            }.joined(separator: "\n")
            let xhtml = """
            <?xml version="1.0" encoding="utf-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml"><head><title>\(escape(title))</title></head>
            <body\(attributes)>
            <h1>\(escape(chapter.heading))</h1>
            \(body)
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
        // 上面写出的章节本来就是 UTF-8 且带声明，告诉 Epub.open 不用再转码
        try Data().write(to: cacheDir.appendingPathComponent(Epub.utf8Marker))
    }

    private typealias Chapter = (heading: String, paragraphs: [String])

    private struct Part {
        var heading: String
        var paragraphs: [String] = []
        var continuation = false
    }

    private static func chunks(_ chapter: Chapter, limit: Int, layout: Int) -> [Part] {
        // 按字数把段落攒成章
        var result = [Part(heading: chapter.heading)]
        var count = 0
        for paragraph in chapter.paragraphs {
            let lines = layout >= 2 ? splitParagraph(paragraph, limit: limit) : [paragraph]
            for (index, line) in lines.enumerated() {
                let size = line.count
                if index > 0 || count >= limit || (layout >= 2 && count > 0 && count + size > limit) {
                    result.append(Part(heading: chapter.heading, continuation: index > 0))
                    count = 0
                }
                result[result.count - 1].paragraphs.append(line)
                count += size
            }
        }
        if result.count > 1 {
            for i in result.indices {
                result[i].heading += " (\(i + 1)/\(result.count))"
            }
        }
        return result
    }

    private static func splitParagraph(_ line: String, limit: Int) -> [String] {
        if line.utf8.count <= limit { return [line] }
        var remaining = line[...]
        var parts: [String] = []
        while let cut = remaining.index(remaining.startIndex, offsetBy: limit, limitedBy: remaining.endIndex),
              cut < remaining.endIndex {
            let prefix = remaining[..<cut].suffix(limit / 2)
            let boundary = prefix.lastIndex { "。！？!?；;.".contains($0) } ?? prefix.lastIndex(where: \.isWhitespace)
            let end = boundary.map { remaining.index(after: $0) } ?? cut
            parts.append(String(remaining[..<end]))
            remaining = remaining[end...]
        }
        parts.append(String(remaining))
        return parts
    }

    private static func headedChapters(_ paragraphs: [String], title: String) -> [Chapter]? {
        var sections: [Chapter] = []
        var heading = title
        var body: [String] = []
        var found = 0
        for p in paragraphs {
            if isChapterHeading(p) {
                if found > 0, body.isEmpty, p == heading { continue }
                if found > 0 || !body.isEmpty { sections.append((heading, body)) }
                heading = p
                body = []
                found += 1
            } else {
                body.append(p)
            }
        }
        guard found >= 2 else { return nil }
        sections.append((heading, body))
        var merged: [Chapter] = []
        var i = 0
        while i < sections.count {
            var j = i
            while j < sections.count, sections[j].paragraphs.isEmpty { j += 1 }
            if j - i >= 3 {
                let lines = sections[i..<j].map(\.heading)
                if merged.isEmpty { merged.append((title, lines)) } else { merged[merged.count - 1].paragraphs += lines }
                i = j
            } else {
                merged.append(sections[i])
                i += 1
            }
        }
        return merged.count >= 2 ? merged : nil
    }

    static func isChapterHeading(_ line: String) -> Bool {
        guard line.utf8.count <= maxTitleBytes, line.count <= 40, let last = line.last, !"。，；、,;".contains(last),
              line.first?.isLowercase != true else { return false }
        return line.range(of: headingPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let headingPattern = "^(第\\s*[0-9０-９零〇一二两三四五六七八九十百千万]+\\s*([章回](?![合？?！!])|[卷节集部篇话](?=$|[\\s:：．.·—-]))"
        + "|(序章|序言|前言|楔子|引子|尾声|后记|终章|番外)(?=$|[\\s:：．.·—-])"
        + "|chapter\\s+[0-9a-z]+\\b|(part|book)\\s+([0-9]+|[ivxlc]+)\\b|(prologue|epilogue)$)"

    private static func escape(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter {
            $0 == "\t" || ($0.value >= 0x20 && $0.value != 0xFFFE && $0.value != 0xFFFF)
        }))
         .replacingOccurrences(of: "&", with: "&amp;")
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
    static func decode(_ data: Data, declared: String? = nil, legacy: Bool = false) -> String {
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
        if let s = detected(data, legacy: legacy) { return s }
        if let s = String(data: data, encoding: gb18030) { return s }
        return String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1) ?? lossy
    }

    private static func detected(_ data: Data, legacy: Bool) -> String? {
        var head = data.prefix(65_536)
        if head.count < data.count, let newline = head.lastIndex(of: 0x0A) { head = head.prefix(through: newline) }
        var high = 0, paired = 0, gbk = 0
        var i = head.startIndex
        while i < head.endIndex {
            guard head[i] >= 0x80 else { i += 1; continue }
            let trail = i + 1 < head.endIndex ? head[i + 1] : 0
            high += 1
            if trail >= 0x80 { paired += 1 }
            if (0x30...0x39).contains(trail)
                || (0xA1...0xF7).contains(head[i]) && (0xA1...0xFE).contains(trail) { gbk += 1 }
            i += 2
        }
        let ambiguous = high < 16 || gbk * 10 >= high * 9
        if legacy && ambiguous { return nil }
        let big5 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.big5.rawValue)))
        if ambiguous, let gbText = String(data: head, encoding: gb18030),
           let big5Text = String(data: head, encoding: big5) {
            func headings(_ text: String) -> Int {
                text.split(whereSeparator: \.isNewline).count {
                    TextBook.isChapterHeading($0.trimmingCharacters(in: .whitespaces))
                }
            }
            let gbHeadings = headings(gbText), big5Headings = headings(big5Text)
            if gbHeadings != big5Headings {
                return gbHeadings > big5Headings ? nil : String(data: data, encoding: big5)
            }
        }
        let candidates = ambiguous
            ? [big5, gb18030] : [gb18030, big5, .shiftJIS, .windowsCP1252]
        let found = NSString.stringEncoding(for: head, encodingOptions: [
            .suggestedEncodingsKey: candidates.map { NSNumber(value: $0.rawValue) },
            .useOnlySuggestedEncodingsKey: true,
            .allowLossyKey: false,
        ], convertedString: nil, usedLossyConversion: nil)
        guard found != 0, found != gb18030.rawValue,
              found != String.Encoding.windowsCP1252.rawValue || paired * 4 < high else { return nil }
        return String(data: data, encoding: String.Encoding(rawValue: found))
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
        var s = html.replacingOccurrences(of: #"^\x{FEFF}?\s*<\?xml\s[^>]*\?>"#,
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
