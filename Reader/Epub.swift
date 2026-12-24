import Foundation

/// 解开的 EPUB：章节按 spine 顺序，目录来自 nav.xhtml 或 toc.ncx
struct Epub {
    struct Chapter {
        let title: String
        let url: URL
        var mediaType = ""
    }

    let root: URL          // 解包目录
    let title: String
    let author: String
    let coverURL: URL?
    let chapters: [Chapter]

    enum EpubError: Error, LocalizedError {
        case noContainer
        case noSpine
        case drmProtected

        var errorDescription: String? {
            switch self {
            case .noContainer:
                return NSLocalizedString("This book is missing its EPUB index (container.xml).", comment: "")
            case .noSpine:
                return NSLocalizedString("This book has no readable chapters.", comment: "")
            case .drmProtected:
                return NSLocalizedString("This book is protected by DRM and can't be opened.", comment: "")
            }
        }
    }

    /// 打开一本书。cacheDir 里已经解过就直接用；缓存被系统清掉了就按格式重新生成。
    /// TXT 一定要走 TextBook 重转，拿 zip 解码器去解纯文本只会报"文件无效"，书就打不开了
    static func open(fileURL: URL, cacheDir: URL, title: String = "", textLayout: Int = 0) throws -> Epub {
        openLock.lock()
        defer { openLock.unlock() }
        let fm = FileManager.default
        let marker = cacheDir.appendingPathComponent(".ok")
        let isTXT = fileURL.pathExtension.lowercased() == "txt"
        // 老版本按错编码转出来的 TXT 缓存里已经是乱码了，没有新标记就重转一次
        if isTXT, !fm.fileExists(atPath: cacheDir.appendingPathComponent(utf8Marker).path) {
            try? fm.removeItem(at: marker)
        }
        if !fm.fileExists(atPath: marker.path) {
            try? fm.removeItem(at: cacheDir)
            if isTXT {
                let name = title.isEmpty ? fileURL.deletingPathExtension().lastPathComponent : title
                try TextBook.build(from: fileURL, into: cacheDir, title: name, layout: textLayout)
            } else {
                try Zip.extract(fileURL, to: cacheDir)
                fm.createFile(atPath: marker.path, contents: nil)
            }
        }
        let epub = try parse(root: cacheDir)
        normalizeEncoding(of: epub.chapters, in: cacheDir)
        return epub
    }

    private static let openLock = NSLock()

    /// 章节已统一成 UTF-8 的标记。老缓存没有它，下次打开会补转一次，已经乱码的书不用重新导入
    static let utf8Marker = ".utf8"

    /// 章节统一转成 UTF-8 并写明编码。.html 章节常常不写 charset，中文系统下 WebView
    /// 会默认按 GBK 读，UTF-8 正文就整页乱码；也有书声明 gb2312、实际存的是 UTF-8。
    /// 按字节判断真实编码再转，只转一次
    private static func normalizeEncoding(of chapters: [Chapter], in root: URL) {
        let fm = FileManager.default
        let marker = root.appendingPathComponent(utf8Marker)
        guard !fm.fileExists(atPath: marker.path) else { return }
        for url in Set(chapters.filter { !$0.mediaType.lowercased().hasPrefix("image/") }.map(\.url)) {
            autoreleasepool {
                guard let data = try? Data(contentsOf: url) else { return }
                let html = TextEncoding.decode(data, declared: TextEncoding.declaredCharset(in: data))
                let fixed = Data(TextEncoding.declaringUTF8(html).utf8)
                if fixed != data { try? fixed.write(to: url, options: .atomic) }
            }
        }
        fm.createFile(atPath: marker.path, contents: nil)
    }

