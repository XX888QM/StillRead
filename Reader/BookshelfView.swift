import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct BookshelfView: View {
    @Environment(\.modelContext) private var context
    @Query private var books: [Book]

    @State private var sort: SortKey = .recent
    @State private var showImporter = false
    @State private var importing = false
    @State private var errorText: String?
    @State private var openedBook: Book?
    @State private var showSettings = false

    enum SortKey: CaseIterable {
        case recent, added, title

        var label: LocalizedStringKey {
            switch self {
            case .recent: return "Recently Read"
            case .added: return "Date Added"
            case .title: return "Title"
            }
        }
    }

    @Query private var readingDays: [ReadingDay]
    @State private var search = ""

    @Environment(\.horizontalSizeClass) private var sizeClass

    /// 手机 100~140（大屏能排 3 列，原来 110 只排 2 列白瞎半屏）；
    /// iPad 放到 150~190，不然卡片小得像图标，一排挤十几本
    private var columns: [GridItem] {
        let compact = sizeClass == .compact
        return [GridItem(.adaptive(minimum: compact ? 100 : 150,
                                   maximum: compact ? 140 : 190), spacing: 16)]
    }

    var body: some View {
        NavigationStack {
            Group {
                if books.isEmpty {
                    ContentUnavailableView {
                        Label("Bookshelf Empty", systemImage: "books.vertical")
                    } description: {
                        Text("Tap + in the top right to import an EPUB, PDF, or TXT file.\nYou can also drag books in from your computer via Finder file sharing.")
                    } actions: {
                        Button("Import Books") { showImporter = true }
                            .buttonStyle(.borderedProminent)
                            .tint(.accentColor)
                    }
                } else {
                    ScrollView {
                        if search.isEmpty {
                            statsHeader
                            if let recent = continueReading { ContinueCard(book: recent) { openedBook = recent } }
                        }
                        if !search.isEmpty && shown.isEmpty {
                            ContentUnavailableView.search(text: search)
                                .padding(.top, 60)
                        }
                        LazyVGrid(columns: columns, spacing: 24) {
                            ForEach(shown) { book in
                                Button { openedBook = book } label: {
                                    BookCell(book: book)
                                        .contentShape(Rectangle())
                                }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button("Reset Progress", systemImage: "arrow.counterclockwise") {
                                            resetProgress(book)
                                        }
                                        Button("Delete", systemImage: "trash", role: .destructive) {
                                            delete(book)
                                        }
                                    }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 24)
                    }
                    .background(Color(.systemGroupedBackground))
                    .searchable(text: $search, prompt: Text("Search Books"))
                }
            }
            .navigationTitle("Bookshelf")
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Menu {
                        Picker("Sort", selection: $sort) {
                            ForEach(SortKey.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down.circle")
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text("Sort"))

                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape")
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text("Settings"))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if importing {
                        ProgressView()
                            .frame(width: 44, height: 44)
                    } else {
                        Button { showImporter = true } label: {
                            Image(systemName: "plus.circle.fill")
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(Color.accentColor)
                                .font(.system(size: 22))
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(Text("Import Books"))
                    }
                }
            }
            .tint(Color.accentColor)
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: allowedTypes,
                          allowsMultipleSelection: true) { result in
                handleImport(result)
            }
            .alert("Import Failed", isPresented: Binding(get: { errorText != nil },
                                                set: { if !$0 { errorText = nil } })) {
                Button("OK") { errorText = nil }
            } message: {
                Text(errorText ?? "")
            }
            .task {
                await scanInbox()
                #if DEBUG
                // 联调用：xcrun simctl launch booted com.yunxin.stillread -openBook epub
                let args = ProcessInfo.processInfo.arguments
                if let i = args.firstIndex(of: "-openBook"), i + 1 < args.count {
                    openedBook = sorted.first { $0.ext == args[i + 1] }
                }
                #endif
            }
            // 邮件、浏览器或其他 App 交来的文件可能是外部安全作用域 URL，必须直接处理。
            .onOpenURL { importURLs([$0], removeStagedSources: true) }
            .sheet(isPresented: $showSettings) { AppSettingsView() }
            .navigationDestination(item: $openedBook) { book in
                switch book.format {
                case .epub, .txt: EpubReaderView(book: book)
                case .pdf: PDFReaderView(book: book)
                }
            }
        }
    }

    private var allowedTypes: [UTType] {
        var types: [UTType] = [.pdf, .plainText]
        if let epub = UTType(filenameExtension: "epub") { types.append(epub) }
        return types
    }

    /// 今天读了多久 + 连续多少天。一天都没读过就不显示，免得空着占地方
    @ViewBuilder private var statsHeader: some View {
        let todaySeconds = readingDays.first { $0.day == ReadingClock.todayKey }?.seconds ?? 0
        let streak = ReadingClock.streak(days: readingDays)
        if todaySeconds > 0 || streak > 0 {
            HStack(spacing: 18) {
                Label {
                    Text(String(format: String(localized: "%@ today"),
                                ReadingClock.durationText(seconds: todaySeconds)))
                } icon: {
                    Image(systemName: "book.pages")
                }
                if streak > 0 {
                    Label {
                        // localizedStringWithFormat 才会走复数规则；String(format:) 不会，
                        // 数字是 1 的时候西语/法语/德语/俄语会显示成「1 天们连续」那种病句
                        Text(String.localizedStringWithFormat(
                            NSLocalizedString("%d-day streak", comment: "连续阅读天数"), streak))
                    } icon: {
                        Image(systemName: "flame.fill")
                    }
                }
                Spacer()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 12)
        }
    }

    /// 最近在读、且没读完的那本，置顶做个大卡片，省得每次自己在书架里找
    private var continueReading: Book? {
        books.filter { $0.lastOpenedAt != nil && $0.progress > 0.001 && $0.progress < 0.995 }
             .max { ($0.lastOpenedAt ?? .distantPast) < ($1.lastOpenedAt ?? .distantPast) }
    }

    /// 书架里搜书名/作者
    private var shown: [Book] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return sorted }
        return sorted.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.author.localizedCaseInsensitiveContains(q)
        }
    }

    private var sorted: [Book] {
        switch sort {
        case .recent:
            return books.sorted { ($0.lastOpenedAt ?? $0.addedAt) > ($1.lastOpenedAt ?? $1.addedAt) }
        case .added:
            return books.sorted { $0.addedAt > $1.addedAt }
        case .title:
            return books.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else {
            if case .failure(let e) = result { errorText = e.localizedDescription }
            return
        }
        importURLs(urls)
    }

    private func importURLs(_ urls: [URL], removeStagedSources: Bool = false) {
        guard !urls.isEmpty else { return }
        importing = true
        Task {
            // 拷贝/解压/取封面全放后台，几百 MB 的 PDF 也不卡界面；
            // 回到主线程才建 Book 入库（@Model 不能跨线程传）
            let outcome = await Task.detached(priority: .userInitiated) { () -> ([ImportService.BookDraft], [String]) in
                var drafts: [ImportService.BookDraft] = []
                var failures: [String] = []
                for url in urls {
                    // 从「文件」App 选来的文件要先申请访问权
                    let needsScope = url.startAccessingSecurityScopedResource()
                    defer { if needsScope { url.stopAccessingSecurityScopedResource() } }
                    do {
                        drafts.append(try ImportService.prepare(from: url))
                        if removeStagedSources { ImportService.removeStagedSource(url) }
                    } catch {
                        failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                return (drafts, failures)
            }.value
            insert(outcome.0)
            importing = false
            if !outcome.1.isEmpty { errorText = outcome.1.joined(separator: "\n") }
        }
    }

    private func scanInbox() async {
        let result = await Task.detached(priority: .utility) { ImportService.scanInbox() }.value
        guard !result.added.isEmpty || !result.failures.isEmpty else { return }
        insert(result.added)
        if !result.failures.isEmpty { errorText = result.failures.joined(separator: "\n") }
    }

    private func insert(_ drafts: [ImportService.BookDraft]) {
        guard !drafts.isEmpty else { return }
        for d in drafts {
            context.insert(Book(bookID: d.bookID, title: d.title, author: d.author,
                                ext: d.ext, totalUnits: d.totalUnits))
        }
        try? context.save()
    }

    private func delete(_ book: Book) {
        book.deleteFiles()
        // 书签和划线是按 bookID 关联的，不跟着删就会在库里留一堆孤儿记录
        let id = book.bookID
        try? context.delete(model: Highlight.self, where: #Predicate { $0.bookID == id })
        context.delete(book)
        try? context.save()
    }

    private func resetProgress(_ book: Book) {
        book.chapterIndex = 0
        book.scrollRatio = 0
        book.pdfPage = 0
        try? context.save()
    }
}

/// 「继续阅读」大卡片：封面 + 书名 + 进度条 + 继续按钮
private struct ContinueCard: View {
    let book: Book
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Color.clear
                    .frame(width: 62, height: 88)
                    .overlay { CoverImage(book: book) }
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .shadow(color: .black.opacity(0.15), radius: 3, y: 2)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Continue Reading")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(book.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(2)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    ProgressView(value: book.progress).tint(.accentColor)
                    Text(String(format: String(localized: "%d%% read"), Int(book.progress * 100)))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .flipsForRightToLeftLayoutDirection(true)
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        .accessibilityElement(children: .combine)
    }
}

/// 封面：有图用图，没图用主色渐变 + 书名兜底
private struct CoverImage: View {
    let book: Book

    var body: some View {
        ZStack {
            if let img = UIImage(contentsOfFile: book.coverURL.path) {
                Image(uiImage: img).resizable().aspectRatio(contentMode: .fill)
            } else {
                LinearGradient(colors: [Color.accentColor.opacity(0.55), Color.accentColor.opacity(0.85)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                VStack(spacing: 6) {
                    Image(systemName: "book.closed.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(.white.opacity(0.9))
                    Text(book.title)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(3)
                        .multilineTextAlignment(.center)
                }
                .padding(8)
            }
        }
    }
}

private struct BookCell: View {
    let book: Book

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 先按 2:3 定住格子，再让封面在格子内部裁切填满。
            // 顺序反了（先 fill 再限宽）图片会撑出格子，几本书的封面就会互相压边
            Color.clear
                .aspectRatio(0.68, contentMode: .fit)
                .overlay { CoverImage(book: book) }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
                .overlay(alignment: .topTrailing) {
                    Text(book.ext.uppercased())
                        .font(.system(size: 8, weight: .bold))
                        .padding(.horizontal, 5).padding(.vertical, 3)
                        .background(.black.opacity(0.55), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(6)
                }

            Text(book.title)
                .font(.footnote.weight(.medium))
                .lineLimit(2)
                .foregroundStyle(.primary)

            if book.progress > 0.001 {
                ProgressView(value: book.progress)
                    .tint(.accentColor)
                Text(String(format: String(localized: "%d%% read"), Int(book.progress * 100)))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            } else {
                Text(book.author.isEmpty ? String(localized: "Not Started") : book.author)
                    .font(.system(size: 10))
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
