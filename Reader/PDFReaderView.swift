import SwiftUI
import SwiftData
import PDFKit

struct PDFReaderView: View {
    let book: Book
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase

    // ponytail: 一次查出所有书的标记再按 bookID 过滤。个人书库量级很小，
    // 省掉为了 @Query 谓词专门写一个 init；哪天标记上千条再换成带谓词的查询
    @Query private var allMarks: [Highlight]

    @State private var page = 0
    @State private var total = 1
    @State private var showChrome = true
    @State private var showTOC = false
    @State private var showMarks = false
    @State private var showSearch = false
    @State private var searchQuery = ""
    @State private var searchState: PDFSearchState = .idle
    @State private var outline: [(title: String, page: Int)] = []
    @State private var document: PDFDocument?
    @State private var loadFailed = false

    private var marks: [Highlight] { allMarks.filter { $0.bookID == book.bookID } }

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()

            if let document {
                PDFKitView(document: document,
                           page: $page,
                           onTap: { withAnimation(.easeInOut(duration: 0.2)) { showChrome.toggle() } })
                    .ignoresSafeArea(edges: .bottom)
            } else if loadFailed {
                ContentUnavailableView("Can't Open This PDF", systemImage: "doc.richtext",
                                       description: Text("The file may be damaged or deleted."))
            } else {
                ProgressView().controlSize(.large)
            }

