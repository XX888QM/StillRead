import Foundation
import SwiftData

// BackupService 的公开依赖；命令行自检不链接 iOS 的 SwiftUI 设置界面。
enum SettingsKey {
    static let theme = "read.theme"
    static let fontScale = "read.fontScale"
    static let lineHeight = "read.lineHeight"
    static let fontName = "read.fontName"
    static let speechRate = "read.speechRate"
    static let margin = "read.margin"
    static let autoScrollSpeed = "read.autoScrollSpeed"
    static let followSystemDark = "read.followSystemDark"
}

enum ReadTheme: String { case light, sepia, green, dark }
enum ReadFont: String { case system, songti, heiti, kaiti }

@main
struct BackupServiceCheck {
    static func main() async throws {
        let fm = FileManager.default
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              URL(fileURLWithPath: home).resolvingSymlinksInPath().path == Paths.documents.deletingLastPathComponent().resolvingSymlinksInPath().path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        Paths.ensure()
        let id = UUID().uuidString
        let source = Paths.books.appendingPathComponent("\(id).epub")
        let sourceCover = Paths.covers.appendingPathComponent("\(id).png")
        defer { try? fm.removeItem(at: source) }
        defer { try? fm.removeItem(at: sourceCover) }
        try Data("test ebook".utf8).write(to: source)
        let coverData = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=")!
        try coverData.write(to: sourceCover)
        try await checkLargeLibrary(coverData: coverData)

        let book = Book(bookID: id, title: "备份测试", author: "作者", ext: "epub", totalUnits: 4)
        book.chapterIndex = 2
        book.scrollRatio = 0.25
        book.readingOffset = 456
        book.textLayout = 1
        book.textTitle = "原文件名"
        book.sourceDigest = try ContentFingerprint.digest(of: source)
        book.lastOpenedAt = Date()
        let mark = Highlight(bookID: id, kind: "bookmark", chapterIndex: 2,
                             scrollRatio: 0.25, text: "第一个书签")
        mark.bookmarkOffset = 456

        let sliderMaximum = 1.2 + 12 * 0.1
        precondition(sliderMaximum > 2.4)
        UserDefaults.standard.set(sliderMaximum, forKey: SettingsKey.lineHeight)
        let plan = try await MainActor.run { try BackupService.prepareExport(books: [book], highlights: [mark]) }
        try Data("fake ebook".utf8).write(to: source, options: .atomic)
        do {
            _ = try await BackupService.createArchive(from: plan)
            preconditionFailure("导出期间替换的书不能沿用原书标记")
        } catch BackupService.BackupError.invalidExportData {}
        try Data("test ebook".utf8).write(to: source)
        try Data("not an image".utf8).write(to: sourceCover)
        let coverlessPlan = try await MainActor.run { try BackupService.prepareExport(books: [book], highlights: [mark]) }
        let coverlessArchive = try await BackupService.createArchive(from: coverlessPlan)
        defer { try? fm.removeItem(at: coverlessArchive) }
        let coverlessPreview = try BackupService.prepareRestore(from: coverlessArchive, existingBookIDs: [])
        precondition(coverlessPreview.bookCount == 1 &&
                     fm.fileExists(atPath: coverlessPreview.stagedDirectory.appendingPathComponent("books/\(id).epub").path) &&
                     !fm.fileExists(atPath: coverlessPreview.stagedDirectory.appendingPathComponent("covers/\(id).png").path),
                     "invalid cover must be skipped without blocking the export")
        BackupService.discard(coverlessPreview)
        try coverData.write(to: sourceCover)
        let missing = Book(bookID: UUID().uuidString, title: "文件丢了的书", author: "", ext: "epub", totalUnits: 1)
        do {
            _ = try await MainActor.run { try BackupService.prepareExport(books: [book, missing], highlights: [mark]) }
            preconditionFailure("missing book file must be reported by title")
        } catch BackupService.BackupError.missingBookFile(let name) {
            precondition(name == "文件丢了的书")
        }
        let archive = try await BackupService.createArchive(from: plan)
        let secondArchive = try await BackupService.createArchive(from: plan)
        assert(archive != secondArchive && FileManager.default.fileExists(atPath: archive.path) &&
               FileManager.default.fileExists(atPath: secondArchive.path),
               "连续导出不能覆盖仍交给系统保存面板的上一份临时备份")
        defer { try? fm.removeItem(at: archive) }
        defer { try? fm.removeItem(at: secondArchive) }

        // 清单先读入并决定精确白名单；即使条目名字看起来合法，未声明的书也不能写进 staging。
        let manifestData = try Zip.readStoredEntry(archive, named: "manifest.json", limits: .backup, allowingName: { _ in true })
        let extraDirectory = fm.temporaryDirectory.appendingPathComponent("stillread-extra-entry-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: extraDirectory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: extraDirectory) }
        let manifestCopy = extraDirectory.appendingPathComponent("manifest.json")
        let extraBook = extraDirectory.appendingPathComponent("\(UUID().uuidString).epub")
        try manifestData.write(to: manifestCopy)
        try Data("undeclared".utf8).write(to: extraBook)
        let undeclaredArchive = extraDirectory.appendingPathComponent("undeclared.stillreadbackup")
        try Zip.createStored(entries: [(manifestCopy, "manifest.json"), (source, "books/\(id).epub"),
                                       (extraBook, "books/\(extraBook.deletingPathExtension().lastPathComponent).epub")],
                             to: undeclaredArchive)
        do {
            _ = try BackupService.prepareRestore(from: undeclaredArchive, existingBookIDs: [])
            assertionFailure("未在 manifest 声明的书不该恢复")
        } catch BackupService.BackupError.malformed {}
        let exportedManifest = try JSONSerialization.jsonObject(with: manifestData) as! [String: Any]
        precondition(exportedManifest["version"] as? Int == 2)
        precondition((exportedManifest["books"] as! [[String: Any]])[0]["sourceDigest"] as? String == book.sourceDigest)
        precondition((exportedManifest["settings"] as! [String: Any])["lineHeight"] as? Double == 2.4,
                     "export must clamp the slider's overshoot")
        func tamperedArchive(_ name: String, _ mutate: (inout [String: Any]) -> Void) throws -> URL {
            var manifest = exportedManifest
            mutate(&manifest)
            let ext = (manifest["books"] as! [[String: Any]])[0]["ext"] as! String
            try JSONSerialization.data(withJSONObject: manifest).write(to: manifestCopy)
            let url = extraDirectory.appendingPathComponent("\(name).stillreadbackup")
            try Zip.createStored(entries: [(manifestCopy, "manifest.json"), (source, "books/\(id).\(ext)"),
                                           (sourceCover, "covers/\(id).png")], to: url)
            return url
        }
        func settingLineHeight(_ value: Double) -> (inout [String: Any]) -> Void {
            { manifest in
                var settings = manifest["settings"] as! [String: Any]
                settings["lineHeight"] = value
                manifest["settings"] = settings
            }
        }
        func settingBookField(_ key: String, _ value: Any?) -> (inout [String: Any]) -> Void {
            { manifest in
                var books = manifest["books"] as! [[String: Any]]
                books[0][key] = value
                manifest["books"] = books
            }
        }
        func settingMarkField(_ key: String, _ value: Int) -> (inout [String: Any]) -> Void {
            { manifest in
                var marks = manifest["highlights"] as! [[String: Any]]
                marks[0][key] = value
                manifest["highlights"] = marks
            }
        }
        func txtTitles(_ title: String, _ original: String?) -> (inout [String: Any]) -> Void {
            { manifest in
                var books = manifest["books"] as! [[String: Any]]
                books[0]["ext"] = "txt"
                books[0]["title"] = title
                books[0]["textTitle"] = original
                manifest["books"] = books
                manifest["version"] = 3
            }
        }
        let maxTitle = String(repeating: "书", count: 1_365) + "!"
        let longTitle = maxTitle + "!"
        let boundary = try tamperedArchive("txt-boundary", txtTitles(maxTitle, maxTitle))
        BackupService.discard(try BackupService.prepareRestore(from: boundary, existingBookIDs: []))
        let legacyArchive = try tamperedArchive("legacy-line-height") { manifest in
            settingLineHeight(sliderMaximum)(&manifest)
            settingBookField("sourceDigest", nil)(&manifest)
        }
        let rejected = [try tamperedArchive("line-height", settingLineHeight(5)),
                        try tamperedArchive("txt-title", txtTitles(longTitle, nil)),
                        try tamperedArchive("txt-fallback", txtTitles(longTitle, "")),
                        try tamperedArchive("txt-original", txtTitles("改名", longTitle)),
                        try tamperedArchive("digest", settingBookField("sourceDigest", String(repeating: "0", count: 64))),
                        try tamperedArchive("pdf-page", settingBookField("pdfPage", Int.max)),
                        try tamperedArchive("chapter", settingBookField("chapterIndex", Int.max)),
                        try tamperedArchive("mark-page", settingMarkField("pageIndex", .max)),
                        try tamperedArchive("mark-chapter", settingMarkField("chapterIndex", .max))]
        for archive in rejected {
            do {
                _ = try BackupService.prepareRestore(from: archive, existingBookIDs: [])
                preconditionFailure("out-of-range manifest must be rejected: \(archive.lastPathComponent)")
            } catch BackupService.BackupError.malformed {}
        }
        try fm.removeItem(at: source)
        try fm.removeItem(at: sourceCover)  // 模拟在另一台空设备恢复，目标 ID 不冲突。
        try await checkBlockedCovers(archive, id: id)

        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Book.self, Highlight.self, configurations: configuration)
        let context = ModelContext(container)
        let changed = try BackupService.prepareRestore(from: archive, existingBookIDs: [])
        defer { BackupService.discard(changed) }
        try Data("fake ebook".utf8).write(to: changed.stagedDirectory.appendingPathComponent("books/\(id).epub"))
        do {
            _ = try await BackupService.apply(changed, existingBookIDs: [], context: context, duplicateConflicts: false)
            preconditionFailure("确认前替换的暂存文件不能入库")
        } catch BackupService.BackupError.malformed {}
        let transactions = try fm.contentsOfDirectory(atPath: RestoreRecovery.app.directory.path)
        let savedBooks = try context.fetchCount(FetchDescriptor<Book>())
        let savedMarks = try context.fetchCount(FetchDescriptor<Highlight>())
        precondition(!fm.fileExists(atPath: source.path) && transactions.isEmpty && savedBooks == 0 && savedMarks == 0)
        let preview = try BackupService.prepareRestore(from: archive, existingBookIDs: [])
        assert(preview.conflictingBookCount == 0, "空书库不应冲突")

        // 恢复不能顺带提交或回滚用户此刻尚未保存的阅读改动。
        let pending = Book(bookID: UUID().uuidString, title: "尚未保存的书", author: "", ext: "txt", totalUnits: 1)
        context.insert(pending)
        assert(context.hasChanges, "测试前应有待保存改动")
        let first = try await BackupService.apply(preview, existingBookIDs: [], context: context, duplicateConflicts: false)
        assert(first.restoredBookCount == 1 && first.restoredMarkCount == 1 && first.restoredAsCopies == 0,
               "第一次恢复计数不对")
        assert(context.hasChanges, "恢复不能顺带提交用户原有的待保存改动")
        let verifier = ModelContext(container)
        let persistedPending = try verifier.fetch(FetchDescriptor<Book>()).contains { $0.bookID == pending.bookID }
        assert(!persistedPending, "恢复不能把用户原有的待保存改动一起写入数据库")

        let restoredBooks = try context.fetch(FetchDescriptor<Book>())
        let restoredMarks = try context.fetch(FetchDescriptor<Highlight>())
        guard let restored = restoredBooks.first(where: { $0.bookID == id }), let restoredMark = restoredMarks.first else {
            fatalError("恢复后缺少数据")
        }
        assert(restored.bookID == id && restored.readingOffset == 456, "阅读位置没有恢复")
        precondition(restored.sourceDigest == book.sourceDigest)
        assert(restored.textLayout == 1 && restored.textTitle == "原文件名", "TXT 分章方式没有恢复")
        assert(restoredMark.bookmarkOffset == 456 && restoredMark.text == "第一个书签", "书签没有恢复")
        assert(fm.fileExists(atPath: restored.fileURL.path), "书籍文件没有恢复")
        let restoredCover = try Data(contentsOf: restored.coverURL)
        assert(restoredCover == coverData, "封面没有恢复")

        // 再恢复同一份备份必须明确冲突；选择副本后原书和新书都保留。
        UserDefaults.standard.removeObject(forKey: SettingsKey.lineHeight)
        let conflict = try BackupService.prepareRestore(from: legacyArchive, existingBookIDs: [id])
        assert(conflict.conflictingBookCount == 1, "重复恢复应提示冲突")
        let second = try await BackupService.apply(conflict, existingBookIDs: [id], context: context, duplicateConflicts: true)
        assert(second.restoredAsCopies == 1, "冲突恢复应创建副本")
        precondition(UserDefaults.standard.object(forKey: SettingsKey.lineHeight) as? Double == 2.4,
                     "a backup exported at the slider maximum must restore, clamped back into range")
        let afterCopy = try context.fetch(FetchDescriptor<Book>())
        let restoredCopies = afterCopy.filter { $0.title == "备份测试" }
        assert(restoredCopies.count == 2 && Set(restoredCopies.map(\.bookID)).count == 2, "副本覆盖或丢失了原书")
        precondition(restoredCopies.first { $0.bookID != id }?.sourceDigest == nil)

        for item in afterCopy {
            try? fm.removeItem(at: item.fileURL)
            try? fm.removeItem(at: item.coverURL)
        }

        // 不能导出当前恢复器在低内存设备上无法安全打开的单文件备份。
        let oversizedID = UUID().uuidString
        let oversizedURL = Paths.books.appendingPathComponent("\(oversizedID).pdf")
        fm.createFile(atPath: oversizedURL.path, contents: nil)
        let oversizedHandle = try FileHandle(forWritingTo: oversizedURL)
        try oversizedHandle.truncate(atOffset: UInt64(Zip.Limits.backup.maxEntryBytes + 1))
        try oversizedHandle.close()
        defer { try? fm.removeItem(at: oversizedURL) }
        let oversized = Book(bookID: oversizedID, title: "太大的书", author: "", ext: "pdf", totalUnits: 1)
        do {
            _ = try await MainActor.run { try BackupService.prepareExport(books: [oversized], highlights: []) }
            assertionFailure("无法安全恢复的超大单文件不能导出")
        } catch BackupService.BackupError.archiveTooLarge {}

        // 多本小书合起来超过 ZIP 本体上限也不能生成一份“导出成功但恢复必失败”的文件。
        var aggregateBooks: [Book] = []
        var aggregateURLs: [URL] = []
        for _ in 0..<5 {
            let aggregateID = UUID().uuidString
            let aggregateURL = Paths.books.appendingPathComponent("\(aggregateID).epub")
            fm.createFile(atPath: aggregateURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: aggregateURL)
            try handle.truncate(atOffset: 1_000_000_000)
            try handle.close()
            aggregateURLs.append(aggregateURL)
            aggregateBooks.append(Book(bookID: aggregateID, title: "聚合边界", author: "", ext: "epub", totalUnits: 1))
        }
        defer { aggregateURLs.forEach { try? fm.removeItem(at: $0) } }
        let aggregatePlan = try await MainActor.run {
            try BackupService.prepareExport(books: aggregateBooks, highlights: [])
        }
        do {
            _ = try await BackupService.createArchive(from: aggregatePlan)
            assertionFailure("总量超限的备份不能导出")
        } catch BackupService.BackupError.archiveTooLarge {}

        // 备份来源只能是应用自己管理的常规文件，符号链接不能跟着打包到其他位置。
        let linkID = UUID().uuidString
        let linkURL = Paths.books.appendingPathComponent("\(linkID).txt")
        try fm.createSymbolicLink(at: linkURL, withDestinationURL: source)
        defer { try? fm.removeItem(at: linkURL) }
        let linked = Book(bookID: linkID, title: "链接书", author: "", ext: "txt", totalUnits: 1)
        do {
            _ = try await MainActor.run { try BackupService.prepareExport(books: [linked], highlights: []) }
            assertionFailure("符号链接不该被导出")
        } catch BackupService.BackupError.missingBookFile {}
        let exportStorageError = BackupService.BackupError.insufficientExportSpace
        assert(exportStorageError.errorDescription == "Not enough storage to create this backup.",
               "导出空间不足不能沿用恢复失败文案")
        let invalidExport = BackupService.BackupError.invalidExportData
        assert(invalidExport.errorDescription == "This library contains invalid data and can't be backed up safely.",
               "无效本地数据应在导出前明确拒绝")

        let duplicateID = UUID().uuidString
        let duplicateURL = Paths.books.appendingPathComponent("\(duplicateID).epub")
        try Data("duplicate".utf8).write(to: duplicateURL)
        defer { try? fm.removeItem(at: duplicateURL) }
        let duplicateA = Book(bookID: duplicateID, title: "A", author: "", ext: "epub", totalUnits: 1)
        let duplicateB = Book(bookID: duplicateID, title: "B", author: "", ext: "epub", totalUnits: 1)
        do {
            _ = try await MainActor.run { try BackupService.prepareExport(books: [duplicateA, duplicateB], highlights: []) }
            assertionFailure("重复 bookID 不该导出")
        } catch BackupService.BackupError.invalidExportData {}
        let orphan = Highlight(bookID: UUID().uuidString, kind: "bookmark", chapterIndex: 0, text: "孤儿标记")
        do {
            _ = try await MainActor.run { try BackupService.prepareExport(books: [duplicateA], highlights: [orphan]) }
            assertionFailure("孤儿标记不该导出")
        } catch BackupService.BackupError.invalidExportData {}
        print("✅ 全部通过：备份恢复 / 封面与精确位置 / 冲突副本不覆盖原书 / 导出恢复边界一致")
    }

