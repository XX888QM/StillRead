import Foundation

/// 解开的 EPUB：章节按 spine 顺序，目录来自 nav.xhtml 或 toc.ncx
struct Epub {
    struct Chapter {
        let title: String
        let url: URL
        var mediaType = ""
    }

    struct TOCEntry {
        let title: String
        let chapterIndex: Int
        let anchor: String?
    }

    let root: URL          // 解包目录
    let title: String
    let author: String
    let coverURL: URL?
    let chapters: [Chapter]
    let toc: [TOCEntry]
    private let indexFiles: [URL]
    private let resources: [String: URL]
    private var resourceVersions: [String] {
        resources.values.compactMap { ContentFingerprint.version(of: $0) }.sorted()
    }
    private(set) var sourceDigest: String?

    private struct CacheRecord: Codable {
        var version: String
        let digest: String
        let layout: Int
        let title: String
        let files: [String]
        let resources: [String]
    }

    enum EpubError: Error, LocalizedError {
        case noContainer
        case noSpine
        case drmProtected
        case invalidPackage
        case sourceChanged

        var errorDescription: String? {
            switch self {
            case .noContainer:
                return NSLocalizedString("This book is missing its EPUB index (container.xml).", comment: "")
            case .noSpine:
                return NSLocalizedString("This book has no readable chapters.", comment: "")
            case .drmProtected:
                return NSLocalizedString("This book is protected by DRM and can't be opened.", comment: "")
            case .invalidPackage:
                return NSLocalizedString("Not a valid EPUB or ZIP file.", comment: "")
            case .sourceChanged:
                return NSLocalizedString("The book has changed. Restore the original file to keep your reading position and marks.", comment: "")
            }
        }
    }

