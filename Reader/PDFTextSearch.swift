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
    }

    /// 每页只留一条命中且最多展示 100 页，避免大 PDF 的结果列表拖慢界面。
    static func find(_ query: String, in url: URL) async -> Result {
        let worker = Task.detached(priority: .userInitiated) {
            guard let document = PDFDocument(url: url) else {
                return Result(hits: [], hasSearchableText: false, isAvailable: false, isTruncated: false)
            }
            var hits: [PDFSearchHit] = []
            var hasSearchableText = false
            var isTruncated = false
            for index in 0..<document.pageCount {
                guard !Task.isCancelled else {
                    return Result(hits: [], hasSearchableText: hasSearchableText, isAvailable: true, isTruncated: false)
                }
                guard let text = document.page(at: index)?.string,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                hasSearchableText = true
                guard let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
                let lower = text.index(range.lowerBound, offsetBy: -60, limitedBy: text.startIndex) ?? text.startIndex
                let upper = text.index(range.upperBound, offsetBy: 100, limitedBy: text.endIndex) ?? text.endIndex
                let snippet = String(text[lower..<upper])
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                if hits.count == 100 {
                    isTruncated = true
                    break
                }
                hits.append(PDFSearchHit(page: index, snippet: "…\(snippet)…"))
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