    static func parse(root: URL) throws -> Epub {
        let container = root.appendingPathComponent("META-INF/container.xml")
        guard let containerData = try? Data(contentsOf: container),
              let opfPath = XML.attribute(in: containerData, element: "rootfile", attr: "full-path"),
              let opfURL = contained(root.appendingPathComponent(decodePath(opfPath)), in: root)
        else { throw EpubError.noContainer }

        let opfDir = opfURL.deletingLastPathComponent()
        func file(_ href: String) -> URL? {
            contained(opfDir.appendingPathComponent(decodePath(href)), in: root)
        }
        guard let opfData = try? Data(contentsOf: opfURL) else { throw EpubError.noContainer }

        let opf = OPF.parse(opfData)
        guard !opf.spine.isEmpty else { throw EpubError.noSpine }

        // spine -> 文件
        var files: [(id: String, href: String, mediaType: String, url: URL)] = []
        for id in opf.spine {
            guard let item = opf.manifest[id], let url = file(item.href),
                  FileManager.default.fileExists(atPath: url.path) else { continue }
            files.append((id, item.href, item.mediaType, url))
        }
        guard !files.isEmpty else { throw EpubError.noSpine }

        if let encryption = try? Data(contentsOf: root.appendingPathComponent("META-INF/encryption.xml")) {
            let spinePaths = Set(files.map { $0.url.standardizedFileURL.path })
            let encrypted = XML.attributes(in: encryption, element: "CipherReference", attr: "URI")
                .map { root.appendingPathComponent(decodePath($0)).standardizedFileURL.path }
            if encrypted.contains(where: spinePaths.contains) { throw EpubError.drmProtected }
        }

        // 目录：先 nav.xhtml（EPUB3），没有再找 toc.ncx（EPUB2）
        var titles: [String: String] = [:]   // href(归一化) -> 标题
        if let navID = opf.navID, let nav = opf.manifest[navID],
           let navURL = file(nav.href), let d = try? Data(contentsOf: navURL) {
            merge(NavParser.parse(d), into: &titles, relativeTo: nav.href)
        }
        if titles.isEmpty {
            let ncxItem = opf.ncxID.flatMap { opf.manifest[$0] }
                ?? opf.manifest.values.first { $0.href.lowercased().hasSuffix(".ncx") }
            if let ncx = ncxItem, let ncxURL = file(ncx.href), let d = try? Data(contentsOf: ncxURL) {
                merge(NCXParser.parse(d), into: &titles, relativeTo: ncx.href)
            }
        }

        let sectionFormat = NSLocalizedString("Section %lld", comment: "fallback chapter name")
        let chapters = files.enumerated().map { i, f in
            Chapter(title: titles[normalize(f.href)]
                        ?? headingTitle(of: f.url, bookTitle: opf.title)
                        ?? String(format: sectionFormat, i + 1),
                    url: f.url,
                    mediaType: f.mediaType)
        }

        // 封面
        let images = opf.manifest.filter {
            let type = $0.value.mediaType.lowercased()
            return type.hasPrefix("image/") && !type.contains("svg")
        }
        func nameLength(_ item: OPF.Item) -> Int { (item.href as NSString).lastPathComponent.count }
        let coverItem = opf.coverID.flatMap { id in images[id] ?? images.values.first { $0.href == id } }
            ?? images.values.first { $0.properties.contains("cover-image") }
            ?? images.filter { ($0.key + $0.value.href).lowercased().contains("cover") }
                .min { nameLength($0.value) != nameLength($1.value)
                    ? nameLength($0.value) < nameLength($1.value) : $0.key < $1.key }?.value
        var cover = coverItem.flatMap { file($0.href) }
        if let c = cover, !FileManager.default.fileExists(atPath: c.path) { cover = nil }

        return Epub(root: root,
                    title: opf.title.isEmpty ? NSLocalizedString("Untitled", comment: "") : opf.title,
                    author: opf.author,
                    coverURL: cover,
                    chapters: chapters)
    }

    // MARK: - 路径归一化

    private static func contained(_ url: URL, in root: URL) -> URL? {
        url.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/") ? url : nil
    }

    static func decodePath(_ s: String) -> String {
        let noFragment = s.split(separator: "#", maxSplits: 1).first.map(String.init) ?? s
        return noFragment.removingPercentEncoding ?? noFragment
    }

    /// 目录里的 href 和 manifest 里的 href 可能带不同前缀，统一成文件名比对
    private static func normalize(_ href: String) -> String {
        decodePath(href).split(separator: "/").last.map(String.init)?.lowercased() ?? href.lowercased()
    }

    private static func merge(_ toc: [(href: String, title: String)],
                             into dict: inout [String: String],
                             relativeTo tocHref: String) {
        for entry in toc {
            let key = normalize(entry.href)
            let t = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, dict[key] == nil else { continue }
            dict[key] = t
        }
    }
}

// MARK: - 剩余阅读时长

extension Epub {
    /// 每章估算阅读分钟数，下标与 chapters 对应。读章节文件 + 数字符，调用方要放后台线程，别在主线程跑。
    static func readingMinutesPerChapter(_ chapters: [Chapter]) -> [Double] {
        chapters.map { chapter in autoreleasepool { readingMinutes(of: chapter) } }
    }