    /// 打开一本书。cacheDir 里已经解过就直接用；缓存被系统清掉了就按格式重新生成。
    /// TXT 一定要走 TextBook 重转，拿 zip 解码器去解纯文本只会报"文件无效"，书就打不开了
    static func open(fileURL: URL, cacheDir: URL, title: String = "", textLayout: Int = 0,
                     expectedChapterCount: Int? = nil, expectedDigest: String? = nil) throws -> Epub {
        openLock.lock()
        defer { openLock.unlock() }
        let fm = FileManager.default
        let marker = cacheDir.appendingPathComponent(".ok")
        let isTXT = fileURL.pathExtension.lowercased() == "txt"
        let source = ContentFingerprint.version(of: fileURL)
        let stamp = try? Data(contentsOf: marker)
        let record = stamp.flatMap { try? JSONDecoder().decode(CacheRecord.self, from: $0) }
        let legacy = stamp.flatMap { legacyVersion($0, layout: textLayout) }
        let name = isTXT ? (title.isEmpty ? fileURL.deletingPathExtension().lastPathComponent : title) : ""
        let adopting = expectedChapterCount != nil && expectedDigest == nil
        let digest: String?
        if let source, adopting || source != record?.version || (expectedDigest != nil && expectedDigest != record?.digest) {
            digest = try ContentFingerprint.digest(of: fileURL)
        } else {
            digest = record?.digest
        }
        if let expectedDigest, let digest, expectedDigest != digest { throw EpubError.sourceChanged }
        if adopting, let source, let record, record.version != source, record.digest != digest,
           record.digest.count == 64, record.digest.allSatisfy(\.isHexDigit) { throw EpubError.sourceChanged }
        func checked(_ epub: Epub) throws -> Epub {
            guard ContentFingerprint.version(of: fileURL) == source else { throw CocoaError(.fileReadUnknown) }
            guard epub.chapters.count >= (expectedChapterCount ?? 0) else { throw EpubError.sourceChanged }
            var result = epub
            result.sourceDigest = source == nil ? expectedDigest : digest
            return result
        }
        // 老版本按错编码转出来的 TXT 缓存里已经是乱码了，没有新标记就重转一次
        let utf8 = ContentFingerprint.version(of: cacheDir.appendingPathComponent(utf8Marker)) != nil
        var fallback: Epub?
        if var record, record.digest == digest, record.layout == textLayout,
           source == nil || (utf8 && (title.isEmpty || record.title == name)),
           let epub = try? parse(root: cacheDir), (try? epub.fileVersions()) == record.files {
            let result = try checked(epub)
            if source == nil || epub.resourceVersions == record.resources {
                if let source, source != record.version {
                    record.version = source
                    try? JSONEncoder().encode(record).write(to: marker, options: .atomic)
                }
                return result
            }
            fallback = result
        }
        guard let source, let digest else {
            guard legacy != nil else { throw CocoaError(.fileReadNoSuchFile) }
            let epub = try parse(root: cacheDir)
            if !utf8 { try normalizeEncoding(of: epub.chapters, in: cacheDir) }
            return try checked(epub)
        }
        let legacyChanged = legacy.map { !$0.isEmpty && !source.hasPrefix($0 + ":") } ?? false
        do {
            let parent = cacheDir.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let workspace = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                       appropriateFor: parent, create: true)
            defer { try? fm.removeItem(at: workspace) }
            let target = workspace.appendingPathComponent("book", isDirectory: true)
            if isTXT {
                try TextBook.render(from: fileURL, into: target, title: name, layout: textLayout)
            } else {
                try Zip.extract(fileURL, to: target)
                guard !fm.fileExists(atPath: target.appendingPathComponent(".ok").path),
                      !fm.fileExists(atPath: target.appendingPathComponent(utf8Marker).path)
                else { throw EpubError.invalidPackage }
            }
            let epub = try parse(root: target)
            if !isTXT { try normalizeEncoding(of: epub.chapters, in: target) }
            if adopting, record == nil, legacyChanged || !isTXT || utf8 || textLayout >= 2 {
                if let previous = try? parse(root: cacheDir) {
                    if legacyChanged || previous.chapters.count >= (expectedChapterCount ?? 0) {
                        guard try previous.matches(epub, isTXT: isTXT) else { throw EpubError.sourceChanged }
                    }
                } else if legacyChanged {
                    throw EpubError.sourceChanged
                }
            }
            let current = CacheRecord(version: source, digest: digest, layout: textLayout,
                                      title: name, files: try epub.fileVersions(), resources: epub.resourceVersions)
            try JSONEncoder().encode(current).write(to: target.appendingPathComponent(".ok"), options: .atomic)
            _ = try checked(epub)
            if fm.fileExists(atPath: cacheDir.path) {
                _ = try fm.replaceItemAt(cacheDir, withItemAt: target)
            } else {
                try fm.moveItem(at: target, to: cacheDir)
            }
            return try checked(parse(root: cacheDir))
        } catch {
            guard isOutOfSpace(error) else { throw error }
            if let fallback { return try checked(fallback) }
            guard legacy != nil, !legacyChanged,
                  (!isTXT || utf8), let epub = try? parse(root: cacheDir) else { throw error }
            var result = try checked(epub)
            result.sourceDigest = expectedDigest
            return result
        }
    }

    private func matches(_ rebuilt: Epub, isTXT: Bool) throws -> Bool {
        guard chapters.count == rebuilt.chapters.count else { return false }
        for (name, old) in resources {
            if let new = rebuilt.resources[name], try Self.isFile(old), try Self.isFile(new),
               !FileManager.default.contentsEqual(atPath: old.path, andPath: new.path) { return false }
        }
        return try Swift.zip(chapters, rebuilt.chapters).allSatisfy { old, new in
            if FileManager.default.contentsEqual(atPath: old.url.path, andPath: new.url.path) { return true }
            guard !old.mediaType.lowercased().hasPrefix("image/"), !new.mediaType.lowercased().hasPrefix("image/") else {
                return false
            }
            return try autoreleasepool {
                let oldData = try Data(contentsOf: old.url)
                let newData = try Data(contentsOf: new.url)
                if oldData.count < newData.count, newData.starts(with: oldData),
                   newData.suffix(128).contains(Data("</html>".utf8)),
                   !oldData.suffix(128).contains(Data("</html>".utf8)) { return true }
                guard isTXT else { return Self.normalizedHTML(oldData) == newData }
                func body(_ data: Data) -> String {
                    String(decoding: data, as: UTF8.self).replacingOccurrences(of: #"<body\b[^>]*>"#,
                                                                              with: "<body>", options: .regularExpression)
                }
                return body(oldData) == body(newData)
            }
        }
    }

    private static func legacyVersion(_ stamp: Data, layout: Int) -> String? {
        if stamp.isEmpty { return "" }
        let parts = String(decoding: stamp, as: UTF8.self).split(separator: ":", maxSplits: 6,
                                                                omittingEmptySubsequences: false)
        guard parts.count == 7, Int(parts[5]) == layout,
              parts.prefix(5).allSatisfy({ Int64($0) != nil }) else { return nil }
        return parts.prefix(5).joined(separator: ":")
    }

    private static func isOutOfSpace(_ error: Error) -> Bool {
        if case Zip.ZipError.insufficientBookSpace = error { return true }
        return (error as? CocoaError)?.code == .fileWriteOutOfSpace || (error as? POSIXError)?.code == .ENOSPC
    }

    private func fileVersions() throws -> [String] {
        try (indexFiles + chapters.map(\.url)).map { url in
            guard let version = ContentFingerprint.version(of: url) else { throw EpubError.invalidPackage }
            return version
        }
    }

    private static let openLock = NSLock()

    /// 章节已统一成 UTF-8 的标记。老缓存没有它，下次打开会补转一次，已经乱码的书不用重新导入
    static let utf8Marker = ".utf8"

    private static func normalizedHTML(_ data: Data) -> Data {
        let html = TextEncoding.decode(data, declared: TextEncoding.declaredCharset(in: data))
        return Data(TextEncoding.declaringUTF8(html).utf8)
    }

    /// 章节统一转成 UTF-8 并写明编码。.html 章节常常不写 charset，中文系统下 WebView
    /// 会默认按 GBK 读，UTF-8 正文就整页乱码；也有书声明 gb2312、实际存的是 UTF-8。
    /// 按字节判断真实编码再转，只转一次
    private static func normalizeEncoding(of chapters: [Chapter], in root: URL) throws {
        let marker = root.appendingPathComponent(utf8Marker)
        for url in Set(chapters.filter { !$0.mediaType.lowercased().hasPrefix("image/") }.map(\.url)) {
            try autoreleasepool {
                let data = try Data(contentsOf: url)
                let fixed = normalizedHTML(data)
                if fixed != data { try fixed.write(to: url, options: .atomic) }
            }
        }
        try Data().write(to: marker, options: .atomic)
    }

    static func parse(root: URL) throws -> Epub {
        let container = root.appendingPathComponent("META-INF/container.xml")
        guard try isFile(container),
              let opfPath = XML.attribute(in: try Data(contentsOf: container), element: "rootfile", attr: "full-path"),
              let opfURL = contained(root.appendingPathComponent(decodePath(opfPath)), in: root),
              try isFile(opfURL)
        else { throw EpubError.noContainer }

        let opfDir = opfURL.deletingLastPathComponent()
        func file(_ href: String) -> URL? {
            guard URL(string: href)?.scheme == nil, !href.hasPrefix("//") else { return nil }
            return contained(opfDir.appendingPathComponent(decodePath(href)), in: root)
        }
        var indexFiles = [container, opfURL]
        let opf = try OPF.parse(Data(contentsOf: opfURL))
        guard !opf.spine.isEmpty else { throw EpubError.noSpine }

        // spine -> 文件
        var files: [(mediaType: String, url: URL)] = []
        for (position, id) in opf.spine.enumerated() {
            guard !id.isEmpty, let item = opf.manifest[id] else {
                if opf.nonLinear.contains(position) { continue }
                throw EpubError.invalidPackage
            }
            guard let url = file(item.href) else { continue }
            if url.deletingLastPathComponent().standardized.path == root.standardized.path,
               [".ok", utf8Marker].contains(url.lastPathComponent.lowercased()) { throw EpubError.invalidPackage }
            guard try isFile(url) else {
                if opf.nonLinear.contains(position) { continue }
                throw EpubError.invalidPackage
            }
            files.append((item.mediaType, url))
        }
        guard !files.isEmpty else { throw EpubError.noSpine }

        let encryptionURL = root.appendingPathComponent("META-INF/encryption.xml")
        if try isFile(encryptionURL) {
            indexFiles.append(encryptionURL)
            let encryption = try Data(contentsOf: encryptionURL)
            let spinePaths = Set(files.map { $0.url.standardizedFileURL.path })
            let encrypted = XML.attributes(in: encryption, element: "CipherReference", attr: "URI")
                .map { root.appendingPathComponent(decodePath($0)).standardizedFileURL.path }
            if encrypted.contains(where: spinePaths.contains) { throw EpubError.drmProtected }
        }

        // 目录：先 nav.xhtml（EPUB3），没有再找 toc.ncx（EPUB2）
        let paths = Set(files.map { normalize($0.url) })
        var titles: [String: [(title: String, anchor: String?)]] = [:]   // href(归一化) -> 标题
        if let navID = opf.navID, let nav = opf.manifest[navID],
           let navURL = file(nav.href), try isFile(navURL) {
            indexFiles.append(navURL)
            let parsed = NavParser.parse(try Data(contentsOf: navURL))
            if let base = parsed.base {
                if !base.hasPrefix("/"), URL(string: base)?.scheme == nil,
                   let url = URL(string: base, relativeTo: navURL)?.absoluteURL {
                    merge(parsed.entries, into: &titles, relativeTo: url, paths: paths)
                }
            } else {
                merge(parsed.entries, into: &titles, relativeTo: navURL, paths: paths)
            }
        }
        if titles.isEmpty {
            let ncxItem = opf.ncxID.flatMap { opf.manifest[$0] }
                ?? opf.manifest.values.first { $0.href.lowercased().hasSuffix(".ncx") }
            if let ncx = ncxItem, let ncxURL = file(ncx.href), try isFile(ncxURL) {
                indexFiles.append(ncxURL)
                merge(NCXParser.parse(try Data(contentsOf: ncxURL)), into: &titles, relativeTo: ncxURL, paths: paths)
            }
        }

        let sectionFormat = NSLocalizedString("Section %lld", comment: "fallback chapter name")
        var toc: [TOCEntry] = []
        let chapters = files.enumerated().map { i, f in
            let entries = titles[normalize(f.url)]
            let title: String
            if let first = entries?.first, let last = entries?.last, first.title != last.title {
                title = first.title + " – " + last.title
            } else {
                title = entries?.first?.title ?? headingTitle(of: f.url, bookTitle: opf.title)
                    ?? String(format: sectionFormat, i + 1)
            }
            for entry in entries ?? [(title, nil)] {
                toc.append(TOCEntry(title: entry.title, chapterIndex: i, anchor: entry.anchor))
            }
            return Chapter(title: title, url: f.url, mediaType: f.mediaType)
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
        if let c = cover, (try? isFile(c)) != true { cover = nil }
        var resources: [String: URL] = [:]
        for item in opf.manifest.values {
            let type = item.mediaType.lowercased()
            guard type.hasPrefix("image/") || type == "text/css",
                  let url = file(item.href) else { continue }
            resources[String(url.path.dropFirst(root.standardized.path.count))] = url
        }

        return Epub(root: root,
                    title: opf.title.isEmpty ? NSLocalizedString("Untitled", comment: "") : opf.title,
                    author: opf.author,
                    coverURL: cover,
                    chapters: chapters,
                    toc: toc,
                    indexFiles: indexFiles,
                    resources: resources)
    }

    // MARK: - 路径归一化

    private static func contained(_ url: URL, in root: URL) -> URL? {
        let path = url.standardized
        guard !path.path.contains("\0"), path.path.hasPrefix(root.standardized.path + "/") else { return nil }
        return path
    }

    private static func isFile(_ url: URL) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return info.st_mode & S_IFMT == S_IFREG && info.st_size > 0
    }

    static func decodePath(_ s: String) -> String {
        let noFragment = s.split(separator: "#", maxSplits: 1).first.map(String.init) ?? s
        return noFragment.removingPercentEncoding ?? noFragment
    }

    /// 目录里的 href 和 manifest 里的 href 可能带不同前缀，统一成文件名比对
    private static func normalize(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    private static func merge(_ toc: [(href: String, title: String)],
                             into dict: inout [String: [(title: String, anchor: String?)]],
                             relativeTo document: URL, paths: Set<String>) {
        for entry in toc {
            let t = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, !entry.href.isEmpty, !entry.href.hasPrefix("/"),
                  URL(string: entry.href)?.scheme == nil,
                  let target = URL(string: entry.href, relativeTo: document)?.absoluteURL else { continue }
            let key = normalize(target)
            guard paths.contains(key) else { continue }
            let anchor = target.fragment?.removingPercentEncoding
            dict[key, default: []].append((t, anchor == "" ? nil : anchor))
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
        let text = visibleMarkup(html).replacingOccurrences(of: "<[^>]+>", with: tagReplacement,
                                                            options: .regularExpression)
        return collapseWhitespace(decodeEntities(text).replacingOccurrences(of: "\u{AD}", with: ""))
    }

    private static let element = try! NSRegularExpression(
        pattern: #"<(/?)([a-zA-Z][\w:.-]*)((?:[^<>"']|"[^"]*"|'[^']*')*?)(/?)>"#)
    private static let attribute = try! NSRegularExpression(
        pattern: #"\s+([^\s=/]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s]+)))?"#)

    private enum Visibility { case visible, hidden, excluded }

    private static func speechClasses(_ html: String) -> [String: String] {
        let blocks = try! NSRegularExpression(pattern: #"<style\b[^>]*>([^<]*)</style\s*>"#, options: .caseInsensitive)
        let source = html as NSString
        var classes: [String: String] = [:]
        for block in blocks.matches(in: html, range: NSRange(location: 0, length: source.length)) {
            let css = source.substring(with: block.range(at: 1))
            guard !css.contains("@") else { continue }
            for rule in css.split(separator: "}") {
                let pair = rule.split(separator: "{", maxSplits: 1)
                guard pair.count == 2 else { continue }
                let selector = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
                guard selector.range(of: #"^\.[\w-]+$"#, options: .regularExpression) != nil else { continue }
                classes[String(selector.dropFirst()), default: ""] += pair[1].lowercased() + ";"
            }
        }
        return classes
    }

    private static func visibility(_ text: String, attributes: NSRange, parent: Visibility,
                                   classes: [String: String]) -> Visibility {
        guard parent != .excluded, attributes.length > 0 else { return parent }
        let source = text as NSString
        var classStyle = "", inline = ""
        for match in attribute.matches(in: text, range: attributes) {
            let name = source.substring(with: match.range(at: 1)).lowercased()
            if name == "hidden" { return .excluded }
            guard name == "aria-hidden" || name == "style" || (name == "class" && !classes.isEmpty),
                  let index = (2...4).first(where: { match.range(at: $0).location != NSNotFound }) else { continue }
            let value = source.substring(with: match.range(at: index))
            if name == "aria-hidden", value.lowercased() == "true" { return .excluded }
            if name == "style" { inline = value.lowercased() }
            if name == "class" {
                classStyle = value.split(whereSeparator: \.isWhitespace).compactMap { classes[String($0)] }.joined()
            }
        }
        var removed = false, result = parent
        for declaration in (classStyle + inline).split(separator: ";") {
            let parts = declaration.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let property = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let style = parts[1].prefix { $0 != "!" }.trimmingCharacters(in: .whitespacesAndNewlines)
            if property == "display" { removed = style == "none" }
            if property == "visibility" {
                if style == "visible" { result = .visible }
                if style == "hidden" || style == "collapse" { result = .hidden }
            }
        }
        return removed ? .excluded : result
    }

    private static func visibleMarkup(_ html: String, speech: Bool = false) -> String {
        let text = html.replacingOccurrences(of: #"<(script|style)\b[^>]*>[\s\S]*?</\1\s*>|<!--[\s\S]*?-->"#,
                                             with: speech ? " " : "", options: [.regularExpression, .caseInsensitive])
        let classes = speech ? speechClasses(html) : [:]
        guard !classes.isEmpty || text.range(of: #"hidden|display\s*:|visibility\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil
        else { return text }
        let source = text as NSString
        var stack: [(name: String, state: Visibility)] = []
        var start = 0, output = ""
        element.enumerateMatches(in: text, range: NSRange(location: 0, length: source.length)) { match, _, _ in
            guard let match else { return }
            let name = source.substring(with: match.range(at: 2)).lowercased()
            let closing = match.range(at: 1).length > 0
            let parent = stack.last?.state ?? .visible
            if closing {
                guard let index = stack.lastIndex(where: { $0.name == name }) else { return }
                stack.removeSubrange(index...)
            } else {
                guard match.range(at: 4).length == 0,
                      !["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr"].contains(name)
                else { return }
                let state = visibility(text, attributes: match.range(at: 3), parent: parent, classes: classes)
                if !stack.isEmpty || state != .visible { stack.append((name, state)) }
            }
            let next = stack.last?.state ?? .visible
            let boundary = closing ? NSMaxRange(match.range) : match.range.location
            if parent == .visible, next != .visible {
                output += source.substring(with: NSRange(location: start, length: boundary - start))
            } else if parent != .visible, next == .visible {
                start = boundary
            }
        }
        if (stack.last?.state ?? .visible) == .visible { output += source.substring(from: start) }
        return output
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
        var text = visibleMarkup(html, speech: true)
            .replacingOccurrences(of: #"<head\b[^>]*>[\s\S]*?</head>"#, with: "",
                                  options: [.regularExpression, .caseInsensitive])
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
    var chapterSuffix: String?
    var skip = 0
}

/// 搜索结果跳转用：跳到哪一章的第几次出现
struct SearchJump: Equatable {
    let id = UUID()
    let query: String
    let occurrence: Int
    var fromEnd = false
    var skip = 0
}

extension Epub {
    /// 全书搜索。调用方要放后台线程跑，别在主线程搜。
    /// ponytail: 每次搜都重读一遍章节文件，不建索引。个人书库这点量（几百 KB 文本）
    /// 搜下来是毫秒级；真要搜几百兆的书再上索引
    static func search(_ query: String, in chapters: [Chapter], limit: Int = 300) -> [SearchHit] {
        // 查询串也要按同一口径折叠空白，不然「a  b」在正文里永远搜不到
        var search = BookSearch(query, in: chapters)
        return search.next(limit: limit)
    }

    /// 命中前后各留 40 个字符当上下文
    static func snippet(_ text: String, around range: Range<String.Index>) -> String {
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
    var nonLinear: Set<Int> = []
    var coverID: String?
    var navID: String?
    var ncxID: String?

    static func parse(_ data: Data) throws -> OPF {
        let p = XMLParser(data: data)
        let d = OPFDelegate()
        p.shouldProcessNamespaces = false
        p.delegate = d
        guard p.parse() || d.spineComplete else { throw Epub.EpubError.invalidPackage }
        var opf = d.result
        // <meta name="cover" content="cover-id">
        if opf.coverID == nil { opf.coverID = d.metaCoverID }
        return opf
    }
}

private final class OPFDelegate: NSObject, XMLParserDelegate {
    var result = OPF()
    var metaCoverID: String?
    var spineComplete = false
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
            if attr["linear"]?.lowercased() == "no" { result.nonLinear.insert(result.spine.count) }
            result.spine.append(attr["idref"] ?? "")
        case "spine":
            spineComplete = false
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
        if tag == "spine" { spineComplete = true }
        if tag == "title", result.title.isEmpty { result.title = value }
        if tag == "creator", result.author.isEmpty { result.author = value }
        text = ""
        _ = current
    }
}

// MARK: - EPUB3 nav.xhtml

enum NavParser {
    static func parse(_ data: Data) -> (base: String?, entries: [(href: String, title: String)]) {
        let p = XMLParser(data: data)
        let d = NavDelegate()
        p.shouldProcessNamespaces = false
        p.delegate = d
        p.parse()
        return (d.base, d.entries)
    }
}

private final class NavDelegate: NSObject, XMLParserDelegate {
    var base: String?
    var entries: [(href: String, title: String)] = []
    private var inTOC = false
    private var navDepth = 0
    private var pendingHref: String?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attr: [String: String]) {
        switch name.localName {
        case "base":
            if base == nil { base = attr["href"] }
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
    private var depth = 0

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attr: [String: String]) {
        switch name.localName {
        case "navPoint":
            depth += 1
            label = ""
        case "text":
            inLabel = true; label = ""
        case "content":
            if depth > 0, let href = attr["src"] {
                entries.append((href, label.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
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
            depth -= 1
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
