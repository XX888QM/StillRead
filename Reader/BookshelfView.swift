import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import ImageIO

struct BookshelfView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Query private var books: [Book]

    @AppStorage("shelf.sort") private var sort: SortKey = .recent
    @State private var showImporter = false
    @State private var activeImports = 0
    @State private var importingSources: Set<ImportService.StagedSource> = []
    @State private var scanning = false
    @State private var alertTitle: LocalizedStringKey = "Bookshelf"
    @State private var alertText: String?
    @State private var openedBook: Book?
    @State private var showSettings = false
    @State private var bookPendingDeletion: Book?
    @State private var bookPendingReset: Book?
    @State private var pendingDuplicates: [DuplicateImport] = []
    @State private var duplicatePrompt: DuplicateImport?
    @State private var duplicateDialogOpen = false
    @State private var duplicateAvailable = false
    @State private var pendingImported = 0
    @State private var pendingFailures: [String] = []
    @State private var bookPendingRename: Book?
    @State private var renameText = ""

    enum SortKey: String, CaseIterable {
        case recent, added, title

        var label: LocalizedStringKey {
            switch self {
            case .recent: return "Recently Read"
            case .added: return "Date Added"
            case .title: return "Title"
            }
        }
    }

    private struct ExistingBook: Sendable {
        let bookID: String
        let title: String
        let fileURL: URL
        let byteCount: Int64
        let sourceDigest: String?
    }

    private struct DuplicateImport: Identifiable, Sendable {
        let id = UUID()
        let sourceName: String
        let existingBookID: String
        let existingTitle: String
        let stagedURL: URL
        let digest: String
        /// Finder/Inbox 的暂存副本只有在用户完成选择后才清理；外部原件永远是 nil。
        let stagedSourceToRemove: ImportService.StagedSource?
    }

    private struct ImportOutcome: Sendable {
        let imported: Int
        let duplicates: [DuplicateImport]
        let failures: [String]
        let importedID: String?
    }

    private var importing: Bool { activeImports > 0 }
    private var duplicateTitle: LocalizedStringKey {
        duplicateAvailable ? "This book is already in your bookshelf" : "Can't Open This Book"
    }

    private var canPresentImportResult: Bool {
        !importing && !duplicateDialogOpen && duplicatePrompt == nil && openedBook == nil &&
        !showSettings && !showImporter && alertText == nil && bookPendingDeletion == nil &&
        bookPendingReset == nil && bookPendingRename == nil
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
        // 同一轮渲染复用结果，避免空态判断和网格各自排序、筛选整套书架。
        let displayedBooks = shown
        NavigationStack {
            Group {
                if books.isEmpty {
                    ContentUnavailableView {
                        Label("Bookshelf Empty", systemImage: "books.vertical")
                    } description: {
                        Text("Tap + in the top right to import an EPUB, PDF, or TXT file.\nOr open a book file in another app, tap Share, and choose StillRead.")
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
                        if !search.isEmpty && displayedBooks.isEmpty {
                            ContentUnavailableView.search(text: search)
                                .padding(.top, 60)
                        }
                        LazyVGrid(columns: columns, spacing: 24) {
                            ForEach(displayedBooks) { book in
                                Button { openedBook = book } label: {
                                    BookCell(book: book)
                                        .contentShape(Rectangle())
                                }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button("Rename", systemImage: "pencil") {
                                            renameText = book.title
                                            bookPendingRename = book
                                        }
                                        Button("Reset Progress", systemImage: "arrow.counterclockwise") {
                                            bookPendingReset = book
                                        }
                                        Button("Delete", systemImage: "trash", role: .destructive) {
                                            bookPendingDeletion = book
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
            .alert(alertTitle, isPresented: Binding(get: { alertText != nil },
                                                    set: { if !$0 { alertText = nil } })) {
                Button("OK") { alertText = nil }
            } message: {
                Text(alertText ?? "")
            }
            .alert("Rename", isPresented: Binding(get: { bookPendingRename != nil },
                                          set: { if !$0 { bookPendingRename = nil } })) {
                TextField("Title", text: $renameText)
                Button("Cancel", role: .cancel) { bookPendingRename = nil }
                Button("OK") { rename() }
            }
            .confirmationDialog("Reset reading progress?", isPresented: Binding(
                get: { bookPendingReset != nil }, set: { if !$0 { bookPendingReset = nil } }
            ), titleVisibility: .visible) {
                Button("Reset Progress", role: .destructive) {
                    if let bookPendingReset { resetProgress(bookPendingReset) }
                    bookPendingReset = nil
                }
                Button("Cancel", role: .cancel) { bookPendingReset = nil }
            } message: {
                Text("This returns the book to the beginning. Bookmarks and highlights stay.")
            }
            .confirmationDialog("Delete this book?", isPresented: Binding(
                get: { bookPendingDeletion != nil }, set: { if !$0 { bookPendingDeletion = nil } }
            ), titleVisibility: .visible) {
                Button("Delete Book", role: .destructive) {
                    if let bookPendingDeletion { delete(bookPendingDeletion) }
                    bookPendingDeletion = nil
                }
                Button("Cancel", role: .cancel) { bookPendingDeletion = nil }
            } message: {
                Text("This removes the app copy, reading progress, bookmarks, and highlights. Your original file outside the app is not deleted.")
            }
            .confirmationDialog(duplicateTitle, isPresented: $duplicateDialogOpen, titleVisibility: .visible) {
                if duplicateAvailable { Button("Open Existing") { openExistingDuplicate() } }
                Button("Import Another Copy") { importAnotherCopy() }
                Button("Skip", role: .cancel) { skipDuplicate() }
            } message: {
                if let duplicatePrompt {
                    if duplicateAvailable {
                        Text(String(format: String(localized: "%@ has the same contents as %@."),
                                    duplicatePrompt.sourceName, duplicatePrompt.existingTitle))
                    } else {
                        Text(String(format: String(localized: "%@: %@"), duplicatePrompt.existingTitle,
                                    String(localized: "The file may be damaged or deleted.")))
                    }
                }
            }
            .onChange(of: duplicateDialogOpen) { _, isOpen in
                guard !isOpen else { return }
                if let duplicatePrompt {
                    discardDuplicateStaging(duplicatePrompt)
                    self.duplicatePrompt = nil
                }
            }
            .onChange(of: canPresentImportResult) { _, ready in
                guard ready, !pendingDuplicates.isEmpty || pendingImported > 0 || !pendingFailures.isEmpty else { return }
                // Let UIKit finish dismissing the current popover before presenting the next one.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(500))
                    presentNextDuplicate()
                }
            }
            .task {
                // Retry only recorded deletions; an interrupted pre-commit intent keeps its book.
                do {
                    try DeletionRecovery.app.recover(in: context.container)
                } catch {
                    alertTitle = "Bookshelf"
                    alertText = error.localizedDescription
                }
                do {
                    try RestoreRecovery.recoverOnce(in: context.container)
                } catch {
                    alertTitle = "Bookshelf"
                    alertText = error.localizedDescription
                    return
                }
                ImportService.cleanupOldImportSnapshots()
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
            .onOpenURL { importURLs([$0], removeStagedSources: true, openWhenDone: true) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active, openedBook == nil, !showSettings, !showImporter {
                    Task { await scanInbox() }
                }
            }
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
            if case .failure(let e) = result {
                alertTitle = "Import Failed"
                alertText = e.localizedDescription
            }
            return
        }
        importURLs(urls, openWhenDone: true)
    }

    private func importURLs(_ urls: [URL], removeStagedSources: Bool = false, openWhenDone: Bool = false) {
        // 从「文件」App 选来的文件要先申请访问权
        let candidates = urls.compactMap {
            ImportService.receive($0, active: &importingSources, captureImmediately: openWhenDone && urls.count == 1)
        }
        guard !candidates.isEmpty else { return }
        activeImports += 1
        let container = context.container
        let updateFailure = String(localized: "The bookshelf could not be updated. The original files were kept: %@")
        BookImportTransaction.enqueue {
            defer {
                importingSources.subtract(candidates.compactMap(\.source))
                activeImports -= 1
                presentNextDuplicate()
            }
            let existingBooks: [ExistingBook]
            do {
                try RestoreRecovery.recoverOnce(in: container)
                let persisted = ModelContext(container)
                existingBooks = try persisted.fetch(FetchDescriptor<Book>()).map { book in
                    let values = try? book.fileURL.resourceValues(forKeys: [.fileSizeKey])
                    return ExistingBook(bookID: book.bookID, title: book.title, fileURL: book.fileURL,
                                        byteCount: values?.fileSize.map(Int64.init) ?? -1, sourceDigest: book.sourceDigest)
                }
            } catch {
                pendingFailures.append(String(format: updateFailure, error.localizedDescription))
                for candidate in candidates {
                    if let snapshot = try? await candidate.snapshot.value { ImportService.discardStagedDuplicate(snapshot.url) }
                }
                return
            }
            // 拷贝/解压/取封面全放后台，几百 MB 的 PDF 也不卡界面；
            // 回到主线程才建 Book 入库（@Model 不能跨线程传）
            let outcome = await Task.detached(priority: .userInitiated) { () -> ImportOutcome in
                var imported = 0
                var importedID: String?
                var failures: [String] = []
                var duplicates: [DuplicateImport] = []
                var knownContents: [String: ExistingBook] = [:]
                var knownFileDigests: [URL: String] = [:]
                for candidate in candidates {
                    let url = candidate.url
                    let stagedSource = removeStagedSources ? candidate.source : nil
                    do {
                        let snapshot = try await candidate.snapshot.value
                        var retainSnapshot = false
                        defer { if !retainSnapshot { ImportService.discardStagedDuplicate(snapshot.url) } }
                        let digest = snapshot.digest
                        let sourceValues = try? snapshot.url.resourceValues(forKeys: [.fileSizeKey])
                        let size = sourceValues?.fileSize.map(Int64.init) ?? -1
                        if knownContents[digest] == nil {
                            for existing in existingBooks where existing.byteCount == size &&
                                    FileManager.default.fileExists(atPath: existing.fileURL.path) {
                                let existingDigest: String
                                if let cached = knownFileDigests[existing.fileURL] {
                                    existingDigest = cached
                                } else {
                                    existingDigest = try ContentFingerprint.digest(of: existing.fileURL)
                                    knownFileDigests[existing.fileURL] = existingDigest
                                }
                                if existing.sourceDigest == nil || existing.sourceDigest == existingDigest {
                                    knownContents[existingDigest] = existing
                                }
                            }
                        }
                        if let existing = knownContents[digest] {
                            duplicates.append(DuplicateImport(sourceName: url.lastPathComponent,
                                                              existingBookID: existing.bookID,
                                                              existingTitle: existing.title,
                                                              stagedURL: snapshot.url,
                                                              digest: digest,
                                                              stagedSourceToRemove: stagedSource))
                            retainSnapshot = true
                            continue
                        }
                        let draft = try ImportService.prepare(from: snapshot.url, digest: digest, stagedSource: stagedSource)
                        do {
                            try await BookImportTransaction.insert(draft, in: container)
                        } catch {
                            // 数据库没有接受这些书，清理本轮 prepare() 产生的私有副本；原文件仍在。
                            failures.append("\(url.lastPathComponent): " + String(format: updateFailure, error.localizedDescription))
                            continue
                        }
                        imported += 1
                        importedID = draft.bookID
                        knownContents[digest] = ExistingBook(bookID: draft.bookID,
                                                              title: draft.title,
                                                              fileURL: Paths.books.appendingPathComponent("\(draft.bookID).\(draft.ext)"),
                                                              byteCount: size, sourceDigest: draft.sourceDigest)
                        if let stagedSource { ImportService.markStagedSourceHandled(stagedSource, matching: digest, bookID: draft.bookID) }
                    } catch {
                        failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                return ImportOutcome(imported: imported, duplicates: duplicates, failures: failures, importedID: importedID)
            }.value
            pendingDuplicates += outcome.duplicates
            if openWhenDone, activeImports == 1, outcome.imported == 1, pendingDuplicates.isEmpty, outcome.failures.isEmpty,
               openedBook == nil, !showSettings, duplicatePrompt == nil, alertText == nil, let id = outcome.importedID,
               let book = try? context.fetch(FetchDescriptor<Book>(predicate: #Predicate { $0.bookID == id })).first {
                openedBook = book
            } else {
                pendingImported += outcome.imported
                pendingFailures += outcome.failures
            }
        }
    }

    private func scanInbox() async {
        guard !scanning, !importing, duplicatePrompt == nil, pendingDuplicates.isEmpty else { return }
        scanning = true
        defer { scanning = false }
        let urls = await Task.detached(priority: .utility) { ImportService.inboxURLs() }.value
        importURLs(urls, removeStagedSources: true)
    }

    private func delete(_ book: Book) {
        let title = book.title
        // 阅读页可能刚写了进度但还未落盘；先提交主 context，避免独立删除后旧对象又被保存回来。
        do {
            try context.save()
            try DeletionRecovery.app.record(bookID: book.bookID, ext: book.ext)
            let didDelete = try BookDeletionTransaction.delete(bookID: book.bookID,
                                                                in: context.container)
            guard didDelete else { return }
        } catch {
            alertTitle = "Delete Book"
            alertText = String(format: String(localized: "Could not delete %@. Nothing was removed: %@"),
                               book.title, error.localizedDescription)
            return
        }
        do {
            try DeletionRecovery.app.recover(in: context.container)
        } catch {
            alertTitle = "Delete Book"
            alertText = String(format: String(localized: "%@ was removed from the bookshelf, but some local files could not be cleaned up: %@."),
                               title, error.localizedDescription)
        }
    }

    private func rename() {
        guard let book = bookPendingRename else { return }
        bookPendingRename = nil
        let name = String(renameText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        guard !name.isEmpty, name != book.title else { return }
        let oldTitle = book.title, oldTextTitle = book.textTitle
        if book.format == .txt, book.textTitle.isEmpty { book.textTitle = oldTitle }
        book.title = name
        do {
            try context.save()
        } catch {
            book.title = oldTitle
            book.textTitle = oldTextTitle
            alertTitle = "Rename"
            alertText = String(format: String(localized: "The bookshelf could not be updated. The original files were kept: %@"),
                               error.localizedDescription)
        }
    }

    private func resetProgress(_ book: Book) {
        let oldChapter = book.chapterIndex
        let oldRatio = book.scrollRatio
        let oldOffset = book.readingOffset
        let oldPage = book.pdfPage
        let oldOpenedAt = book.lastOpenedAt
        book.chapterIndex = 0
        book.scrollRatio = 0
        book.readingOffset = -1
        book.pdfPage = 0
        book.lastOpenedAt = nil
        do {
            try context.save()
        } catch {
            book.chapterIndex = oldChapter
            book.scrollRatio = oldRatio
            book.readingOffset = oldOffset
            book.pdfPage = oldPage
            book.lastOpenedAt = oldOpenedAt
            alertTitle = "Reset Progress"
            alertText = String(format: String(localized: "Could not reset progress for %@: %@"),
                               book.title, error.localizedDescription)
        }
    }

    private func presentNextDuplicate() {
        guard canPresentImportResult else { return }
        guard !pendingDuplicates.isEmpty else {
            showImportResult()
            return
        }
        let next = pendingDuplicates.removeFirst()
        duplicatePrompt = next
        duplicateAvailable = duplicateBook(next) != nil
        duplicateDialogOpen = true
    }

    private func duplicateBook(_ duplicate: DuplicateImport) -> Book? {
        let id = duplicate.existingBookID
        guard let book = try? context.fetch(FetchDescriptor<Book>(predicate: #Predicate { $0.bookID == id })).first,
              !book.isDeleted, FileManager.default.fileExists(atPath: book.fileURL.path) else { return nil }
        return book
    }

    private func openExistingDuplicate() {
        guard let duplicatePrompt else { return }
        self.duplicatePrompt = nil
        guard let existing = duplicateBook(duplicatePrompt) else {
            pendingDuplicates.insert(duplicatePrompt, at: 0)
            return
        }
        openedBook = existing
        discardDuplicateStaging(duplicatePrompt)
    }

    private func importAnotherCopy() {
        guard let duplicatePrompt else { return }
        let stagedURL = duplicatePrompt.stagedURL
        let sourceName = duplicatePrompt.sourceName
        let stagedSourceToRemove = duplicatePrompt.stagedSourceToRemove
        let digest = duplicatePrompt.digest
        self.duplicatePrompt = nil
        activeImports += 1
        BookImportTransaction.enqueue {
            defer {
                ImportService.discardStagedDuplicate(stagedURL)
                activeImports -= 1
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(500))
                    presentNextDuplicate()
                }
            }
            do {
                try RestoreRecovery.recoverOnce(in: context.container)
                let draft = try await Task.detached(priority: .userInitiated) {
                    try ImportService.prepare(from: stagedURL, digest: digest, stagedSource: stagedSourceToRemove)
                }.value
                try BookImportTransaction.insert(draft, in: context.container)
                pendingImported += 1
                if let stagedSource = stagedSourceToRemove {
                    await Task.detached(priority: .utility) {
                        ImportService.markStagedSourceHandled(stagedSource, matching: digest, bookID: draft.bookID)
                    }.value
                }
            } catch {
                pendingFailures.append(String(format: String(localized: "%@: %@"), sourceName, error.localizedDescription))
            }
        }
    }

    private func skipDuplicate() {
        guard let duplicatePrompt else { return }
        // Skip 表示用户没有确认处理 Finder 暂存件，保留原件以免误删；仅删我们自己的选择副本。
        discardDuplicateStaging(duplicatePrompt)
        self.duplicatePrompt = nil
    }

    private func discardDuplicateStaging(_ duplicate: DuplicateImport) {
        ImportService.discardStagedDuplicate(duplicate.stagedURL)
        if duplicateAvailable, let stagedSource = duplicate.stagedSourceToRemove {
            let digest = duplicate.digest
            let bookID = duplicate.existingBookID
            Task.detached(priority: .utility) { ImportService.markStagedSourceHandled(stagedSource, matching: digest, bookID: bookID) }
        }
    }

    private func showImportResult() {
        var lines: [String] = []
        if pendingImported > 0 {
            lines.append(String.localizedStringWithFormat(
                NSLocalizedString("Imported %d book(s).", comment: "导入成功数量"), pendingImported))
        }
        if !pendingFailures.isEmpty {
            lines.append(String(format: String(localized: "Failed:\n%@"), pendingFailures.joined(separator: "\n")))
        }
        guard !lines.isEmpty else { return }
        alertTitle = pendingImported == 0 ? "Import Failed" : "Import Complete"
        alertText = lines.joined(separator: "\n\n")
        pendingImported = 0
        pendingFailures = []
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
            if let img = Self.thumbnail(for: book) {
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

    private static let thumbnails = NSCache<NSString, UIImage>()

    private static func thumbnail(for book: Book) -> UIImage? {
        let key = book.bookID as NSString
        if let cached = thumbnails.object(forKey: key) { return cached }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 600]
        guard let source = CGImageSourceCreateWithURL(book.coverURL as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let thumbnail = UIImage(cgImage: image)
        thumbnails.setObject(thumbnail, forKey: key)
        return thumbnail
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
