import Foundation

@main
struct BookSearchCheck {
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("book-search-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let first = root.appendingPathComponent("first.xhtml")
        let second = root.appendingPathComponent("second.xhtml")
        let chapters = [Epub.Chapter(title: "第一章", url: first), Epub.Chapter(title: "第二章", url: second)]
        try Data(String(repeating: "读<b>书</b>", count: 601).utf8).write(to: first)
        var search = BookSearch("  读书\n", in: chapters)
        precondition(search.next(limit: 0).isEmpty)
        let page1 = search.next(limit: 300, checkMore: true)
        precondition(page1.map(\.occurrence) == Array(0..<300) && search.hasMore)
        let cancelled = await Task.detached { [search] in
            var copy = search
            withUnsafeCurrentTask { $0?.cancel() }
            return copy.next(limit: 300, checkMore: true)
        }.value
        precondition(cancelled.isEmpty)
        try Data("更换第一章".utf8).write(to: first)
        try Data("读书".utf8).write(to: second)
        let page2 = search.next(limit: 300, checkMore: true)
        precondition(page2.map(\.occurrence) == Array(300..<600) && search.hasMore)
        let page3 = search.next(limit: 300, checkMore: true)
        precondition(page3.map(\.chapterIndex) == [0, 1] && page3.map(\.occurrence) == [600, 0])
        precondition(!search.hasMore && search.next(limit: 1).isEmpty)
        precondition(page3[0].jump.query == "读书" && !page3[0].jump.fromEnd && page3[0].jump.occurrence == 600)
        var exact = BookSearch("读书", in: chapters)
        precondition(exact.next(limit: 1, checkMore: true).count == 1 && !exact.hasMore)
        try Data(#"<body><p>data-txt-continues="1"目</p></body>"#.utf8).write(to: first)
        try Data(#"<body><p>标data-txt-continuation="1"</p></body>"#.utf8).write(to: second)
        precondition(Epub.search("目标", in: chapters).isEmpty)
        try Data("<body><p hidden>读书</p><p>读<script>读书</script>书</p><p>读书</p></body>".utf8).write(to: first)
        precondition(Epub.search("读书", in: chapters).map(\.occurrence) == [0, 1])

        func open(_ text: String, title: String = "书名") throws -> [Epub.Chapter] {
            let source = root.appendingPathComponent("text.txt")
            try Data(text.utf8).write(to: source, options: .atomic)
            return try Epub.open(fileURL: source, cacheDir: root.appendingPathComponent("cache"),
                                 title: title, textLayout: 2).chapters
        }
        let prefix = String(repeating: "甲", count: 5999)
        let split = try open(prefix + "目标")
        precondition(split.count == 2)
        let hits = Epub.search("目标", in: split)
        precondition(hits.map(\.chapterIndex) == [0] && hits[0].chapterTitle == split[0].title)
        precondition(hits[0].query == "目标" && hits[0].snippet.contains("目标"))
        precondition(hits[0].jump.query == "目" && hits[0].jump.fromEnd)
        for count in [5, 6, 9] {
            let repeated = try open(prefix + String(repeating: "a", count: count))
            let matches = Epub.search("aaa", in: repeated)
            precondition(matches.count == count / 3 && matches[0].jump.query == "a" && matches[0].jump.fromEnd)
            for (number, match) in matches.dropFirst().enumerated() {
                precondition(match.chapterIndex == 1 && match.jump.occurrence == number && !match.jump.fromEnd)
                precondition(match.jump.skip == " 书名 (2/2) aa".utf16.count)
            }
        }
        let titled = try open(prefix + "aaaaaa", title: "👩🏽‍🔬  aaa")
        let titledHits = Epub.search("aaa", in: titled)
        precondition(titledHits.map(\.chapterIndex) == [0, 0, 1, 1])
        precondition(titledHits.map(\.skip) == [0, 0, 0, " 👩🏽‍🔬 aaa (2/2) aa".utf16.count])
        let chained = try open(prefix + "目标" + String(repeating: "乙", count: 5998) + "目标")
        precondition(Epub.search("目标", in: chained).map(\.chapterIndex) == [0, 1])
        let separate = try open(prefix + "目\n标")
        precondition(separate.count == 2 && Epub.search("目标", in: separate).isEmpty)
        let recurring = try open("目标" + String(repeating: "甲", count: 5997) + "目标目标")
        var paged = BookSearch("目标", in: recurring)
        let before = paged.next(limit: 1, checkMore: true)
        precondition(before.count == 1 && !before[0].jump.fromEnd && paged.hasMore)
        let across = paged.next(limit: 1, checkMore: true)
        precondition(across.map(\.occurrence) == [1] && across[0].chapterIndex == 0 && across[0].jump.fromEnd && paged.hasMore)
        let after = paged.next(limit: 1, checkMore: true)
        precondition(after.count == 1 && after[0].chapterIndex == 1 && after[0].occurrence == 0 && !paged.hasMore)
        let spaced = try open(String(repeating: "甲", count: 5998) + "a  b")
        precondition(Epub.search("a b", in: spaced).first?.jump.query == "a ")
        precondition(Epub.search("ab", in: spaced).isEmpty)
        let headed = try open("第一章 开始\n" + String(repeating: "甲", count: 19999) + "👩🏽‍🔬&<\n第二章 完结\n尾声。")
        precondition(Epub.search("👩🏽‍🔬&<", in: headed).first?.jump.query == "👩🏽‍🔬")
    }
}
