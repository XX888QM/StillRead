import SwiftUI
import SwiftData

struct HighlightsView: View {
    let chapterTitles: [String]
    let isPDF: Bool
    let onJump: (Highlight) -> Void

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query private var marks: [Highlight]
    @State private var saveError: String?

    init(bookID: String, chapterTitles: [String], isPDF: Bool, onJump: @escaping (Highlight) -> Void) {
        self.chapterTitles = chapterTitles
        self.isPDF = isPDF
        self.onJump = onJump
        _marks = Query(filter: #Predicate<Highlight> { $0.bookID == bookID },
                       sort: \.createdAt, order: .reverse)
    }

    private var bookmarks: [Highlight] { marks.filter { $0.isBookmark } }
    private var highlights: [Highlight] {
        isPDF ? [] : MarkStore.latestHighlights(in: marks)
    }

    var body: some View {
        NavigationStack {
            Group {
                if bookmarks.isEmpty && highlights.isEmpty {
                    ContentUnavailableView {
                        Label("No Marks Yet", systemImage: "bookmark")
                    } description: {
                        if !isPDF {
                            Text("Select text to highlight it. To save your spot, tap More, then Add Bookmark.")
                        }
                    }
                } else {
                    List {
                        if !bookmarks.isEmpty {
                            Section("Bookmarks") { ForEach(bookmarks) { row($0) } }
                        }
                        if !highlights.isEmpty {
                            Section("Highlights") { ForEach(highlights) { row($0) } }
                        }
                    }
                }
            }
            .navigationTitle("My Marks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(Color.accentColor)
        .alert("Could Not Save Mark", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) {
            Button("OK") { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
    }

    private func row(_ mark: Highlight) -> some View {
        Button {
            onJump(mark)
            dismiss()
        } label: {
            HStack(alignment: .top, spacing: 10) {
                if mark.isBookmark {
                    Image(systemName: "bookmark.fill")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                        .padding(.top, 2)
                } else {
                    Circle()
                        .fill(mark.color.tint)
                        .frame(width: 10, height: 10)
                        .padding(.top, 5)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(mark.text.isEmpty ? place(mark) : mark.text)
                        .font(.subheadline)
                        .lineLimit(3)
                        .foregroundStyle(.primary)
                    // verbatim：这行只是「位置 · 时间」的拼接，没有要翻译的词。
                    // 用普通 Text 会让 Xcode 抽出一个 "%@ · %@" 的伪文案，还得给 16 种语言配翻译
                    Text(verbatim: "\(place(mark)) · \(mark.createdAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions {
            Button("Delete", systemImage: "trash", role: .destructive) {
                do { try MarkStore.delete(mark, in: context) }
                catch { saveError = error.localizedDescription }
            }
        }
    }

    /// 位置说明：PDF 给页码，EPUB 给章节名
    private func place(_ mark: Highlight) -> String {
        if isPDF { return String(format: String(localized: "Page %d"), mark.pageIndex + 1) }
        if let title = chapterTitles[safe: mark.chapterIndex], !title.isEmpty { return title }
        return String(format: String(localized: "Section %lld"), mark.chapterIndex + 1)
    }
}
