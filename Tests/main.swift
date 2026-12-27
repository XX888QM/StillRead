// 自检：造一本真 EPUB，解压 + 解析，验证书名/作者/章节/目录/封面都对。
// 跑法：cd 项目根目录 && ./Tests/run-check.sh
import Foundation

let fm = FileManager.default
let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("epubcheck-\(getpid())")
try? fm.removeItem(at: tmp)
try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tmp) }

// MARK: 造一本 EPUB3
let src = tmp.appendingPathComponent("src")
func write(_ rel: String, _ text: String) throws {
    let url = src.appendingPathComponent(rel)
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.data(using: .utf8)!.write(to: url)
}

try write("mimetype", "application/epub+zip")
try write("META-INF/container.xml", """
<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>
""")
try write("OEBPS/content.opf", """
<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>三体</dc:title>
    <dc:creator>刘慈欣</dc:creator>
  </metadata>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="c1" href="Text/ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="c2" href="Text/ch2.xhtml" media-type="application/xhtml+xml"/>
    <item id="c3" href="Text/ch3.xhtml" media-type="application/xhtml+xml"/>
    <item id="cov" href="Images/cover.png" media-type="image/png" properties="cover-image"/>
    <item id="missing" href="Images/optional.png" media-type="image/png"/>
    <item id="css" href="styles.css" media-type="text/css"/>
  </manifest>
  <spine>
    <itemref idref="c1"/>
    <itemref idref="c2"/>
    <itemref idref="c3"/>
  </spine>
</package>
""")
try write("OEBPS/nav.xhtml", """
<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
<body>
  <nav epub:type="landmarks"><ol><li><a href="Text/ch1.xhtml">正文开始</a></li></ol></nav>
  <nav epub:type="toc"><ol>
    <li><a href="Text/ch1.xhtml">科学边界</a></li>
    <li><a href="Text/ch2.xhtml#top">台球</a></li>
    <li><a href="Text/ch3.xhtml">射手与农场主</a></li>
  </ol></nav>
</body></html>
""")
// 第一章塞一大段重复文字，确保走 deflate 而不是 store
try write("OEBPS/Text/ch1.xhtml",
          "<html><body><h1>科学边界</h1>" + String(repeating: "<p>汪淼看着那个倒计时。</p>", count: 400) + "</body></html>")