    private static func readingMinutes(of chapter: Chapter) -> Double {
        guard let data = try? Data(contentsOf: chapter.url),
              let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        else { return 0 }

        let text = plainText(from: html)
        var total = 0, cjk = 0
        for scalar in text.unicodeScalars where !CharacterSet.whitespacesAndNewlines.contains(scalar) {
            total += 1
            if isCJK(scalar) { cjk += 1 }
        }
        guard total > 0 else { return 0 }
        // CJK 每分钟约 400 字；拉丁语系每分钟约 250 词，约合 1250 字符
        let charsPerMinute = Double(cjk) / Double(total) > 0.3 ? 400.0 : 1250.0
        return Double(total) / charsPerMinute
    }

    /// 去标签 + 解码常见实体 + 折叠连续空白。
    /// 口径必须跟浏览器 DOM 里的 textContent 一致：搜索是靠「关键词在本章第几次出现」
    /// 定位的，Swift 这边数一套、页面里数另一套，就会跳错地方
    /// ponytail: 只解码最常见的几个实体，不上完整实体表；真遇到冷门实体最多影响一次定位，不会崩
    static func plainText(from html: String, tagReplacement: String = " ") -> String {
        var text = html
        for tag in ["script", "style"] {
            text = text.replacingOccurrences(of: "<\(tag)[^>]*>[\\s\\S]*?</\(tag)>",
                                             with: " ", options: [.regularExpression, .caseInsensitive])
        }
        text = text.replacingOccurrences(of: "<[^>]+>", with: tagReplacement, options: .regularExpression)
        return collapseWhitespace(decodeEntities(text))
    }

    private static let namedEntities: [String: String] = [
        "nbsp": " ", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "amp": "&",
        "ldquo": "\u{201C}", "rdquo": "\u{201D}", "lsquo": "\u{2018}", "rsquo": "\u{2019}",
        "mdash": "\u{2014}", "ndash": "\u{2013}", "hellip": "\u{2026}", "middot": "\u{00B7}",
        "bull": "\u{2022}", "laquo": "\u{00AB}", "raquo": "\u{00BB}", "times": "\u{00D7}",
        "deg": "\u{00B0}", "copy": "\u{00A9}", "reg": "\u{00AE}", "trade": "\u{2122}",
        "emsp": "\u{2003}", "ensp": "\u{2002}", "thinsp": "\u{2009}", "shy": "",
    ]

