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
        Paths.ensure()
        let id = UUID().uuidString
        let source = Paths.books.appendingPathComponent("\(id).epub")
        let sourceCover = Paths.covers.appendingPathComponent("\(id).png")
        defer { try? fm.removeItem(at: source) }
        defer { try? fm.removeItem(at: sourceCover) }
        try Data("test ebook".utf8).write(to: source)
        let coverData = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=")!
        try coverData.write(to: sourceCover)

        let book = Book(bookID: id, title: "备份测试", author: "作者", ext: "epub", totalUnits: 4)
        book.chapterIndex = 2
        book.scrollRatio = 0.25
        book.readingOffset = 456
        book.textLayout = 1
        book.textTitle = "原文件名"
        book.lastOpenedAt = Date()
        let mark = Highlight(bookID: id, kind: "bookmark", chapterIndex: 2,
                             scrollRatio: 0.25, text: "第一个书签")
        mark.bookmarkOffset = 456

        let sliderMaximum = 1.2 + 12 * 0.1
        precondition(sliderMaximum > 2.4)
        UserDefaults.standard.set(sliderMaximum, forKey: SettingsKey.lineHeight)
        let plan = try await MainActor.run { try BackupService.prepareExport(books: [book], highlights: [mark]) }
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
        precondition((exportedManifest["settings"] as! [String: Any])["lineHeight"] as? Double == 2.4,
                     "export must clamp the slider's overshoot")
        func tamperedArchive(_ name: String, _ mutate: (inout [String: Any]) -> Void) throws -> URL {
            var manifest = exportedManifest
            mutate(&manifest)
            try JSONSerialization.data(withJSONObject: manifest).write(to: manifestCopy)
            let url = extraDirectory.appendingPathComponent("\(name).stillreadbackup")
            try Zip.createStored(entries: [(manifestCopy, "manifest.json"), (source, "books/\(id).epub"),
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
        func settingBookField(_ key: String, _ value: Int) -> (inout [String: Any]) -> Void {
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
        let legacyArchive = try tamperedArchive("legacy-line-height", settingLineHeight(sliderMaximum))
        let rejected = [try tamperedArchive("line-height", settingLineHeight(5)),
                        try tamperedArchive("pdf-page", settingBookField("pdfPage", .max)),
                        try tamperedArchive("chapter", settingBookField("chapterIndex", .max)),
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

        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Book.self, Highlight.self, configurations: configuration)
        let context = ModelContext(container)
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
}