            if showChrome { chrome }
        }
        .statusBarHidden(!showChrome)
        .toolbar(.hidden, for: .navigationBar)
        .tint(Color.accentColor)
        .task { await load() }
        .task {
            // 阅读计时，跟 EPUB 那边一个路子：每分钟记 60 秒，视图消失自动停
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { break }
                ReadingLog.addMinute(context: context)
            }
        }
        .onDisappear {
            save()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .task(id: [page, showChrome ? 1 : 0, scenePhase == .active ? 1 : 0]) {
            UIApplication.shared.isIdleTimerDisabled = true
            try? await Task.sleep(for: .seconds(600))
            if !Task.isCancelled { UIApplication.shared.isIdleTimerDisabled = false }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase != .active else { return }
            save()
            try? context.save()
        }
        .sheet(isPresented: $showTOC) { tocSheet }
        .sheet(isPresented: $showMarks) {
            HighlightsView(bookID: book.bookID, chapterTitles: [], isPDF: true) { mark in
                page = min(max(mark.pageIndex, 0), max(total - 1, 0))
            }
        }
        .sheet(isPresented: $showSearch) { searchSheet }
    }

    // ponytail: 不做「剩余阅读时长」——PDF 取文字量不准，页码本身就是进度指示，没必要重复算
    // ponytail: 也不做「朗读」——PDFKit 取文字质量不稳定，扫描版 PDF 常常没有文字层，做出来体验没法保证
    // ponytail: PDF 只做书签、不做划线——PDFKit 的选区是页面坐标，得存 PDFSelection 的页码+矩形，
    // 跟 EPUB 的字符偏移完全是两套东西；扫描版 PDF 更是连文字层都没有。等有人真的要在 PDF 上划线再做
    private var chrome: some View {
        VStack {
            HStack(spacing: 0) {
                Button { save(); dismiss() } label: {
                    Image(systemName: "chevron.left")
                        .flipsForRightToLeftLayoutDirection(true)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Bookshelf"))
                Spacer(minLength: 4)
                Text(book.title)
                    .font(.footnote)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button { toggleBookmark() } label: {
                    Image(systemName: currentBookmark == nil ? "bookmark" : "bookmark.fill")
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(currentBookmark == nil ? "Add Bookmark" : "Remove Bookmark"))
                Button { showSearch = true } label: {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Search in PDF"))
                Button { showMarks = true } label: {
                    Image(systemName: "list.bullet.rectangle")
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("My Marks"))
                Button { showTOC = true } label: {
                    Image(systemName: "list.bullet")
                        .foregroundStyle(outline.isEmpty ? Color.secondary.opacity(0.4) : Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .disabled(outline.isEmpty)
                .accessibilityLabel(Text("Contents"))
            }
            .padding(.horizontal, 4)
            .background(.bar)

            Spacer()

            VStack(spacing: 6) {
                Slider(value: Binding(
                    get: { Double(page) },
                    set: { page = min(Int($0.rounded()), total - 1) }
                ), in: 0...Double(max(total - 1, 1)), step: 1)
                .disabled(total <= 1)
                .accessibilityValue(Text(String(format: String(localized: "Page %d of %d"), page + 1, total)))
                Text(String(format: String(localized: "Page %d of %d"), page + 1, total))
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(.bar)
        }
        .transition(.opacity)
    }

    private var tocSheet: some View {
        NavigationStack {
            List(Array(outline.enumerated()), id: \.offset) { _, item in
                Button {
                    page = item.page
                    showTOC = false
                } label: {
                    HStack {
                        Text(item.title).lineLimit(2)
                        Spacer()
                        Text("\(item.page + 1)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(Color.primary)
            }
            .navigationTitle("Contents")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var searchSheet: some View {
        NavigationStack {
            Group {
                switch searchState {
                case .idle:
                    ContentUnavailableView("Search This PDF", systemImage: "magnifyingglass",
                                           description: Text("Enter a word to search selectable PDF text."))
                case .searching:
                    ProgressView("Searching PDF…")
                case .results(let result):
                    if !result.isAvailable {
                        ContentUnavailableView("Can't Open This PDF", systemImage: "doc.richtext",
                                               description: Text("The file may be damaged or deleted."))
                    } else if result.isLocked {
                        ContentUnavailableView("No Searchable Text", systemImage: "lock.doc",
                                               description: Text("This PDF is password-protected, so its text cannot be searched."))
                    } else if result.hits.isEmpty {
                        ContentUnavailableView(result.hasSearchableText ? "No Results" : "No Searchable Text",
                                               systemImage: result.hasSearchableText ? "magnifyingglass" : "doc.text.magnifyingglass",
                                               description: Text(result.hasSearchableText
                                                                 ? "Try a different word."
                                                                 : "This PDF appears to be scanned images, so its text cannot be searched."))
                    } else {
                        List {
                            if result.isTruncated {
                                Text("Showing the first 100 matching pages.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(result.hits) { hit in
                                Button {
                                    page = hit.page
                                    showSearch = false
                                } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(String(format: String(localized: "Page %d"), hit.page + 1))
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Color.accentColor)
                                        Text(hit.snippet).lineLimit(3).foregroundStyle(.primary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Search in PDF")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchQuery, prompt: Text("Search in PDF"))
            .task(id: searchQuery) {
                let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !query.isEmpty else {
                    searchState = .idle
                    return
                }
                // 连续打字时先等一小会；新输入会取消本次 task，不为每个字符扫整本 PDF。
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                searchState = .searching
                let result = await PDFTextSearch.find(query, in: book.fileURL)
                guard !Task.isCancelled else { return }
                searchState = .results(result)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showSearch = false }
                }
            }
        }
    }

    private func load() async {
        let url = book.fileURL
        let doc = await Task.detached(priority: .userInitiated) { PDFDocument(url: url) }.value
        guard let doc else {
            loadFailed = true
            return
        }
        document = doc
        total = max(doc.pageCount, 1)
        page = min(max(book.pdfPage, 0), total - 1)
        book.totalUnits = total
        book.lastOpenedAt = Date()
        outline = flatten(doc.outlineRoot, doc: doc)
        try? await Task.sleep(for: .seconds(2.5))
        if showChrome { withAnimation { showChrome = false } }
    }

    /// PDF 书签树拍平成一层，够用
    private func flatten(_ node: PDFOutline?, doc: PDFDocument, depth: Int = 0) -> [(title: String, page: Int)] {
        guard let node, depth < 3 else { return [] }
        var out: [(String, Int)] = []
        for i in 0..<node.numberOfChildren {
            guard let child = node.child(at: i) else { continue }
            if let label = child.label, !label.isEmpty,
               let p = child.destination?.page, let idx = doc.index(for: p) as Int? {
                out.append((String(repeating: "　", count: depth) + label, idx))
            }
            out += flatten(child, doc: doc, depth: depth + 1)
        }
        return out
    }

    private func save() {
        guard document != nil else { return }
        book.pdfPage = page
        book.totalUnits = total
        book.lastOpenedAt = Date()
    }

    /// 同一页只留一个书签，再点就是取消
    private var currentBookmark: Highlight? {
        marks.first { $0.isBookmark && $0.pageIndex == page }
    }

    private func toggleBookmark() {
        if let existing = currentBookmark {
            context.delete(existing)
        } else {
            let preview = (document?.page(at: page)?.string ?? "")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(120)
            context.insert(Highlight(bookID: book.bookID, kind: "bookmark",
                                     pageIndex: page, text: String(preview)))
        }
        try? context.save()
    }
}

private enum PDFSearchState {
    case idle
    case searching
    case results(PDFTextSearch.Result)
}

private struct PDFKitView: UIViewRepresentable {
    let document: PDFDocument
    @Binding var page: Int
    let onTap: () -> Void

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.document = document
        view.autoScales = true
        view.displayMode = .singlePage
        view.displayDirection = .horizontal
        view.usePageViewController(true)
        view.backgroundColor = .systemBackground
        view.delegate = context.coordinator

        if let p = document.page(at: min(max(page, 0), document.pageCount - 1)) {
            view.go(to: p)
        }

        let tap = UITapGestureRecognizer(target: context.coordinator,
                                        action: #selector(Coordinator.handleTap))
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)

        NotificationCenter.default.addObserver(context.coordinator,
                                              selector: #selector(Coordinator.pageChanged(_:)),
                                              name: .PDFViewPageChanged,
                                              object: view)
        context.coordinator.view = view
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        context.coordinator.parent = self
        guard let current = view.currentPage,
              let idx = document.index(for: current) as Int?,
              idx != page,
              let target = document.page(at: min(max(page, 0), document.pageCount - 1)) else { return }
        view.go(to: target)
    }

    /// 观察者跟着 view 一起摘掉。iOS 9 起系统会自动清，但显式摘更规范也更好排查
    static func dismantleUIView(_ view: PDFView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator, name: .PDFViewPageChanged, object: view)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, PDFViewDelegate, UIGestureRecognizerDelegate {
        var parent: PDFKitView
        weak var view: PDFView?

        init(_ parent: PDFKitView) { self.parent = parent }

        @objc func pageChanged(_ note: Notification) {
            guard let view, let current = view.currentPage,
                  let idx = view.document?.index(for: current) else { return }
            if parent.page != idx { parent.page = idx }
        }

        @objc func handleTap() { parent.onTap() }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