    /// HTML 实体解码。口径要跟浏览器 DOM 一致：搜索定位、朗读跟随都靠两边文字对得上。
    /// 一遍扫描替换，「&amp;lt;」只解一层，不会被连着解成「<」
    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        let ns = s as NSString
        let regex = try! NSRegularExpression(pattern: "&(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[a-zA-Z]{2,8});")
        var out = ""
        var last = 0
        for m in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let body = ns.substring(with: m.range(at: 1))
            var replacement: String?
            if body.hasPrefix("#") {
                let hex = body.dropFirst().first.map { $0 == "x" || $0 == "X" } ?? false
                let digits = hex ? body.dropFirst(2) : body.dropFirst()
                if let v = UInt32(digits, radix: hex ? 16 : 10), let scalar = Unicode.Scalar(v) {
                    replacement = v == 0xA0 ? " " : String(scalar)
                }
            } else {
                replacement = namedEntities[body] ?? namedEntities[body.lowercased()]
            }
            guard let replacement else { continue }
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last)) + replacement
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }

    /// 目录里没有这一章时，拿章节自己的第一个标题（h1~h3）当章名，比「第 N 节」好认。
    /// 只读文件开头一小段，章节多也不拖慢打开。跟书名一样（或以书名开头，TXT 转出来的就是这样）的不算
    static func headingTitle(of url: URL, bookTitle: String) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16_384) else { return nil }
        // 第一次打开时章节还没转成 UTF-8（转码在 parse 之后），这里按同一套规则判断编码
        let head = TextEncoding.decode(data, declared: TextEncoding.declaredCharset(in: data))
        guard let r = head.range(of: "<h[1-3]\\b[^>]*>[\\s\\S]*?</h[1-3]>",
                                 options: [.regularExpression, .caseInsensitive]) else { return nil }
        let text = plainText(from: String(head[r])).trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.count <= 80,
              bookTitle.isEmpty || !text.hasPrefix(bookTitle) else { return nil }
        return text
    }

    /// 章节按块级元素切成段落，给朗读用。WebView 在后台会被系统挂起，
    /// 锁屏听书跨章时只能靠这里在 Swift 侧直接取下一章的文字
    static func paragraphs(from html: String) -> [String] {
        var text = html
        for tag in ["head", "script", "style"] {
            text = text.replacingOccurrences(of: "<\(tag)\\b[^>]*>[\\s\\S]*?</\(tag)>", with: " ",
                                             options: [.regularExpression, .caseInsensitive])
        }
        // 换行在 HTML 里只是空白，先压掉，免得一段话被源码里的折行切碎
        text = text.replacingOccurrences(of: "[\\r\\n]+", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: "</?(p|div|h[1-6]|li|blockquote|br|tr|section|article)\\b[^>]*>",
                                         with: "\n", options: [.regularExpression, .caseInsensitive])
        return text.components(separatedBy: "\n")
            .map { plainText(from: $0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// 连续空白（含换行、全角空格）压成一个普通空格
    static func collapseWhitespace(_ s: String) -> String {
        s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF,   // 平假名 / 片假名
             0x3400...0x4DBF,   // CJK 扩展 A
             0x4E00...0x9FFF,   // CJK 统一表意文字
             0xAC00...0xD7A3,   // 韩文音节
             0xF900...0xFAFF:   // CJK 兼容表意文字
            return true
        default:
            return false
        }
    }
}

// MARK: - 书内搜索

/// 一条搜索命中。occurrence = 这个词在该章里第几次出现（从 0 起），
/// 页面里定位就靠它——不用字符偏移，因为去标签时插的空格会让偏移对不齐，
/// 但"第几次出现"两边是一致的
struct SearchHit: Identifiable, Equatable {
    let id = UUID()
    let query: String
    let chapterIndex: Int
    let chapterTitle: String
    let occurrence: Int
    let snippet: String
}

/// 搜索结果跳转用：跳到哪一章的第几次出现
struct SearchJump: Equatable {
    let id = UUID()
    let query: String
    let occurrence: Int
}

extension Epub {
    /// 全书搜索。调用方要放后台线程跑，别在主线程搜。
    /// ponytail: 每次搜都重读一遍章节文件，不建索引。个人书库这点量（几百 KB 文本）
    /// 搜下来是毫秒级；真要搜几百兆的书再上索引
    static func search(_ query: String, in chapters: [Chapter], limit: Int = 300) -> [SearchHit] {
        // 查询串也要按同一口径折叠空白，不然「a  b」在正文里永远搜不到
        let q = collapseWhitespace(query).trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 1 else { return [] }
        var hits: [SearchHit] = []

        for (index, chapter) in chapters.enumerated() {
            let full = autoreleasepool { () -> Bool in
                guard let data = try? Data(contentsOf: chapter.url),
                      let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
                else { return false }
                let body = html.replacingOccurrences(of: "<head\\b[^>]*>[\\s\\S]*?</head>", with: "",
                                                     options: [.regularExpression, .caseInsensitive])
                let text = plainText(from: body, tagReplacement: "")
                var searchRange = text.startIndex..<text.endIndex
                var occurrence = 0
                while let found = text.range(of: q, options: .caseInsensitive, range: searchRange) {
                    hits.append(SearchHit(query: q,
                                          chapterIndex: index,
                                          chapterTitle: chapter.title,
                                          occurrence: occurrence,
                                          snippet: snippet(text, around: found)))
                    occurrence += 1
                    searchRange = found.upperBound..<text.endIndex
                    if hits.count >= limit { return true }
                }
                return false
            }
            if full { break }
        }
        return hits
    }

    /// 命中前后各留 40 个字符当上下文
    private static func snippet(_ text: String, around range: Range<String.Index>) -> String {
        let pad = 40
        let start = text.index(range.lowerBound, offsetBy: -pad, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: pad, limitedBy: text.endIndex) ?? text.endIndex
        var s = String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        if start != text.startIndex { s = "…" + s }
        if end != text.endIndex { s += "…" }
        return s
    }
}

// MARK: - OPF

struct OPF {
    struct Item { let href: String; let mediaType: String; let properties: String }

    var title = ""
    var author = ""
    var manifest: [String: Item] = [:]
    var spine: [String] = []
    var coverID: String?
    var navID: String?
    var ncxID: String?

    static func parse(_ data: Data) -> OPF {
        let p = XMLParser(data: data)
        let d = OPFDelegate()
        p.shouldProcessNamespaces = false
        p.delegate = d
        p.parse()
        var opf = d.result
        // <meta name="cover" content="cover-id">
        if opf.coverID == nil { opf.coverID = d.metaCoverID }
        return opf
    }
}

private final class OPFDelegate: NSObject, XMLParserDelegate {
    var result = OPF()
    var metaCoverID: String?
    private var text = ""
    private var current = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attr: [String: String]) {
        let tag = name.localName
        current = tag
        text = ""
        switch tag {
        case "item":
            guard let id = attr["id"], let href = attr["href"] else { break }
            let props = attr["properties"] ?? ""
            result.manifest[id] = OPF.Item(href: href,
                                           mediaType: attr["media-type"] ?? "",
                                           properties: props)
            if props.contains("nav") { result.navID = id }
            if (attr["media-type"] ?? "").contains("dtbncx") { result.ncxID = id }
        case "itemref":
            if let idref = attr["idref"] { result.spine.append(idref) }
        case "spine":
            if let toc = attr["toc"] { result.ncxID = toc }
        case "meta":
            if attr["name"]?.lowercased() == "cover" { metaCoverID = attr["content"] }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let tag = name.localName
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if tag == "title", result.title.isEmpty { result.title = value }
        if tag == "creator", result.author.isEmpty { result.author = value }
        text = ""
        _ = current
    }
}

// MARK: - EPUB3 nav.xhtml

enum NavParser {
    static func parse(_ data: Data) -> [(href: String, title: String)] {
        let p = XMLParser(data: data)
        let d = NavDelegate()
        p.shouldProcessNamespaces = false
        p.delegate = d
        p.parse()
        return d.entries
    }
}

private final class NavDelegate: NSObject, XMLParserDelegate {
    var entries: [(href: String, title: String)] = []
    private var inTOC = false
    private var navDepth = 0
    private var pendingHref: String?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attr: [String: String]) {
        switch name.localName {
        case "nav":
            navDepth += 1
            let type = attr["epub:type"] ?? attr["type"] ?? ""
            inTOC = type.contains("toc") || type.isEmpty
        case "a":
            if inTOC, let href = attr["href"] { pendingHref = href; text = "" }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if pendingHref != nil { text += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        switch name.localName {
        case "a":
            if let href = pendingHref {
                entries.append((href, text.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            pendingHref = nil
            text = ""
        case "nav":
            navDepth -= 1
            if navDepth <= 0 { inTOC = false }
        default:
            break
        }
    }
}

// MARK: - EPUB2 toc.ncx

enum NCXParser {
    static func parse(_ data: Data) -> [(href: String, title: String)] {
        let p = XMLParser(data: data)
        let d = NCXDelegate()
        p.shouldProcessNamespaces = false
        p.delegate = d
        p.parse()
        return d.entries
    }
}

private final class NCXDelegate: NSObject, XMLParserDelegate {
    var entries: [(href: String, title: String)] = []
    private var inLabel = false
    private var label = ""
    private var href: String?
    private var parents: [(label: String, href: String?)] = []

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attr: [String: String]) {
        switch name.localName {
        case "navPoint":
            parents.append((label, href))
            label = ""; href = nil
        case "text":
            inLabel = true; label = ""
        case "content":
            href = attr["src"]
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inLabel { label += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        switch name.localName {
        case "text":
            inLabel = false
        case "navPoint":
            if let h = href {
                entries.append((h, label.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            (label, href) = parents.popLast() ?? ("", nil)
        default:
            break
        }
    }
}

// MARK: - 小工具

enum XML {
    /// 找第一个 <element attr="..."> 的属性值
    static func attribute(in data: Data, element: String, attr: String) -> String? {
        attributes(in: data, element: element, attr: attr).first
    }

    static func attributes(in data: Data, element: String, attr: String) -> [String] {
        let p = XMLParser(data: data)
        let d = AttrDelegate(element: element, attr: attr)
        p.shouldProcessNamespaces = false
        p.delegate = d
        p.parse()
        return d.values
    }
}

private final class AttrDelegate: NSObject, XMLParserDelegate {
    let element: String
    let attr: String
    var values: [String] = []

    init(element: String, attr: String) {
        self.element = element
        self.attr = attr
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes dict: [String: String]) {
        guard name.localName == element, let value = dict[attr] else { return }
        values.append(value)
    }
}

extension String {
    /// 去掉命名空间前缀：opf:item -> item
    var localName: String {
        guard let i = lastIndex(of: ":") else { return self }
        return String(self[index(after: i)...])
    }
}
