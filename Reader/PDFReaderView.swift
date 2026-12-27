import SwiftUI
import SwiftData
import PDFKit

struct PDFReaderView: View {
    let book: Book
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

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
    @State private var document: PDFDocument?
    @State private var fileVersion: BookFileIdentity?
    @State private var loadFailed = false
    @State private var locked = false
    @State private var readingSession = ReadingSession()
    @State private var saveError: String?
    @State private var markSaveFailed = false
    @State private var leaving = false

    private var invalidatedMessage: String {
        String(localized: "This PDF changed or is no longer available. Your latest reading position was not saved.")
    }

    private var marks: [Highlight] { allMarks.filter { $0.bookID == book.bookID } }
    private var toolsVisible: Bool { showChrome || voiceOver || document == nil }
    private var shouldCount: Bool {
        document != nil && scenePhase == .active && !leaving &&
        !showSearch && !showTOC && !showMarks && saveError == nil
    }

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()

            if let document {
                PDFKitView(document: document,
                           page: $page,
                           onTap: { withAnimation(.easeInOut(duration: 0.2)) { showChrome.toggle() } })
                    .ignoresSafeArea(edges: .bottom)
            } else if fileVersion != nil {
                ContentUnavailableView("Could Not Save Progress", systemImage: "doc.richtext",
                                       description: Text(invalidatedMessage))
            } else if loadFailed {
                ContentUnavailableView("Can't Open This PDF", systemImage: "doc.richtext",
                                       description: Text(locked
                                                         ? "This PDF is password-protected. Unlock it before opening it."
                                                         : "The file may be damaged or deleted."))
            } else {
                ProgressView().controlSize(.large)
            }

