import Foundation
import PDFKit

enum PDFProgressAction {
    case skip, save, confirmExit

    init(document: PDFDocument?, version: BookFileIdentity?, url: URL, page: Int, total: Int) {
        guard let version else {
            self = .skip
            return
        }
        guard let document, version == (try? BookFileIdentity(url)), !document.isLocked,
              document.pageCount == total, (0..<total).contains(page) else {
            self = .confirmExit
            return
        }
        self = .save
    }
}

extension PDFDocument {
    func readerPage(at index: Int) -> PDFPage? {
        guard !isLocked, (0..<pageCount).contains(index) else { return nil }
        return page(at: index)
    }

    var readerOutline: [(title: String, page: Int)] {
        guard !isLocked, let root = outlineRoot else { return [] }
        var result: [(String, Int)] = []
        var stack = [(root, -1)]
        var seen = Set<ObjectIdentifier>()
        while let (node, depth) = stack.popLast() {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            if depth >= 0, let label = node.label, !label.isEmpty, let page = node.destination?.page {
                let index = index(for: page)
                if (0..<pageCount).contains(index) {
                    result.append((String(repeating: "　", count: min(depth, 4)) + label, index))
                }
            }
            for index in (0..<node.numberOfChildren).reversed() {
                if let child = node.child(at: index) { stack.append((child, depth + 1)) }
            }
        }
        return result
    }
}

struct PDFSearchHit: Identifiable, Sendable {
    let page: Int
    let snippet: String
    var id: Int { page }
}

enum PDFTextSearch {
    struct Result: Sendable {
        let hits: [PDFSearchHit]
        let hasSearchableText: Bool
        let isAvailable: Bool
        let isTruncated: Bool
        var isLocked = false

        static let unavailable = Result(hits: [], hasSearchableText: false, isAvailable: false, isTruncated: false)
    }

    /// 每页只留一条命中且最多展示 100 页，避免大 PDF 的结果列表拖慢界面。
    static func find(_ query: String, in url: URL, matching expected: BookFileIdentity? = nil) async -> Result {
        let query = query.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let worker = Task.detached(priority: .userInitiated) { () -> Result in
            guard let version = try? BookFileIdentity(url), expected == nil || version == expected else { return .unavailable }
            let opened = autoreleasepool { PDFDocument(url: url).map { ($0.isLocked ? 0 : $0.pageCount, $0.isLocked) } }
            guard let (pageCount, isLocked) = opened, version == (try? BookFileIdentity(url)) else { return .unavailable }
            guard !isLocked else {
                return Result(hits: [], hasSearchableText: false, isAvailable: true, isTruncated: false, isLocked: true)
            }
            guard pageCount > 0 else { return .unavailable }
            let cjk = #"[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}]"#
            let joins = query.range(of: cjk, options: .regularExpression) == nil
                ? [] : ["(?<=\(cjk))\\s*\\R\\s*|\\s*\\R\\s*(?=\(cjk))", #"\s*\R\s*"#]
            var hits: [PDFSearchHit] = []
            var hasSearchableText = false
            var isTruncated = false
            for start in stride(from: 0, to: pageCount, by: 100) {
                let valid = autoreleasepool { () -> Bool in
                    guard let document = PDFDocument(url: url), version == (try? BookFileIdentity(url)),
                          !document.isLocked, document.pageCount == pageCount else { return false }
                    for index in start..<min(start + 100, pageCount) {
                        guard !Task.isCancelled else { return false }
                        guard let raw = document.readerPage(at: index)?.string,
                              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                        hasSearchableText = true
                        var text = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                        var found = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
                        for pattern in joins where found == nil {
                            text = raw.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
                                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                            found = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
                        }
                        guard let range = found else { continue }
                        let lower = text.index(range.lowerBound, offsetBy: -60, limitedBy: text.startIndex) ?? text.startIndex
                        let upper = text.index(range.upperBound, offsetBy: 100, limitedBy: text.endIndex) ?? text.endIndex
                        let snippet = String(text[lower..<upper])
                            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                        if hits.count == 100 {
                            isTruncated = true
                            break
                        }
                        hits.append(PDFSearchHit(page: index, snippet: "…\(snippet)…"))
                    }
                    return version == (try? BookFileIdentity(url))
                }
                guard valid else { return .unavailable }
                if isTruncated { break }
            }
            return Result(hits: hits, hasSearchableText: hasSearchableText,
                          isAvailable: true, isTruncated: isTruncated)
        }
        return await withTaskCancellationHandler(operation: {
            await worker.value
        }, onCancel: {
            worker.cancel()
        })
    }
}
