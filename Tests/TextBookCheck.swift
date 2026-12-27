import Foundation

@main
struct TextBookCheck {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("txt-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("book.txt")
        let cache = root.appendingPathComponent("cache")
        func open(_ layout: Int) throws -> Epub {
            try Epub.open(fileURL: source, cacheDir: cache, title: "书名", textLayout: layout)
        }

        for blank in ["", "\n \t　\r\n", "\u{FEFF}\u{00}\u{1B}\u{FFFE}"] {
            try Data(blank.utf8).write(to: source)
            do {
                _ = try open(2)
                preconditionFailure("empty text should be rejected")
            } catch Epub.EpubError.noSpine {}
            precondition(!fm.fileExists(atPath: cache.path))
        }
        let big5 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.big5.rawValue)))
        for encoding in [big5, TextEncoding.gb18030] {
            for text in ["你好世界", "第1章\n正文\n第2章\n結束", "這是繁體中文。", "測試", "添加"] {
                let encoded = text.data(using: encoding)!
                precondition(TextEncoding.decode(encoded) == text)
            }
        }
        let collision = "代刚".data(using: TextEncoding.gb18030)!
        precondition(collision == "測試".data(using: big5))
        try collision.write(to: source, options: .atomic)
        for layout in [0, 1, 2, 1] {
            let book = try open(layout)
            let html = try String(contentsOf: book.chapters[0].url, encoding: .utf8)
            precondition(html.contains(layout == 2 ? "<p>測試</p>" : "<p>代刚</p>"))
        }
        for (encoding, body) in [(TextEncoding.gb18030, "代刚"), (big5, "測試")] {
            let lines = Array(repeating: body, count: 4)
            let text = (["第1章"] + lines + ["第2章"] + lines).joined(separator: "\n")
            let data = text.data(using: encoding)!
            precondition(TextEncoding.decode(data) == text)
            try data.write(to: source, options: .atomic)
            for layout in encoding == big5 ? [2] : [0, 1, 2] {
                let count = try TextBook.build(from: source, into: cache, title: "书名", layout: layout)
                let book = try open(layout)
                precondition(book.chapters.count == count && count == (layout == 0 ? 1 : 2))
                if layout != 0 { precondition(book.chapters.map(\.title) == ["第1章", "第2章"]) }
                let expected = Array(repeating: 0, count: 4) + Array(repeating: count - 1, count: 4)
                precondition(Epub.search(body, in: book.chapters).map(\.chapterIndex) == expected)
            }
        }
        try "第1章\n正文\n第2章\n結束".data(using: big5)!.write(to: source)
        let novel = try open(2)
        precondition(novel.chapters.map(\.title) == ["第1章", "第2章"])
        precondition(Epub.search("結束", in: novel.chapters).first?.chapterIndex == 1)

        let boundary = String(repeating: "甲", count: 499) + "目标" + String(repeating: "乙", count: 100)
        let spaced = String(repeating: "c", count: 498) + "a b 👩🏽‍🔬&<下文>"
        try Data("\(boundary)\n\(spaced)".utf8).write(to: source, options: .atomic)
        let joined = try open(2)
        precondition(Epub.search("目标", in: joined.chapters).count == 1)
        precondition(Epub.search("a b 👩🏽‍🔬&<下文>", in: joined.chapters).count == 1)
        let html = try String(contentsOf: joined.chapters[0].url, encoding: .utf8)
        precondition(html.components(separatedBy: "<p>").count - 1 == 2)
        precondition(Epub.plainText(from: html, tagReplacement: "").contains("\(boundary) \(spaced)"))
        precondition(Epub.paragraphs(from: html).dropFirst().prefix(2).joined() == boundary)

        let sentence = String(repeating: "甲", count: 425) + "。"
        let long = sentence + String(repeating: "乙", count: 29_570) + "👩🏽‍🔬完"
        try Data(long.utf8).write(to: source, options: .atomic)
        for layout in [0, 1] {
            let old = try open(layout)
            precondition(old.chapters.count == 1)
            let html = try String(contentsOf: old.chapters[0].url, encoding: .utf8)
            precondition(html.contains("<p>\(long)</p>"))
        }
        let modern = try open(2)
        precondition(modern.chapters.count == 5)
        let middle = try String(contentsOf: modern.chapters[2].url, encoding: .utf8)
        precondition(middle.contains("data-txt-continuation=\"1\"") && middle.contains("data-txt-continues=\"1\""))
        let lines = try modern.chapters.flatMap { chapter in
            Epub.paragraphs(from: try String(contentsOf: chapter.url, encoding: .utf8)).dropFirst()
        }
        precondition(lines.first == sentence && lines.allSatisfy { $0.count <= 500 })
        precondition(lines.joined() == long)
        try Data("第一章 开始\n\(long)\n第二章 结束\n尾声。".utf8).write(to: source, options: .atomic)
        let headed = try open(2)
        precondition(headed.chapters.map(\.title) == ["第一章 开始 (1/2)", "第一章 开始 (2/2)", "第二章 结束"])

        for limit in [6000, 20000] {
            let line = String(repeating: "甲", count: limit - 1) + "目标"
            let text = limit == 6000 ? line : "第1章\n\(line)\n第2章\n结尾"
            try Data(text.utf8).write(to: source, options: .atomic)
            let book = try open(2)
            let pages = try book.chapters.map { try String(contentsOf: $0.url, encoding: .utf8) }
            precondition(pages.count == (limit == 6000 ? 2 : 3))
            precondition(pages[0].contains("<body data-txt-continues=\"1\">"))
            precondition(pages[1].contains("<body data-txt-continuation=\"1\">"))
            if limit == 20000 { precondition(pages[2].contains("<body>")) }
            let hits = Epub.search("目标", in: book.chapters)
            precondition(hits.map(\.chapterIndex) == [0] && hits[0].query == "目标")
        }
        let separate = String(repeating: "甲", count: 5999) + "目\n标"
        try Data(separate.utf8).write(to: source, options: .atomic)
        let split = try open(2)
        precondition(split.chapters.count == 2 && Epub.search("目标", in: split.chapters).isEmpty)
        for chapter in split.chapters {
            let page = try String(contentsOf: chapter.url, encoding: .utf8)
            precondition(page.contains("<body>"))
        }

        let title = String(repeating: "字", count: 1365) + "A"
        let staging = root.appendingPathComponent("staging")
        try TextBook.render(from: source, into: staging, title: title, layout: 2)
        precondition(fm.fileExists(atPath: staging.appendingPathComponent(Epub.utf8Marker).path))
        precondition(!fm.fileExists(atPath: staging.appendingPathComponent(".ok").path))
        try TextBook.build(from: source, into: cache, title: title, layout: 2)
        let marker = cache.appendingPathComponent(".ok")
        let stamp = try Data(contentsOf: marker)
        do {
            try TextBook.build(from: source, into: cache, title: title + "B", layout: 2)
            preconditionFailure("oversized title should be rejected")
        } catch CocoaError.fileReadCorruptFile {}
        precondition((try? Data(contentsOf: marker)) == stamp)
        precondition((try? Epub.parse(root: cache).title) == title)
    }
}