try write("OEBPS/Text/ch2.xhtml", "<html><body><h1>台球</h1><p>物理规律不随时空变化。</p></body></html>")
try write("OEBPS/Text/ch3.xhtml", "<html><body><h1>射手与农场主</h1><p>宇宙很黑。</p></body></html>")
// 1x1 PNG 当封面
let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg=="
let coverURL = src.appendingPathComponent("OEBPS/Images/cover.png")
try fm.createDirectory(at: coverURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try Data(base64Encoded: pngBase64)!.write(to: coverURL)
try write("OEBPS/styles.css", "body { margin: 1em; }")

// 打包成 .epub
let epubURL = tmp.appendingPathComponent("book.epub")
let zip = Process()
zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
zip.currentDirectoryURL = src
zip.arguments = ["-qrX", epubURL.path, "."]
try zip.run()
zip.waitUntilExit()
assert(zip.terminationStatus == 0, "zip 打包失败")

// MARK: 解析
let cache = tmp.appendingPathComponent("cache")
let book = try Epub.open(fileURL: epubURL, cacheDir: cache)

assert(book.title == "三体", "书名错了：\(book.title)")
assert(book.author == "刘慈欣", "作者错了：\(book.author)")
assert(book.chapters.count == 3, "章数错了：\(book.chapters.count)")
assert(book.chapters.map(\.title) == ["科学边界", "台球", "射手与农场主"],
       "目录错了：\(book.chapters.map(\.title))")
assert(book.coverURL?.lastPathComponent == "cover.png", "封面没找到")

// 章节文件真解出来了，而且 deflate 内容完整
let ch1 = try String(contentsOf: book.chapters[0].url, encoding: .utf8)
assert(ch1.contains("<h1>科学边界</h1>"), "第一章内容不对")
assert(ch1.components(separatedBy: "汪淼").count - 1 == 400, "deflate 解压不完整")

// 第二次打开走缓存，不重新解压
let originalVersion = ContentFingerprint.version(of: book.chapters[1].url)
let again = try Epub.open(fileURL: epubURL, cacheDir: cache)
assert(originalVersion != nil && originalVersion == ContentFingerprint.version(of: again.chapters[1].url))
let sourceDigest = try ContentFingerprint.digest(of: epubURL)
assert(again.sourceDigest == sourceDigest)
assert(again.chapters.count == 3, "缓存复用后章数错了")
assert(again.toc.map(\.anchor) == [nil, "top", nil])
let cachedCSS = cache.appendingPathComponent("OEBPS/styles.css")
try fm.removeItem(at: cachedCSS)
try Data().write(to: again.coverURL!)
let withImages = try Epub.open(fileURL: epubURL, cacheDir: cache)
assert(fm.contentsEqual(atPath: withImages.coverURL!.path, andPath: coverURL.path))
assert(fm.contentsEqual(atPath: cachedCSS.path, andPath: src.appendingPathComponent("OEBPS/styles.css").path))
for pinned in [nil, sourceDigest] {
    let marker = cache.appendingPathComponent(".ok")
    let json = try String(contentsOf: marker, encoding: .utf8)
    try json.replacingOccurrences(of: sourceDigest, with: String(repeating: "0", count: 64))
        .write(to: marker, atomically: true, encoding: .utf8)
    let rechecked = try Epub.open(fileURL: epubURL, cacheDir: cache, expectedChapterCount: 3, expectedDigest: pinned)
    assert(rechecked.sourceDigest == sourceDigest)
    let corrected = try String(contentsOf: marker, encoding: .utf8)
    assert(corrected.contains(sourceDigest))
}
try fm.removeItem(at: again.chapters[1].url)
let recoveredChapter = try Epub.open(fileURL: epubURL, cacheDir: cache)
assert(recoveredChapter.chapters.map(\.title) == book.chapters.map(\.title))
assert(fm.fileExists(atPath: recoveredChapter.chapters[1].url.path))
try fm.removeItem(at: cache.appendingPathComponent("OEBPS/content.opf"))
let recoveredIndex = try Epub.open(fileURL: epubURL, cacheDir: cache)
assert(recoveredIndex.toc.map(\.title) == book.toc.map(\.title))
let cachedPackage = cache.appendingPathComponent("OEBPS/content.opf")
let packageText = try String(contentsOf: cachedPackage, encoding: .utf8)
let secondRef = packageText.range(of: #"<itemref idref="c2"/>"#)!
try Data(packageText[..<secondRef.upperBound].utf8).write(to: cachedPackage)
assert((try? Epub.parse(root: cache)) == nil)
let recoveredSpine = try Epub.open(fileURL: epubURL, cacheDir: cache)
assert(recoveredSpine.chapters.map(\.title) == book.chapters.map(\.title))
let closedSpine = packageText.range(of: "</spine>")!
let partialTail = try OPF.parse(Data(packageText[..<closedSpine.upperBound].utf8))
assert(partialTail.spine == ["c1", "c2", "c3"])
try fm.removeItem(at: cache.appendingPathComponent("OEBPS/nav.xhtml"))
let recoveredNav = try Epub.open(fileURL: epubURL, cacheDir: cache)
assert(recoveredNav.toc.map(\.anchor) == [nil, "top", nil])
for (file, cut) in [(recoveredNav.chapters[1].url, "</h1>"),
                    (cache.appendingPathComponent("OEBPS/nav.xhtml"), "科学边界</a>"),
                    (cachedPackage, "</spine>")] {
    let original = try String(contentsOf: file, encoding: .utf8)
    try Data(original[..<original.range(of: cut)!.upperBound].utf8).write(to: file)
    let healed = try Epub.open(fileURL: epubURL, cacheDir: cache, expectedChapterCount: 3, expectedDigest: sourceDigest)
    let restored = try String(contentsOf: file, encoding: .utf8)
    assert(restored == original && healed.toc.map(\.anchor) == [nil, "top", nil])
}
let unusable = tmp.appendingPathComponent("bad-replacement.epub")
try Data("bad".utf8).write(to: unusable)
assert((try? Epub.open(fileURL: unusable, cacheDir: cache)) == nil)
let kept = try Epub.parse(root: cache)
assert(kept.toc.map(\.title) == book.toc.map(\.title))

// 挡住 ../ 路径穿越
let evil = tmp.appendingPathComponent("evil.zip")
let payload = tmp.appendingPathComponent("payload.txt")
try "pwned".write(to: payload, atomically: true, encoding: .utf8)
let zip2 = Process()
zip2.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
zip2.currentDirectoryURL = tmp
zip2.arguments = ["-q", evil.path, "payload.txt"]
try zip2.run(); zip2.waitUntilExit()
// 手工把条目名改成 ../pwned.txt（长度一致，中央目录和本地头都要改）
var bytes = try Data(contentsOf: evil)
if let range = bytes.range(of: Data("payload.txt".utf8)) {
    let evilName = Data("../pwned.txt".dropLast().utf8)  // 同样 11 字节
    bytes.replaceSubrange(range, with: evilName)
    if let second = bytes.range(of: Data("payload.txt".utf8)) {
        bytes.replaceSubrange(second, with: evilName)
    }
    let evil2 = tmp.appendingPathComponent("evil2.zip")
    try bytes.write(to: evil2)
    let out = tmp.appendingPathComponent("out")
    _ = try? Zip.extract(evil2, to: out)
    assert(!fm.fileExists(atPath: tmp.appendingPathComponent("pwned.tx").path),
           "路径穿越没挡住！")
}

// MARK: 书内搜索
let hits = Epub.search("汪淼", in: book.chapters)
assert(Epub.search("汪淼", in: book.chapters, limit: 0).isEmpty)
assert(hits.count == 300, "搜索命中数不对：\(hits.count)")
assert(Epub.search("汪淼", in: book.chapters, limit: 400).count == 400,
       "提高搜索上限时应找到全部 400 条")
assert(hits.allSatisfy { $0.snippet.contains("汪淼") }, "结果片段里应该含关键词")
assert(hits[0].chapterIndex == 0 && hits[0].occurrence == 0, "第一条命中定位不对")
assert(hits[5].occurrence == 5, "出现序号应该连续递增")
// 大小写不敏感 + 跨章
let mixed = Epub.search("台球", in: book.chapters)
assert(mixed.contains { $0.chapterIndex == 1 }, "第二章的词没搜到")
assert(Epub.search("绝对不存在的词ZZZ", in: book.chapters).isEmpty, "不存在的词不该有命中")
assert(Epub.search("   ", in: book.chapters).isEmpty, "空白查询不该有命中")

// MARK: 剩余时长估算
let minutes = Epub.readingMinutesPerChapter(book.chapters)
assert(minutes.count == 3, "每章都该有估算值")
assert(minutes[0] > minutes[1], "第一章字最多，估算时长该最长")
assert(minutes.allSatisfy { $0.isFinite && $0 >= 0 }, "估算值不能是 NaN 或负数")

// MARK: TXT 转书
let txtURL = tmp.appendingPathComponent("plain.txt")
let gbkText = (1...300).map { "这是第 \($0) 段纯文本内容，用来测试 TXT 转 EPUB。" }.joined(separator: "\n")
let gbk = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
try gbkText.data(using: gbk)!.write(to: txtURL)   // 故意用 GBK，测编码兜底
let txtCache = tmp.appendingPathComponent("txtcache")
let chapterCount = try TextBook.build(from: txtURL, into: txtCache, title: "纯文本书")
assert(chapterCount >= 1, "TXT 应该切出至少一章")
let txtBook = try Epub.parse(root: txtCache)
assert(txtBook.chapters.count == chapterCount, "TXT 转出来的 spine 章数不对")
assert(txtBook.title == "纯文本书", "TXT 书名不对：\(txtBook.title)")
let txtCh1 = try String(contentsOf: txtBook.chapters[0].url, encoding: .utf8)
assert(txtCh1.contains("这是第 1 段"), "GBK 编码的中文没正确读出来")
assert(!Epub.search("第 5 段", in: txtBook.chapters).isEmpty, "TXT 转出来的书应该能搜")

let novelURL = tmp.appendingPathComponent("novel.txt")
let longChapter = (1...700).map { "这是很长的一段正文内容，用来把一章撑到超过单页上限的长度，第 \($0) 行。" }.joined(separator: "\n")
try ["作品简介", "这是简介。", "第一卷 起点", "第一章 风起", "他说第一章节的内容很长。", "正文一。",
     "第2章雨落", "正文二。", "Chapter 3", "正文三。", "番外 旧事", longChapter].joined(separator: "\n")
    .write(to: novelURL, atomically: true, encoding: .utf8)
let novelCache = tmp.appendingPathComponent("novelcache")
let novelCount = try TextBook.build(from: novelURL, into: novelCache, title: "小说", layout: 1)
let novel = try Epub.parse(root: novelCache)
assert(novel.chapters.count == novelCount, "按标题分章后 spine 章数不对")
let novelTitles = novel.chapters.map(\.title)
assert(Array(novelTitles.dropFirst().prefix(4)) == ["第一卷 起点", "第一章 风起", "第2章雨落", "Chapter 3"],
       "TXT 章节标题没识别对：\(novelTitles)")
assert(novelTitles.suffix(2) == ["番外 旧事 (1/2)", "番外 旧事 (2/2)"], "超长章节应该拆成两页：\(novelTitles)")
let novelCh1 = try String(contentsOf: novel.chapters[2].url, encoding: .utf8)
assert(novelCh1.contains("他说第一章节的内容很长。") && novelCh1.contains("正文一。"), "正文里提到章节的句子不该被当成标题")
assert(TextBook.isChapterHeading("第十二回 大闹天宫") && TextBook.isChapterHeading("楔子") && TextBook.isChapterHeading("PART II"),
       "常见章节标题没认出来")
assert(!TextBook.isChapterHeading("第一节课上老师讲了很多") && !TextBook.isChapterHeading("前言不搭后语")
        && !TextBook.isChapterHeading("第一章就这样结束了。"), "普通句子被当成了章节标题")
let legacyCache = tmp.appendingPathComponent("novellegacy")
try TextBook.build(from: novelURL, into: legacyCache, title: "小说")
let legacyFirst = try String(contentsOf: Epub.parse(root: legacyCache).chapters[0].url, encoding: .utf8)
assert(legacyFirst.contains("<p>第一章 风起</p>") && legacyFirst.contains("<p>第2章雨落</p>"), "旧书的分章方式不能变")
assert(!TextBook.isChapterHeading("第二回合开始！") && !TextBook.isChapterHeading("第一章？你才写到第一章？")
        && !TextBook.isChapterHeading("book I had lent him") && !TextBook.isChapterHeading("chapter of his life was over"),
       "正文短句被当成了章节标题")
let tocURL = tmp.appendingPathComponent("toc.txt")
try (["目录"] + (1...5).map { "第\($0)章 标题\($0)" } + (1...5).flatMap { ["第\($0)章 标题\($0)", "第\($0)章 标题\($0)", "第\($0)章的正文。"] })
    .joined(separator: "\n").write(to: tocURL, atomically: true, encoding: .utf8)
let tocCache = tmp.appendingPathComponent("toccache")
let tocCount = try TextBook.build(from: tocURL, into: tocCache, title: "带目录的书", layout: 1)
assert(tocCount == 6, "书里自带的目录和重复标题不该变成空章节：\(tocCount)")
let tocFirst = try String(contentsOf: Epub.parse(root: tocCache).chapters[0].url, encoding: .utf8)
assert(tocFirst.contains("<p>第3章 标题3</p>"), "书里自带的目录应该留在开头那一页")
let plainCount = try TextBook.build(from: txtURL, into: tmp.appendingPathComponent("plainheaded"), title: "纯文本书", layout: 1)
assert(plainCount == chapterCount, "没有章节标题的 TXT 应该沿用按字数分章")

// MARK: HTML 实体解码（搜索口径要跟浏览器 DOM 一致）
let entityHTML = "<p>A&amp;B&nbsp;C</p><p>&lt;tag&gt;   多个   空白</p>"
let decoded = Epub.plainText(from: entityHTML)
assert(decoded.contains("A&B"), "&amp; 没解码：\(decoded)")
assert(decoded.contains("<tag>"), "&lt;&gt; 没解码：\(decoded)")
assert(!decoded.contains("&amp;") && !decoded.contains("&nbsp;"), "实体残留：\(decoded)")
assert(!decoded.contains("   "), "连续空白没折叠：\(decoded)")

// MARK: TXT 缓存被系统清掉后能自愈（不会拿 zip 解码器去解纯文本）
let txtBookURL = tmp.appendingPathComponent("selfheal.txt")
try "第一行\n第二行\n第三行".write(to: txtBookURL, atomically: true, encoding: .utf8)
let healCache = tmp.appendingPathComponent("healcache")
let healed1 = try Epub.open(fileURL: txtBookURL, cacheDir: healCache, title: "自愈测试")
assert(healed1.chapters.count >= 1, "TXT 第一次打开失败")
try fm.removeItem(at: healCache)                                     // 模拟系统清缓存
let healed2 = try Epub.open(fileURL: txtBookURL, cacheDir: healCache, title: "自愈测试")
assert(healed2.chapters.count >= 1, "缓存清掉后 TXT 打不开了")
assert(healed2.title == "自愈测试", "自愈后书名丢了：\(healed2.title)")
let splitText = "第一章 甲\n起点\n第二章 乙\n中途\n第三章 丙\n终点"
try splitText.write(to: txtBookURL, atomically: true, encoding: .utf8)
let replaced = try Epub.open(fileURL: txtBookURL, cacheDir: healCache, textLayout: 1)
assert(replaced.chapters.count == 3)
try fm.removeItem(at: replaced.chapters[1].url)
let repaired = try Epub.open(fileURL: txtBookURL, cacheDir: healCache, textLayout: 1)
assert(repaired.toc.map(\.title) == ["第一章 甲", "第二章 乙", "第三章 丙"])
assert(Epub.search("中途", in: repaired.chapters).map(\.chapterIndex) == [1])
let priorDigest = try ContentFingerprint.digest(of: txtBookURL)
let legacyStamp = ContentFingerprint.version(of: txtBookURL)!.split(separator: ":").prefix(5).joined(separator: ":") + ":1:"
let priorDate = try txtBookURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
try Data(splitText.replacingOccurrences(of: "中途", with: "途中").utf8).write(to: txtBookURL)
try fm.setAttributes([.modificationDate: priorDate], ofItemAtPath: txtBookURL.path)
func requireSourceMismatch(count: Int, digest: String?) throws {
    do {
        _ = try Epub.open(fileURL: txtBookURL, cacheDir: healCache, textLayout: 1,
                          expectedChapterCount: count, expectedDigest: digest)
        assertionFailure()
    } catch Epub.EpubError.sourceChanged {}
    assert(Epub.search("中途", in: repaired.chapters).map(\.chapterIndex) == [1])
}
try requireSourceMismatch(count: 3, digest: priorDigest)
try requireSourceMismatch(count: 3, digest: nil)
for stamp in ["", legacyStamp] {
    try Data(stamp.utf8).write(to: healCache.appendingPathComponent(".ok"))
    try requireSourceMismatch(count: 3, digest: nil)
}
try Data("第一章 新书".utf8).write(to: txtBookURL)
try requireSourceMismatch(count: 3, digest: try ContentFingerprint.digest(of: txtBookURL))
try splitText.replacingOccurrences(of: "中途", with: "途中").write(to: txtBookURL, atomically: true, encoding: .utf8)
let changed = try Epub.open(fileURL: txtBookURL, cacheDir: healCache, textLayout: 1)
assert(Epub.search("途中", in: changed.chapters).map(\.chapterIndex) == [1])
try fm.removeItem(at: txtBookURL)
let retained = try Epub.open(fileURL: txtBookURL, cacheDir: healCache, textLayout: 1)
assert(retained.chapters.count == 3)
try fm.removeItem(at: retained.chapters[1].url)
assert((try? Epub.open(fileURL: txtBookURL, cacheDir: healCache, textLayout: 1)) == nil)
assert(fm.fileExists(atPath: retained.chapters[2].url.path))
let longText = String(repeating: "甲", count: 6001)
try Data(longText.utf8).write(to: txtBookURL)
let converted = try Epub.open(fileURL: txtBookURL, cacheDir: healCache, textLayout: 2)
let oldVersion = ContentFingerprint.version(of: txtBookURL)!.split(separator: ":").prefix(5).joined(separator: ":")
try Data("\(oldVersion):2:".utf8).write(to: healCache.appendingPathComponent(".ok"))
for chapter in converted.chapters {
    let page = try String(contentsOf: chapter.url, encoding: .utf8)
    try page.replacingOccurrences(of: #"<body[^>]*>"#, with: "<body>", options: .regularExpression)
        .write(to: chapter.url, atomically: true, encoding: .utf8)
}
try Data(longText.utf8).write(to: txtBookURL, options: .atomic)
let migrated = try Epub.open(fileURL: txtBookURL, cacheDir: healCache, textLayout: 2, expectedChapterCount: 2)
assert(migrated.sourceDigest == converted.sourceDigest && migrated.chapters.count == 2)

// MARK: 损坏压缩包不该把内存吃爆（自报大小异常大时直接判损坏）
assert(Zip.ZipError.insufficientBookSpace.errorDescription == "Not enough storage to open this book.")
let bomb = tmp.appendingPathComponent("bomb.zip")
var bombBytes = try Data(contentsOf: epubURL)
// 把中央目录里第一个条目的"解压后大小"改成 3GB
if let cd = bombBytes.range(of: Data([0x50, 0x4b, 0x01, 0x02])) {
    let sizeAt = cd.lowerBound + 24
    if sizeAt + 4 <= bombBytes.endIndex {
        bombBytes.replaceSubrange(sizeAt..<(sizeAt + 4), with: Data([0x00, 0x00, 0x00, 0xC0]))
        try bombBytes.write(to: bomb)
        let bombOut = tmp.appendingPathComponent("bombout")
        do {
            try Zip.extract(bomb, to: bombOut)
            assertionFailure("oversized EPUB entries must be rejected before extraction")
        } catch {
            assert(!FileManager.default.fileExists(atPath: bombOut.path), "invalid EPUB must not leave partial output")
        }
    }
}

// MARK: 章节编码统一成 UTF-8（中文系统下 WebView 会把没写 charset 的 .html 当 GBK 读）
let encSrc = tmp.appendingPathComponent("encsrc")
let sample = "1992年春天开始，测试编码。"
func encWrite(_ rel: String, _ data: Data) throws {
    let url = encSrc.appendingPathComponent(rel)
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
}
try encWrite("mimetype", Data("application/epub+zip".utf8))
try encWrite("META-INF/container.xml", Data("""
<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="c.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
""".utf8))
try encWrite("c.opf", Data("""
<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>编码</dc:title></metadata><manifest>
<item id="a" href="a.html" media-type="application/xhtml+xml"/>
<item id="b" href="b.xhtml" media-type="application/xhtml+xml"/>
<item id="c" href="c.html" media-type="application/xhtml+xml"/>
</manifest><spine><itemref idref="a"/><itemref idref="b"/><itemref idref="c"/></spine></package>
""".utf8))
// a：用户截图那种，.html 不写编码、存的 UTF-8
try encWrite("a.html", Data("<!DOCTYPE html><html><head><title>a</title></head><body><p>\(sample)</p></body></html>".utf8))
// b：声明 gb2312，实际存 UTF-8
try encWrite("b.xhtml", Data("<?xml version=\"1.0\" encoding=\"gb2312\"?><html xmlns=\"http://www.w3.org/1999/xhtml\"><body><p>\(sample)</p></body></html>".utf8))
// c：真 GBK，声明也是 gbk
try encWrite("c.html", "<html><head><meta http-equiv=\"Content-Type\" content=\"text/html; charset=gbk\"/></head><body><p>\(sample)</p></body></html>"
    .data(using: TextEncoding.gb18030)!)
let encEpub = tmp.appendingPathComponent("enc.epub")
let encZip = Process()
encZip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
encZip.currentDirectoryURL = encSrc
encZip.arguments = ["-qrX", encEpub.path, "."]
try encZip.run()
encZip.waitUntilExit()
let encCache = tmp.appendingPathComponent("enccache")
func checkUTF8Chapters(_ book: Epub, _ label: String) throws {
    for ch in book.chapters {
        let html = try String(contentsOf: ch.url, encoding: .utf8)   // 必须是合法 UTF-8
        assert(html.contains(sample), "\(label)：\(ch.url.lastPathComponent) 正文没按正确编码转出来")
        assert(html.contains(#"<meta charset="utf-8"/>"#), "\(label)：\(ch.url.lastPathComponent) 没写 utf-8 声明")
        assert(!html.lowercased().contains("gb2312") && !html.lowercased().contains("charset=gbk"),
               "\(label)：\(ch.url.lastPathComponent) 旧的 GBK 声明没去掉")
    }
}
let encBook = try Epub.open(fileURL: encEpub, cacheDir: encCache)
try checkUTF8Chapters(encBook, "新导入")
let aHTML = try String(contentsOf: encBook.chapters[0].url, encoding: .utf8)
assert(aHTML.hasPrefix("<!DOCTYPE html>"), "meta 不能插到 DOCTYPE 前面")
assert(!Epub.search("春天", in: encBook.chapters).isEmpty, "转码后应该能搜到中文")
// 老版本留下的缓存：解过包但没转码、没有 .utf8 标记，下次打开要自动修好
let oldCache = tmp.appendingPathComponent("oldcache")
try Zip.extract(encEpub, to: oldCache)
fm.createFile(atPath: oldCache.appendingPathComponent(".ok").path, contents: nil)
try checkUTF8Chapters(try Epub.open(fileURL: encEpub, cacheDir: oldCache, expectedChapterCount: 3), "老缓存")

// TXT：整体 UTF-8、中间夹一个坏字节，不能整篇被当成 GBK 读成乱码
let badTxt = tmp.appendingPathComponent("bad.txt")
var badBytes = Data(String(repeating: sample + "\n", count: 20).utf8)
badBytes.insert(0xFF, at: badBytes.count / 2)
try badBytes.write(to: badTxt)
let badBook = try Epub.open(fileURL: badTxt, cacheDir: tmp.appendingPathComponent("badtxt"), title: "坏字节")
let badText = try String(contentsOf: badBook.chapters[0].url, encoding: .utf8)
assert(badText.contains(sample), "夹坏字节的 UTF-8 TXT 读成乱码了")
// 老版本转出来的 TXT 缓存（没有 .utf8 标记）要重转
let staleTxtCache = tmp.appendingPathComponent("badtxt")
try fm.removeItem(at: staleTxtCache.appendingPathComponent(Epub.utf8Marker))
try "旧乱码".write(to: badBook.chapters[0].url, atomically: true, encoding: .utf8)
let rebuilt = try Epub.open(fileURL: badTxt, cacheDir: staleTxtCache, title: "坏字节")
let rebuiltText = try String(contentsOf: rebuilt.chapters[0].url, encoding: .utf8)
assert(rebuiltText.contains(sample), "老 TXT 缓存没重转")
for layout in [0, 1] {
    let oldText = try Epub.open(fileURL: badTxt, cacheDir: staleTxtCache, title: "坏字节", textLayout: layout)
    try fm.removeItem(at: staleTxtCache.appendingPathComponent(Epub.utf8Marker))
    try Data().write(to: staleTxtCache.appendingPathComponent(".ok"))
    try Data("<html><body>旧乱码</body></html>".utf8).write(to: oldText.chapters[0].url)
    let updated = try Epub.open(fileURL: badTxt, cacheDir: staleTxtCache, title: "坏字节", textLayout: layout,
                                expectedChapterCount: oldText.chapters.count)
    assert(Epub.search("春天", in: updated.chapters).count == 20)
}

// MARK: 没有目录时用章节自己的标题当章名
let headURL = tmp.appendingPathComponent("head.xhtml")
try "<html><body><h2 class=\"t\">第三章 <em>归来</em></h2><p>正文</p></body></html>".write(to: headURL, atomically: true, encoding: .utf8)
assert(Epub.headingTitle(of: headURL, bookTitle: "某书") == "第三章 归来", "章节标题没取到")
try "<html><body><h1>某书 (2/9)</h1></body></html>".write(to: headURL, atomically: true, encoding: .utf8)
assert(Epub.headingTitle(of: headURL, bookTitle: "某书") == nil, "TXT 转出来的「书名 (2/9)」不该当章名")

// MARK: 朗读用的段落切分（锁屏跨章时不靠 WebView）
let paraHTML = """
<html><head><title>标题不念</title><style>p { color: red; }</style></head><body>
<h1>第一章</h1><p>第一段，
源码里折了行。</p><div><p>嵌套&amp;段落</p></div>第三行<br/>第四行<script>var x = 1;</script>
</body></html>
"""
let paras = Epub.paragraphs(from: paraHTML)
assert(paras == ["第一章", "第一段， 源码里折了行。", "嵌套&段落", "第三行", "第四行"], "段落切分不对：\(paras)")
// 中文书常见的引号、破折号、省略号实体要解开，不然朗读会念出「and ldquo」，搜索也对不上
let ent = Epub.plainText(from: "<p>&ldquo;你好&rdquo;&mdash;&hellip;&#8220;甲&#x201D;&#12288;乙 &amp;lt; &unknown;</p>").trimmingCharacters(in: .whitespaces)
assert(ent == "\u{201C}你好\u{201D}\u{2014}\u{2026}\u{201C}甲\u{201D} 乙 &lt; &unknown;", "实体解码不对：\(ent)")

func unpacked(_ name: String, metadata: String = "", manifest: String, spine: String,
              files: [String: Data]) throws -> URL {
    let root = tmp.appendingPathComponent(name)
    var all = files
    all["META-INF/container.xml"] = Data("""
    <?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
    """.utf8)
    all["content.opf"] = Data("""
    <?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>\(name)</dc:title>\(metadata)</metadata><manifest>\(manifest)</manifest><spine>\(spine)</spine></package>
    """.utf8)
    all[".ok"] = Data()
    for (rel, data) in all {
        let url = root.appendingPathComponent(rel)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
    return root
}
let plainPage = Data("<html><head><title>t</title></head><body><p>正文</p></body></html>".utf8)
let pageItem = #"<item id="p" href="p.xhtml" media-type="application/xhtml+xml"/>"#
let noBook = tmp.appendingPathComponent("unused.epub")

let template = Data(#"<html><body><img src="page.png"/></body></html>"#.utf8)
let pictureRoot = try unpacked("picture", manifest: pageItem + #"<item id="i" href="page.png" media-type="image/png"/>"#,
                               spine: #"<itemref idref="p"/>"#, files: ["p.xhtml": template, "page.png": Data("旧图".utf8)])
let pictureSource = tmp.appendingPathComponent("picture.epub")
let newPicture = tmp.appendingPathComponent("other.png")
try Data("新图".utf8).write(to: newPicture)
try Zip.createStored(entries: ["META-INF/container.xml", "content.opf", "p.xhtml"].map {
    (source: pictureRoot.appendingPathComponent($0), name: $0)
} + [(source: newPicture, name: "page.png")], to: pictureSource)
do {
    _ = try Epub.open(fileURL: pictureSource, cacheDir: pictureRoot, expectedChapterCount: 1)
    assertionFailure()
} catch Epub.EpubError.sourceChanged {}
assert((try? Data(contentsOf: pictureRoot.appendingPathComponent("page.png"))) == Data("旧图".utf8))

for (reserved, href) in [(".ok", "%2Eok"), (".utf8", "folder/../.%75tf8")] {
    let root = try unpacked("reserved" + reserved,
                            manifest: pageItem.replacingOccurrences(of: "p.xhtml", with: href),
                            spine: #"<itemref idref="p"/>"#, files: [:])
    let page = root.appendingPathComponent(reserved)
    try plainPage.write(to: page)
    let archive = tmp.appendingPathComponent("reserved" + reserved + ".epub")
    try Zip.createStored(entries: ["META-INF/container.xml", "content.opf", reserved].map {
        (source: root.appendingPathComponent($0), name: $0)
    }, to: archive)
    do {
        _ = try Epub.open(fileURL: archive, cacheDir: tmp.appendingPathComponent("cache" + reserved))
        assertionFailure()
    } catch Epub.EpubError.invalidPackage {}
    assert((try? Epub.parse(root: root)) == nil)
    assert((try? Data(contentsOf: page)) == plainPage)
}

let auxItem = #"<item id="aux" href="extra.xhtml" media-type="application/xhtml+xml"/>"#
let optionalRef = #"<itemref idref="aux" linear="no"/>"#
let mainRef = #"<itemref idref="p"/>"#
let auxRoot = try unpacked("nonlinear", manifest: auxItem + pageItem,
                           spine: optionalRef + mainRef, files: ["p.xhtml": plainPage])
let auxURL = tmp.appendingPathComponent("nonlinear.epub")
let auxFiles = ["META-INF/container.xml", "content.opf", "p.xhtml"].map {
    (source: auxRoot.appendingPathComponent($0), name: $0)
}
try Zip.createStored(entries: auxFiles, to: auxURL)
let auxCache = tmp.appendingPathComponent("nonlinear-cache")
let aux = try Epub.open(fileURL: auxURL, cacheDir: auxCache)
assert(aux.chapters.map(\.url.lastPathComponent) == ["p.xhtml"])
let extraPage = auxRoot.appendingPathComponent("extra.xhtml")
try plainPage.write(to: extraPage)
let fullURL = tmp.appendingPathComponent("full.epub")
try Zip.createStored(entries: auxFiles + [(source: extraPage, name: "extra.xhtml")], to: fullURL)
let fullAux = try Epub.open(fileURL: fullURL, cacheDir: auxCache)
assert(fullAux.chapters.map(\.url.lastPathComponent) == ["extra.xhtml", "p.xhtml"])
try fm.removeItem(at: fullAux.chapters[0].url)
let healedAux = try Epub.open(fileURL: fullURL, cacheDir: auxCache)
assert(healedAux.toc.map(\.chapterIndex) == [0, 1])
assert(healedAux.chapters.map(\.url.lastPathComponent) == ["extra.xhtml", "p.xhtml"])
let missingMain = tmp.appendingPathComponent("missing-main.epub")
try Zip.createStored(entries: Array(auxFiles.prefix(2)) + [(source: extraPage, name: "extra.xhtml")], to: missingMain)
let failedCache = tmp.appendingPathComponent("missing-main-cache")
let beforeFailure = try fm.contentsOfDirectory(atPath: tmp.path).sorted()
do {
    _ = try Epub.open(fileURL: missingMain, cacheDir: failedCache)
    assertionFailure()
} catch Epub.EpubError.invalidPackage {}
let afterFailure = try fm.contentsOfDirectory(atPath: tmp.path).sorted()
assert(beforeFailure == afterFailure)
try fm.removeItem(at: auxRoot.appendingPathComponent("p.xhtml"))
let publicRoot = auxRoot.standardizedFileURL
let privateRoot = URL(fileURLWithPath: "/private" + publicRoot.path, isDirectory: true)
for root in [publicRoot, privateRoot] where fm.fileExists(atPath: root.path) {
    do {
        _ = try Epub.parse(root: root)
        assertionFailure()
    } catch Epub.EpubError.invalidPackage {}
}

let streamed = tmp.appendingPathComponent("streamed.epub")
let streamZip = Process()
streamZip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
streamZip.currentDirectoryURL = src
streamZip.arguments = ["-qrX", "-fd", streamed.path, "."]
try streamZip.run()
streamZip.waitUntilExit()
assert(streamZip.terminationStatus == 0, "zip -fd 打包失败")
var streamedBytes = try Data(contentsOf: streamed)
assert(streamedBytes.range(of: Data([0x50, 0x4b, 0x07, 0x08])) != nil, "样本应带 data descriptor")
let streamedBook = try Epub.open(fileURL: streamed, cacheDir: tmp.appendingPathComponent("streamedcache"))
assert(streamedBook.chapters.count == 3, "带 data descriptor 的 EPUB 章数错了")
let streamedCh1 = try String(contentsOf: streamedBook.chapters[0].url, encoding: .utf8)
assert(streamedCh1.components(separatedBy: "汪淼").count - 1 == 400, "带 data descriptor 的条目解压不完整")
let streamedName = streamedBytes.range(of: Data("mimetype".utf8))!
streamedBytes[streamedName.upperBound + Int(streamedBytes[streamedName.lowerBound - 2])] ^= 0xFF
let brokenStream = tmp.appendingPathComponent("streamed-broken.epub")
try streamedBytes.write(to: brokenStream)
assert((try? Zip.extract(brokenStream, to: tmp.appendingPathComponent("streamed-broken-out"))) == nil,
       "带 data descriptor 的条目内容损坏时仍要拒绝")

let outside = tmp.appendingPathComponent("outside.html")
try plainPage.write(to: outside)
let escapeRoot = try unpacked("escape", manifest: pageItem + """
<item id="x" href="../outside.html" media-type="application/xhtml+xml"/>
<item id="cov" href="../outside.html" media-type="image/png" properties="cover-image"/>
<item id="ncx" href="../outside.html" media-type="application/x-dtbncx+xml"/>
""", spine: #"<itemref idref="x"/><itemref idref="p"/>"#, files: ["p.xhtml": plainPage])
let escapeBook = try Epub.open(fileURL: noBook, cacheDir: escapeRoot)
assert(escapeBook.chapters.map(\.url.lastPathComponent) == ["p.xhtml"], "指向解包目录外的章节必须跳过")
assert(escapeBook.coverURL == nil, "指向解包目录外的封面必须丢弃")
let outsideAfter = try Data(contentsOf: outside)
assert(outsideAfter == plainPage, "解包目录外的文件被改写了")
let escapeContainer = try unpacked("escape2", manifest: pageItem, spine: #"<itemref idref="p"/>"#,
                                   files: ["p.xhtml": plainPage])
try fm.copyItem(at: escapeContainer.appendingPathComponent("content.opf"), to: tmp.appendingPathComponent("outer.opf"))
try Data(#"<container><rootfiles><rootfile full-path="../outer.opf"/></rootfiles></container>"#.utf8)
    .write(to: escapeContainer.appendingPathComponent("META-INF/container.xml"))
assert((try? Epub.parse(root: escapeContainer)) == nil, "container.xml 指向解包目录外的 OPF 必须拒绝")

let ctrlTxt = tmp.appendingPathComponent("ctrl.txt")
try "第一段\u{01}坏字符\n第二段\u{1A}\n第三段\u{08}完\u{FFFE}".write(to: ctrlTxt, atomically: true, encoding: .utf8)
let ctrlBook = try Epub.open(fileURL: ctrlTxt, cacheDir: tmp.appendingPathComponent("ctrlcache"), title: "控制\u{1B}字符")
let ctrlData = try Data(contentsOf: ctrlBook.chapters[0].url)
assert(XMLParser(data: ctrlData).parse(), "带控制字符的 TXT 转出的章节不是合法 XML")
let ctrlText = String(decoding: ctrlData, as: UTF8.self)
assert(ctrlText.components(separatedBy: "<p>").count - 1 == 3, "带控制字符的 TXT 段落数不对")
assert(ctrlText.contains("<p>第一段坏字符</p>") && ctrlText.contains("<p>第三段完</p>"), "控制字符没去干净")
assert(ctrlBook.title == "控制字符", "书名里的控制字符没去掉：\(ctrlBook.title)")

let styledPage = "<?xml version=\"1.0\" encoding=\"gbk\"?>\n<?xml-stylesheet href=\"style.css\" type=\"text/css\"?>\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>t</title></head><body><p>x</p></body></html>"
let styledFixed = TextEncoding.declaringUTF8(styledPage)
assert(styledFixed.hasPrefix(#"<?xml version="1.0" encoding="utf-8"?>"#), "XML 声明没改成 utf-8")
assert(styledFixed.contains(#"<?xml-stylesheet href="style.css" type="text/css"?>"#), "xml-stylesheet 处理指令被改掉了")
assert(styledFixed.components(separatedBy: "<?xml version").count - 1 == 1, "不能出现第二条 XML 声明")
assert(XMLParser(data: Data(styledFixed.utf8)).parse(), "带处理指令的章节转码后不是合法 XML")
assert(Array(TextEncoding.declaringUTF8("\u{FEFF}<?xml version='1.0' encoding='gbk'?><html/>").unicodeScalars.prefix(5))
        == Array("<?xml".unicodeScalars), "带 BOM 的 XML 声明没识别")

let searchPage = tmp.appendingPathComponent("search.xhtml")
try "<html><head><title>甘道夫传</title></head><body><p><span>甘</span>道夫来了，这是<b>重点</b>内容。</p><p>甘道夫走了，重点内容结束。</p></body></html>"
    .write(to: searchPage, atomically: true, encoding: .utf8)
let searchChapters = [Epub.Chapter(title: "s", url: searchPage)]
assert(Epub.search("甘道夫", in: searchChapters).map(\.occurrence) == [0, 1], "<title> 不算命中，被行内标签切开的词要算")
assert(Epub.search("重点内容", in: searchChapters).count == 2, "跨 <b> 的词应该能搜到")
let hiddenPage = """
<p>甲<span hidden><span>秘密</span>秘密</span>乙<script>秘密</script>丙<style>秘密</style>丁</p>
<div style="display: none"><p>秘密</p></div><p aria-hidden="TRUE">秘密</p>
<p>co&shy;op&#173;erate<span style="visibility:hidden">秘密</span><br style="display:none"/>正文</p>
<p><span title="a hidden word">目标</span><span style="font-family:'Song';display:none">秘密</span></p>
<p style="visibility:hidden">秘密<span style="visibility:visible">可见</span>秘密</p>
<p style="display:none"><span style="visibility:visible">秘密</span></p>
<p hidden><span style="visibility:visible">秘密</span></p>
<p aria-hidden="true"><span style="visibility:visible">秘密</span></p>
"""
assert(Epub.plainText(from: hiddenPage, tagReplacement: "").contains("甲乙丙丁"))
assert(!Epub.plainText(from: hiddenPage, tagReplacement: "").contains("秘密"))
assert(Epub.paragraphs(from: hiddenPage) == ["甲乙 丙 丁", "cooperate", "正文", "目标", "可见"])
try Data(hiddenPage.utf8).write(to: searchPage)
assert(Epub.search("目标", in: searchChapters).count == 1)
assert(Epub.search("可见", in: searchChapters).count == 1)
assert(Epub.search("秘密", in: searchChapters).isEmpty)
let styledSpeech = """
<style>.concealed{visibility:hidden} .omit {display:none}</style>
<div class="concealed">暗<span>暗</span><span style="visibility:visible">可见</span>暗</div>
<p>甲<span style="visibility:hidden">暗</span><span style="visibility:collapse">暗</span>乙<br style="display:none"/>丙</p>
<div class="omit"><span style="visibility:visible">暗</span></div>
"""
assert(Epub.paragraphs(from: styledSpeech) == ["可见", "甲乙", "丙"])
assert(Epub.search("纯文本书", in: txtBook.chapters).count == txtBook.chapters.count,
       "TXT 书搜书名：每章只有正文标题那一处，<title> 不算")
assert(SearchJump(query: "a", occurrence: 0) != SearchJump(query: "a", occurrence: 0), "同一条结果连点两次也要能再跳")

let big5 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
    CFStringEncoding(CFStringEncodings.big5.rawValue)))
let hansText = String(repeating: "汪淼看着那个倒计时，心里一阵发紧。“这不可能，”他说，“物理学从来就没有存在过。”\n", count: 30)
let hantText = String(repeating: "這是一本繁體中文小說，講述一個發生在臺灣的故事。「妳還記得嗎？」他問道。\n", count: 30)
let englishText = String(repeating: "\u{201C}It\u{2019}s a test,\u{201D} she said \u{2014} \u{201C}don\u{2019}t worry about the caf\u{E9}.\u{201D}\n", count: 30)
let japaneseText = String(repeating: "吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。\n", count: 30)
let encodingCases: [(String, String, String.Encoding)] = [
    ("GBK", hansText, gbk),
    ("GBK 短文本", sample, gbk),
    ("GB18030 四字节", hansText + "𠀀㐀😀\n", gbk),
    ("GBK 存繁体", hantText, gbk),
    ("GBK 存繁体短文本", "處。", gbk),
    ("UTF-8", hansText, .utf8),
    ("Big5", hantText, big5),
    ("CP1252", englishText, .windowsCP1252),
    ("Shift-JIS", japaneseText, .shiftJIS),
]
for (label, text, encoding) in encodingCases {
    let encoded = text.data(using: encoding)!
    assert(TextEncoding.decode(encoded) == text, "\(label) 解码错了")
}
let big5Txt = tmp.appendingPathComponent("big5.txt")
try hantText.data(using: big5)!.write(to: big5Txt)
let big5Book = try Epub.open(fileURL: big5Txt, cacheDir: tmp.appendingPathComponent("big5cache"), title: "繁體")
let big5Chapter = try String(contentsOf: big5Book.chapters[0].url, encoding: .utf8)
assert(big5Chapter.contains("這是一本繁體中文小說"), "Big5 TXT 读成乱码了")

let svgBytes = Data("<?xml version=\"1.0\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\"><text>封面</text></svg>".utf8)
let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data((0..<512).map { UInt8($0 % 256) })
let imageRoot = try unpacked("imagespine", manifest: pageItem + """
<item id="s" href="cover.svg" media-type="image/svg+xml"/><item id="j" href="p1.jpg" media-type="image/jpeg"/>
""", spine: #"<itemref idref="s"/><itemref idref="p"/><itemref idref="j"/>"#,
                             files: ["p.xhtml": plainPage, "cover.svg": svgBytes, "p1.jpg": jpegBytes])
let imageBook = try Epub.open(fileURL: noBook, cacheDir: imageRoot)
assert(imageBook.chapters.count == 3, "spine 里的图片页不能丢")
let svgAfter = try Data(contentsOf: imageRoot.appendingPathComponent("cover.svg"))
let jpegAfter = try Data(contentsOf: imageRoot.appendingPathComponent("p1.jpg"))
let pageAfter = try String(contentsOf: imageRoot.appendingPathComponent("p.xhtml"), encoding: .utf8)
assert(svgAfter == svgBytes, "spine 里的 SVG 被改写了")
assert(jpegAfter == jpegBytes, "spine 里的图片被改写了")
assert(pageAfter.contains(#"<meta charset="utf-8"/>"#), "普通章节仍要统一编码")

let nestedNCX = NCXParser.parse(Data("""
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/"><docTitle><text>书</text></docTitle><navMap>
<navPoint id="a"><navLabel><text>第一卷 风起</text></navLabel><content src="part1.xhtml"/>
<navPoint id="b"><navLabel><text>第一章</text></navLabel><content src="ch1.xhtml"/></navPoint>
<navPoint id="c"><navLabel><text>第二章</text></navLabel><content src="ch2.xhtml"/></navPoint>
</navPoint>
<navPoint id="d"><navLabel><text>后记</text></navLabel><content src="end.xhtml"/></navPoint>
</navMap></ncx>
""".utf8))
assert(nestedNCX.map(\.href) == ["part1.xhtml", "ch1.xhtml", "ch2.xhtml", "end.xhtml"], "多级目录条目不全：\(nestedNCX)")
assert(nestedNCX.first { $0.href == "part1.xhtml" }?.title == "第一卷 风起", "上级目录标题丢了")

let tocItems = pageItem + """
<item id="a" href="A/part%201.xhtml" media-type="application/xhtml+xml"/>
<item id="b" href="B/part%201.xhtml" media-type="application/xhtml+xml"/>
"""
let tocSpine = #"<itemref idref="a"/><itemref idref="p"/><itemref idref="b"/>"#
let tocPage = Data("<html><body><p id='一'>正文</p><p id='two'>正文</p></body></html>".utf8)
let tocPages = ["A/part 1.xhtml": tocPage, "B/part 1.xhtml": tocPage,
                "p.xhtml": Data("<html><body><h1>插页</h1></body></html>".utf8)]
let navDocument = Data("""
<html><body><nav type="toc">
<a href="../A/part%201.xhtml#%E4%B8%80">第一节</a>
<a href="../A/part%201.xhtml#two">第二节</a>
<a href="../B/part%201.xhtml">第三节</a>
<a href="https://example.invalid/part%201.xhtml">外链</a>
</nav></body></html>
""".utf8)
let ncxDocument = Data("""
<ncx><navMap>
<navPoint><navLabel><text>第一节</text></navLabel><content src="../A/part%201.xhtml#%E4%B8%80"/>
<navPoint><navLabel><text>第二节</text></navLabel><content src="../A/part%201.xhtml#two"/></navPoint></navPoint>
<navPoint><navLabel><text>第三节</text></navLabel><content src="../B/part%201.xhtml"/></navPoint>
</navMap></ncx>
""".utf8)
for (path, entry, xml) in [
    ("toc/nav.xhtml", #"<item id="nav" href="toc/nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>"#, navDocument),
    ("sub/menu.xhtml", #"<item id="nav" href="sub/menu.xhtml" media-type="application/xhtml+xml" properties="nav"/>"#,
     Data(String(decoding: navDocument, as: UTF8.self).replacingOccurrences(of: "../", with: "")
         .replacingOccurrences(of: "<html>", with: #"<html><head><base href="../"/></head>"#).utf8)),
    ("toc/book.ncx", #"<item id="ncx" href="toc/book.ncx" media-type="application/x-dtbncx+xml"/>"#, ncxDocument)
] {
    var pages = tocPages
    pages[path] = xml
    let root = try unpacked("mixed-" + path, manifest: tocItems + entry, spine: tocSpine, files: pages)
    let indexed = try Epub.parse(root: root)
    assert(indexed.chapters.map(\.title) == ["第一节 – 第二节", "插页", "第三节"])
    assert(indexed.toc.map(\.title) == ["第一节", "第二节", "插页", "第三节"])
    assert(indexed.toc.map(\.chapterIndex) == [0, 0, 1, 2])
    assert(indexed.toc.map(\.anchor) == ["一", "two", nil, nil])
}

let pngBytes = Data(base64Encoded: pngBase64)!
let coverPNG = #"<item id="img1" href="images/cover.png" media-type="image/png"/>"#
let coverCases: [(String, String, String, String?)] = [
    ("content 写的是 href", #"<meta name="cover" content="images/cover.png"/>"#, coverPNG, "cover.png"),
    ("content 指向封面页", #"<meta name="cover" content="coverpage"/>"#,
     coverPNG + #"<item id="coverpage" href="cover.xhtml" media-type="application/xhtml+xml"/>"#, "cover.png"),
    ("没有声明，按名字找", "", coverPNG + #"<item id="back" href="images/backcover.png" media-type="image/png"/>"#, "cover.png"),
    ("SVG 不能当封面", "", coverPNG + #"<item id="svg" href="cover.svg" media-type="image/svg+xml" properties="cover-image"/>"#, "cover.png"),
    ("没有封面", "", #"<item id="img1" href="images/map.png" media-type="image/png"/>"#, nil),
    ("目录不能当封面", "", #"<item id="cov" href="images" media-type="image/png" properties="cover-image"/>"#, nil),
]
for (index, (label, metadata, items, expected)) in coverCases.enumerated() {
    let root = try unpacked("cover\(index)", metadata: metadata, manifest: pageItem + items, spine: #"<itemref idref="p"/>"#,
                            files: ["p.xhtml": plainPage, "cover.xhtml": plainPage, "cover.svg": svgBytes,
                                    "images/cover.png": pngBytes, "images/backcover.png": pngBytes, "images/map.png": pngBytes])
    let found = try Epub.parse(root: root).coverURL?.lastPathComponent
    assert(found == expected, "封面（\(label)）不对：\(found ?? "nil")")
}

func encryption(_ uri: String) -> Data {
    Data("""
    <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#"><enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/><enc:CipherData><enc:CipherReference URI="\(uri)"/></enc:CipherData></enc:EncryptedData></encryption>
    """.utf8)
}
let spacedItem = #"<item id="p" href="Text/ch%201.xhtml" media-type="application/xhtml+xml"/>"#
let drmRoot = try unpacked("drm", manifest: spacedItem, spine: #"<itemref idref="p"/>"#,
                           files: ["Text/ch 1.xhtml": plainPage, "META-INF/encryption.xml": encryption("Text/ch%201.xhtml")])
do {
    _ = try Epub.open(fileURL: noBook, cacheDir: drmRoot)
    assertionFailure("章节被加密的 EPUB 必须拒绝")
} catch Epub.EpubError.drmProtected {
    let drmChapter = try Data(contentsOf: drmRoot.appendingPathComponent("Text/ch 1.xhtml"))
    assert(drmChapter == plainPage, "被拒绝的书不该再改写章节")
}
let fontRoot = try unpacked("fontobf", manifest: spacedItem, spine: #"<itemref idref="p"/>"#,
                            files: ["Text/ch 1.xhtml": plainPage, "Fonts/f.otf": jpegBytes,
                                    "META-INF/encryption.xml": encryption("Fonts/f.otf")])
let fontBook = try Epub.open(fileURL: noBook, cacheDir: fontRoot)
assert(fontBook.chapters.count == 1, "只做字体混淆的书不能拦")

let raceCache = tmp.appendingPathComponent("racecache")
DispatchQueue.concurrentPerform(iterations: 8) { _ in
    let opened = try? Epub.open(fileURL: epubURL, cacheDir: raceCache)
    assert(opened?.chapters.map(\.title) == book.chapters.map(\.title))
}
let raceBook = try Epub.parse(root: raceCache)
let raceFiles = try fm.subpathsOfDirectory(atPath: raceCache.path).count
let cacheFiles = try fm.subpathsOfDirectory(atPath: cache.path).count
assert(raceBook.chapters.count == 3, "并发打开后缓存坏了")
assert(raceFiles == cacheFiles, "并发打开后缓存文件不全")
let raceVersion = ContentFingerprint.version(of: raceBook.chapters[0].url)
let ninth = try Epub.open(fileURL: epubURL, cacheDir: raceCache)
assert(raceVersion != nil && raceVersion == ContentFingerprint.version(of: ninth.chapters[0].url))

print("✅ 全部通过：解压 / EPUB 元数据 / spine 章节 / nav 目录 / 封面 / 缓存复用 / 路径穿越防护 / 书内搜索 / 时长估算 / TXT 转书 / 实体解码 / TXT 缓存自愈 / 超大条目防护 / 章节编码统一 UTF-8 / 朗读段落切分 / 章名兜底 / data descriptor / 书内路径越界防护 / TXT 控制字符 / 处理指令 / 搜索口径 / 编码识别 / spine 图片 / 多级目录 / 封面兜底 / DRM 识别 / 并发打开")