            if toolsVisible { chrome }
        }
        .statusBarHidden(!toolsVisible)
        .toolbar(.hidden, for: .navigationBar)
        .tint(Color.accentColor)
        .task { await load() }
        .onChange(of: shouldCount, initial: true) { _, active in
            readingSession.update(active: active, context: context)
        }
        .task(id: shouldCount) {
            guard shouldCount else { return }
            // 阅读计时，跟 EPUB 那边一个路子：每分钟记 60 秒，视图消失自动停
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, shouldCount, validateDocument() else { break }
                readingSession.tick(context: context)
            }
        }
        .onDisappear {
            readingSession.update(active: false, context: context)
            if !leaving { save() }
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .task(id: [page, toolsVisible ? 1 : 0, shouldCount ? 1 : 0]) {
            UIApplication.shared.isIdleTimerDisabled = shouldCount
            guard shouldCount else { return }
            try? await Task.sleep(for: .seconds(600))
            if !Task.isCancelled { UIApplication.shared.isIdleTimerDisabled = false }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { validateDocument() } else { save() }
        }
        .onChange(of: page) { validateDocument() }
        .sheet(isPresented: $showTOC) { tocSheet }
        .sheet(isPresented: $showMarks) {
            HighlightsView(bookID: book.bookID, chapterTitles: [], isPDF: true) { mark in
                guard validateDocument(), (0..<total).contains(mark.pageIndex) else { return }
                page = mark.pageIndex
            }
        }
        .sheet(isPresented: $showSearch) { searchSheet }
        .alert(markSaveFailed ? "Could Not Save Mark" : "Could Not Save Progress",
               isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            if markSaveFailed {
                Button("OK", role: .cancel) {}
            } else {
                Button("Bookshelf") { leaving = true; dismiss() }
                Button("Cancel", role: .cancel) {}
            }
        } message: {
            Text(saveError ?? "")
        }
    }

    // ponytail: 不做「剩余阅读时长」——PDF 取文字量不准，页码本身就是进度指示，没必要重复算
    // ponytail: 也不做「朗读」——PDFKit 取文字质量不稳定，扫描版 PDF 常常没有文字层，做出来体验没法保证
    // ponytail: PDF 只做书签、不做划线——PDFKit 的选区是页面坐标，得存 PDFSelection 的页码+矩形，
    // 跟 EPUB 的字符偏移完全是两套东西；扫描版 PDF 更是连文字层都没有。等有人真的要在 PDF 上划线再做
    private var chrome: some View {
        VStack {
            HStack(spacing: 0) {
                Button { if save() { leaving = true; dismiss() } } label: {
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
                        .foregroundStyle(document == nil ? Color.secondary.opacity(0.4) : Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(currentBookmark == nil ? "Add Bookmark" : "Remove Bookmark"))
                .disabled(document == nil)
                Button { if validateDocument() { showSearch = true } } label: {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(document == nil ? Color.secondary.opacity(0.4) : Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Search in PDF"))
                .disabled(document == nil)
                Button { if validateDocument() { showMarks = true } } label: {
                    Image(systemName: "list.bullet.rectangle")
                        .foregroundStyle(document == nil ? Color.secondary.opacity(0.4) : Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("My Marks"))
                .disabled(document == nil)
                Button { if validateDocument() { showTOC = true } } label: {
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
            .opacity(document == nil ? 0 : 1)
            .accessibilityHidden(document == nil)
            .disabled(document == nil)
        }
        .transition(.opacity)
    }

    private var tocSheet: some View {
        NavigationStack {
            List(Array(outline.enumerated()), id: \.offset) { _, item in
                Button {
                    guard validateDocument(), (0..<total).contains(item.page) else { return }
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
                                    guard validateDocument(), (0..<total).contains(hit.page) else { return }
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
                searchState = .searching
                // 连续打字时先等一小会；新输入会取消本次 task，不为每个字符扫整本 PDF。
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, validateDocument(), let fileVersion else { return }
                let result = await PDFTextSearch.find(query, in: book.fileURL, matching: fileVersion)
                guard !Task.isCancelled, validateDocument() else { return }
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
        guard fileVersion == nil else {
            validateDocument()
            return
        }
        let url = book.fileURL
        guard let version = try? BookFileIdentity(url) else {
            loadFailed = true
            return
        }
        let doc = await Task.detached(priority: .userInitiated) { PDFDocument(url: url) }.value
        guard !Task.isCancelled else { return }
        guard version == (try? BookFileIdentity(url)), let doc, !doc.isLocked, doc.pageCount > 0 else {
            locked = doc?.isLocked == true
            loadFailed = true
            return
        }
        let startPage = min(max(book.pdfPage, 0), doc.pageCount - 1)
        guard doc.readerPage(at: startPage) != nil else {
            loadFailed = true
            return
        }
        total = doc.pageCount
        page = startPage
        outline = doc.readerOutline
        fileVersion = version
        document = doc
        try? await Task.sleep(for: .seconds(2.5))
        if !Task.isCancelled && !voiceOver && showChrome { withAnimation { showChrome = false } }
    }

    /// PDF 书签树拍平成一层，够用
    @State private var outline: [(title: String, page: Int)] = []

    @discardableResult
    private func validateDocument() -> Bool {
        progressAction() == .save
    }

    private func progressAction() -> PDFProgressAction {
        let action = PDFProgressAction(document: document, version: fileVersion, url: book.fileURL,
                                       page: page, total: total)
        if action == .confirmExit, document != nil {
            document = nil
            outline = []
            showMarks = false
            showTOC = false
            showSearch = false
        }
        return action
    }

    @discardableResult
    private func save() -> Bool {
        switch progressAction() {
        case .skip:
            return true
        case .confirmExit:
            markSaveFailed = false
            saveError = invalidatedMessage
            return false
        case .save:
            break
        }
        let previous = (book.pdfPage, book.totalUnits, book.lastOpenedAt)
        book.pdfPage = page
        book.totalUnits = total
        book.lastOpenedAt = Date()
        do {
            try context.save()
            return true
        } catch {
            (book.pdfPage, book.totalUnits, book.lastOpenedAt) = previous
            markSaveFailed = false
            saveError = error.localizedDescription
            return false
        }
    }

    /// 同一页只留一个书签，再点就是取消
    private var currentBookmark: Highlight? {
        guard document != nil else { return nil }
        return marks.first { $0.isBookmark && $0.pageIndex == page }
    }

    private func toggleBookmark() {
        guard validateDocument(), let current = document?.readerPage(at: page) else { return }
        do {
            if let existing = currentBookmark {
                try MarkStore.delete(existing, in: context)
            } else {
                let preview = (current.string ?? "")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(120)
                try MarkStore.insert(Highlight(bookID: book.bookID, kind: "bookmark",
                                               pageIndex: page, text: String(preview)), in: context)
            }
        } catch {
            markSaveFailed = true
            saveError = error.localizedDescription
        }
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

        if let p = document.readerPage(at: page) {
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
              let target = document.readerPage(at: page) else { return }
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
                  let doc = view.document, !doc.isLocked else { return }
            let idx = doc.index(for: current)
            guard (0..<doc.pageCount).contains(idx) else { return }
            if parent.page != idx { parent.page = idx }
        }

        @objc func handleTap() { parent.onTap() }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
