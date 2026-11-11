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
let again = try Epub.open(fileURL: epubURL, cacheDir: cache)
assert(again.chapters.count == 3, "缓存复用后章数错了")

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
try checkUTF8Chapters(try Epub.open(fileURL: encEpub, cacheDir: oldCache), "老缓存")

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

print("✅ 全部通过：解压 / EPUB 元数据 / spine 章节 / nav 目录 / 封面 / 缓存复用 / 路径穿越防护 / 书内搜索 / 时长估算 / TXT 转书 / 实体解码 / TXT 缓存自愈 / 超大条目防护 / 章节编码统一 UTF-8 / 朗读段落切分 / 章名兜底")
