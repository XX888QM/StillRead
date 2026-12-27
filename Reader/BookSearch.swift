import Foundation

extension SearchHit {
    var jump: SearchJump {
        SearchJump(query: chapterSuffix ?? query, occurrence: occurrence, fromEnd: chapterSuffix != nil, skip: skip)
    }
}

struct BookSearch {
    private let query: String
    private let chapters: [Epub.Chapter]
    private var index = -1
    private var text = ""
    private var start = "".startIndex
    private var occurrence = 0
    private var consumed: Range<String.Index>?
    private var skip = 0
    private var tail = ""
    private var pending: SearchHit?

    var hasMore: Bool { pending != nil }

    init(_ query: String, in chapters: [Epub.Chapter]) {
        self.query = Epub.collapseWhitespace(query).trimmingCharacters(in: .whitespacesAndNewlines)
        self.chapters = chapters
    }

    mutating func next(limit: Int, checkMore: Bool = false) -> [SearchHit] {
        guard !query.isEmpty, limit > 0, !Task.isCancelled else { return [] }
        var hits: [SearchHit] = []
        if let pending {
            hits.append(pending)
            self.pending = nil
        }
        while hits.count < limit, let hit = match() {
            hits.append(hit)
        }
        if checkMore && hits.count == limit { pending = match() }
        return Task.isCancelled ? [] : hits
    }

    private mutating func match() -> SearchHit? {
        while !Task.isCancelled {
            if let found = text.range(of: query, options: .caseInsensitive, range: start..<text.endIndex) {
                if let consumed, found.overlaps(consumed) {
                    start = consumed.upperBound
                    skip = text[..<start].utf16.count
                    occurrence = 0
                    self.consumed = nil
                    continue
                }
                start = found.upperBound
                defer { occurrence += 1 }
                return SearchHit(query: query, chapterIndex: index, chapterTitle: chapters[index].title,
                                 occurrence: occurrence, snippet: Epub.snippet(text, around: found), skip: skip)
            }
            guard index + 1 < chapters.count else {
                text = ""
                start = text.startIndex
                return nil
            }
            index += 1
            if let joined = autoreleasepool(invoking: { loadChapter() }) { return joined }
        }
        return nil
    }

    private mutating func loadChapter() -> SearchHit? {
        let unread = max(start, consumed?.upperBound ?? start)
        let left = tail.isEmpty ? "" : String(tail.suffix(text[unread...].count))
        consumed = nil
        skip = 0
        tail = ""
        text = ""
        defer {
            occurrence = 0
            start = text.startIndex
        }
        guard let data = try? Data(contentsOf: chapters[index].url),
              !Task.isCancelled,
              let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        else { return nil }
        var body = html.replacingOccurrences(of: #"<head\b[^>]*>[\s\S]*?</head>"#, with: "",
                                             options: [.regularExpression, .caseInsensitive])
        let marker = body.range(of: "<body data-txt-").map { body[$0.lowerBound...].prefix { $0 != ">" } } ?? ""
        if marker.contains(#"data-txt-continues="1""#),
           let opening = body.range(of: "<p>", options: .backwards),
           let closing = body.range(of: "</p>", range: opening.upperBound..<body.endIndex) {
            tail = Epub.plainText(from: String(body[opening.upperBound..<closing.lowerBound]), tagReplacement: "")
            body.removeSubrange(closing.upperBound...)
        }
        text = Epub.plainText(from: body, tagReplacement: "")
        guard !left.isEmpty, marker.contains(#"data-txt-continuation="1""#),
              let opening = body.range(of: "<p>"),
              let closing = body.range(of: "</p>", range: opening.upperBound..<body.endIndex) else { return nil }
        let right = Epub.plainText(from: String(body[opening.upperBound..<closing.lowerBound]), tagReplacement: "")
        let joined = left + right.dropFirst(left.hasSuffix(" ") && right.hasPrefix(" ") ? 1 : 0)
        let boundary = joined.index(joined.startIndex, offsetBy: left.count)
        guard let found = joined.range(of: query, options: .caseInsensitive),
              found.lowerBound < boundary, found.upperBound > boundary else { return nil }
        let heading = Epub.plainText(from: String(body[..<opening.upperBound]), tagReplacement: "")
        let part = joined[boundary..<found.upperBound].trimmingCharacters(in: .whitespaces)
        guard let prefix = text.range(of: heading, options: .anchored),
              let used = text.range(of: part, options: .anchored, range: prefix.upperBound..<text.endIndex)
        else { return nil }
        consumed = used
        return SearchHit(query: query, chapterIndex: index - 1, chapterTitle: chapters[index - 1].title,
                         occurrence: occurrence, snippet: Epub.snippet(joined, around: found),
                         chapterSuffix: String(joined[found.lowerBound..<boundary]))
    }
}