    @MainActor
    static func checkBlockedCovers(_ archive: URL, id: String) async throws {
        let fm = FileManager.default
        guard rmdir(Paths.covers.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let blocker = Paths.documents.appendingPathComponent("Covers", isDirectory: false)
        let retained = Data("existing file".utf8)
        try retained.write(to: blocker, options: .withoutOverwriting)
        let identity = try BookFileIdentity(blocker)
        defer {
            try? identity?.removeFile(at: blocker)
            Paths.ensure()
        }
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Book.self, Highlight.self, configurations: config)
        let context = ModelContext(container)
        let preview = try BackupService.prepareRestore(from: archive, existingBookIDs: [])
        defer { BackupService.discard(preview) }
        let result = try await BackupService.apply(preview, existingBookIDs: [], context: context, duplicateConflicts: false)
        let books = try context.fetch(FetchDescriptor<Book>())
        let marks = try context.fetch(FetchDescriptor<Highlight>())
        precondition(result.restoredBookCount == 1 && result.restoredMarkCount == 1)
        precondition(books.map(\.bookID) == [id] && marks.map(\.bookID) == [id] && marks[0].bookmarkOffset == 456)
        let data = try Data(contentsOf: books[0].fileURL)
        try fm.removeItem(at: books[0].fileURL)
        let current = try Data(contentsOf: blocker)
        let transactions = try fm.contentsOfDirectory(atPath: RestoreRecovery.app.directory.path)
        precondition(data == Data("test ebook".utf8) && current == retained && transactions.isEmpty)
    }

