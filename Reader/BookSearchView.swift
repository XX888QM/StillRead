import SwiftUI

/// 书内搜索：输入词 → 后台搜全书 → 点结果跳到那一章并在页面里闪一下命中处
struct BookSearchView: View {
    let chapters: [Epub.Chapter]
    let onPick: (SearchHit) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var hits: [SearchHit] = []
    @State private var searching = false
    @State private var search: BookSearch?
    @State private var searchTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Group {
                if searching && hits.isEmpty {
                    ProgressView().controlSize(.large)
                } else if hits.isEmpty && search != nil {
                    ContentUnavailableView.search(text: query)
                } else if hits.isEmpty {
                    ContentUnavailableView("Search in Book", systemImage: "magnifyingglass",
                                           description: Text("Type a word or phrase to find it anywhere in this book."))
                } else {
                    List {
                        if search?.hasMore == true {
                            Text("Showing the first \(hits.count) results.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(hits) { hit in
                            resultRow(hit)
                        }
                        if search?.hasMore == true {
                            Button { runSearch(more: true) } label: {
                                HStack {
                                    Text("Show More")
                                    if searching { ProgressView() }
                                }
                            }
                            .disabled(searching)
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
            .onChange(of: query) {
                searchTask?.cancel()
                hits = []
                search = nil
                searching = false
            }
        }
        .onDisappear {
            searchTask?.cancel()
            searching = false
        }
        .tint(Color.accentColor)
    }

    private func resultRow(_ hit: SearchHit) -> some View {
        Button {
            onPick(hit)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(highlighted(hit))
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

    /// 命中的词标成主色粗体，一眼能看到匹配在哪
    private func highlighted(_ hit: SearchHit) -> AttributedString {
        var attributed = AttributedString(hit.snippet)
        let needle = hit.query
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

    private func runSearch(more: Bool = false) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !searching, !q.isEmpty, !more || search?.hasMore == true else { return }
        searching = true
        let initial = more ? search : nil
        let chapters = chapters
        searchTask = Task {
            let worker = Task.detached(priority: .userInitiated) {
                var search = initial ?? BookSearch(q, in: chapters)
                let found = search.next(limit: 300, checkMore: true)
                return (found, search)
            }
            let (found, updated) = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled, q == query.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            if more {
                hits.append(contentsOf: found)
            } else {
                hits = found
            }
            search = updated
            searching = false
        }
    }
}
