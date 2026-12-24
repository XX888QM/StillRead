import Foundation
import PDFKit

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
    }

    /// 每页只留一条命中且最多展示 100 页，避免大 PDF 的结果列表拖慢界面。
    static func find(_ query: String, in url: URL) async -> Result {
        let query = query.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let worker = Task.detached(priority: .userInitiated) {
            let opened = autoreleasepool { PDFDocument(url: url).map { ($0.pageCount, $0.isLocked) } }
            guard let (pageCount, isLocked) = opened else {
                return Result(hits: [], hasSearchableText: false, isAvailable: false, isTruncated: false)
            }
            guard !isLocked else {
                return Result(hits: [], hasSearchableText: false, isAvailable: true, isTruncated: false, isLocked: true)
            }
            let joinsLines = query.range(of: #"[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}]"#, options: .regularExpression) != nil
            var hits: [PDFSearchHit] = []
            var hasSearchableText = false
            var isTruncated = false
            var isCancelled = false
            for start in stride(from: 0, to: pageCount, by: 100) where !isTruncated && !isCancelled {
                autoreleasepool {
                    guard let document = PDFDocument(url: url) else { return }
                    for index in start..<min(start + 100, pageCount) {
                        guard !Task.isCancelled else {
                            isCancelled = true
                            return
                        }
                        guard let raw = document.page(at: index)?.string,
                              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                        hasSearchableText = true
                        var text = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                        var found = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
                        if found == nil, joinsLines {
                            text = raw.replacingOccurrences(of: #"\s*\n\s*"#, with: "", options: .regularExpression)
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
                            return
                        }
                        hits.append(PDFSearchHit(page: index, snippet: "…\(snippet)…"))
                    }
                }
            }
            if isCancelled {
                return Result(hits: [], hasSearchableText: hasSearchableText, isAvailable: true, isTruncated: false)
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
