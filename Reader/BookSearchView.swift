import SwiftUI

/// 书内搜索：输入词 → 后台搜全书 → 点结果跳到那一章并在页面里闪一下命中处
struct BookSearchView: View {
    let chapters: [Epub.Chapter]
    let onPick: (SearchHit) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var hits: [SearchHit] = []
    @State private var searching = false
    @State private var searched = false

    var body: some View {
        NavigationStack {
            Group {
                if searching {
                    ProgressView().controlSize(.large)
                } else if hits.isEmpty && searched {
                    ContentUnavailableView.search(text: query)
                } else if hits.isEmpty {
                    ContentUnavailableView("Search in Book", systemImage: "magnifyingglass",
                                           description: Text("Type a word or phrase to find it anywhere in this book."))
                } else {
                    List(hits) { hit in
                        Button {
                            onPick(hit)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(highlighted(hit.snippet))
                                    .font(.footnote)
                                    .lineLimit(3)
                                    .foregroundStyle(.primary)
                                Text(hit.chapterTitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle(hits.isEmpty ? Text("Search in Book")
                                          : Text(String.localizedStringWithFormat(
                                              NSLocalizedString("%d results", comment: "搜索命中条数"),
                                              hits.count)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .searchable(text: $query, prompt: Text("Search"))
            .onSubmit(of: .search) { runSearch() }
            .onChange(of: query) { _, new in
                searched = false
                if new.isEmpty { hits = [] }
            }
        }
        .tint(Color.accentColor)
    }

    /// 命中的词标成主色粗体，一眼能看到匹配在哪
    private func highlighted(_ snippet: String) -> AttributedString {
        var attributed = AttributedString(snippet)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return attributed }
        var search = attributed.startIndex..<attributed.endIndex
        while let found = attributed[search].range(of: needle, options: .caseInsensitive) {
            attributed[found].foregroundColor = Color.accentColor
            attributed[found].font = .footnote.bold()
            guard found.upperBound < attributed.endIndex else { break }
            search = found.upperBound..<attributed.endIndex
        }
        return attributed
    }

    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { hits = []; searched = false; return }
        searching = true
        let chapters = chapters
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                Epub.search(q, in: chapters)
            }.value
            hits = found
            searching = false
            searched = q == query.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