    @MainActor
    static func checkLargeLibrary(coverData: Data) async throws {
        let fm = FileManager.default
        let author = String(repeating: "a", count: 65_537)
        let book = Book(bookID: UUID().uuidString, title: "长书", author: author, ext: "txt", totalUnits: 700)
        try Data("读".utf8).write(to: book.fileURL)
        defer { try? fm.removeItem(at: book.fileURL) }
        try coverData.write(to: book.coverURL)
        defer { try? fm.removeItem(at: book.coverURL) }
        func checkVersion(_ expected: Int, highlights: [Highlight] = []) async throws {
            let plan = try BackupService.prepareExport(books: [book], highlights: highlights)
            let url = try await BackupService.createArchive(from: plan)
            defer { try? fm.removeItem(at: url) }
            let data = try Zip.readStoredEntry(url, named: "manifest.json", limits: .backup, allowingName: { _ in true })
            let manifest = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            precondition(manifest["version"] as? Int == expected)
            if !highlights.isEmpty { precondition(data.count > 10 * 1024 * 1024) }
            let preview = try BackupService.prepareRestore(from: url, existingBookIDs: [])
            BackupService.discard(preview)
        }
        book.author = String(repeating: "人", count: 1_001)
        try await checkVersion(3)
        book.author = ""
        try await checkVersion(1)
        book.textLayout = 2
        try await checkVersion(3)
        book.textLayout = 1
        book.author = "作者"
        try await checkVersion(2)
        let text = String(repeating: "读", count: 500)
        let marks = (0..<7_000).map {
            Highlight(bookID: book.bookID, kind: "highlight", chapterIndex: $0 / 10, text: text,
                      startOffset: ($0 % 10) * 500, length: 500)
        }
        try await checkVersion(3, highlights: marks)
        book.textLayout = 0
        book.title = String(repeating: "👨‍👩‍👧‍👦", count: 164)
        precondition(book.title.utf8.count > 4_096)
        do {
            _ = try BackupService.prepareExport(books: [book], highlights: [])
            preconditionFailure("用于分章的超长标题不能导出")
        } catch BackupService.BackupError.invalidExportData {}
        book.textTitle = "长书"
        book.sourceDigest = try ContentFingerprint.digest(of: book.fileURL)
        book.author = author
        let plan = try BackupService.prepareExport(books: [book], highlights: marks)
        let archive = try await BackupService.createArchive(from: plan)
        defer { try? fm.removeItem(at: archive) }
        let size = try Zip.readStoredEntry(archive, named: "manifest.json", limits: .backup, allowingName: { _ in true }).count
        precondition(size > 10 * 1024 * 1024 && size <= Zip.Limits.backup.maxManifestBytes)
        do {
            let tooMany = Array(repeating: marks[0], count: 10_000)
            let large = try BackupService.prepareExport(books: [book], highlights: tooMany)
            _ = try await BackupService.createArchive(from: large)
            preconditionFailure("an oversized manifest cannot be exported")
        } catch BackupService.BackupError.archiveTooLarge {}
        do {
            _ = try BackupService.prepareExport(books: [book], highlights: Array(repeating: marks[0], count: 100_001))
            preconditionFailure("export must enforce the restore record limit")
        } catch BackupService.BackupError.archiveTooLarge {}
        try fm.removeItem(at: book.fileURL)
        let retained = Data("existing cover".utf8)
        try retained.write(to: book.coverURL)
        let preview = try BackupService.prepareRestore(from: archive, existingBookIDs: [])
        defer { BackupService.discard(preview) }
        precondition(preview.markCount == marks.count && preview.conflictingBookCount == 1)
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Book.self, Highlight.self, configurations: config)
        let context = ModelContext(container)
        do {
            _ = try await BackupService.apply(preview, existingBookIDs: [], context: context, duplicateConflicts: false)
            preconditionFailure("an existing cover must not be overwritten")
        } catch BackupService.BackupError.conflicts(1) {}
        let result = try await BackupService.apply(preview, existingBookIDs: [], context: context, duplicateConflicts: true)
        precondition(result.restoredAsCopies == 1 && result.restoredMarkCount == marks.count)
        let copy = try context.fetch(FetchDescriptor<Book>()).first!
        defer { try? fm.removeItem(at: copy.fileURL); try? fm.removeItem(at: copy.coverURL) }
        let currentCover = try Data(contentsOf: book.coverURL)
        let copiedCover = try Data(contentsOf: copy.coverURL)
        precondition(copy.bookID != book.bookID && copy.author == author)
        precondition(copy.title == book.title && copy.textTitle == "长书" && copy.sourceDigest == book.sourceDigest)
        precondition(currentCover == retained && copiedCover == coverData)
        let copyID = copy.bookID
        let count = try context.fetchCount(FetchDescriptor<Highlight>(predicate: #Predicate { $0.bookID == copyID }))
        precondition(count == marks.count)
    }
}
