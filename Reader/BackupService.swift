import Foundation
import SwiftData
import ImageIO

/// 备份是用户主动导出的单个 ZIP。解包后的 EPUB/TXT 缓存会在下次打开时重建，
/// 因此只保存原书文件和数据库里的阅读数据，避免把可再生缓存也占一份空间。
enum BackupService {
    static let fileExtension = "stillreadbackup"
    private static let supportedExtensions: Set<String> = ["epub", "pdf", "txt"]

    enum BackupError: LocalizedError {
        case noBooks
        case archiveTooLarge
        case malformed
        case unsupportedVersion
        case conflicts(Int)
        case invalidBookFile(String)
        case missingBookFile(String)
        case saveFailed
        case insufficientSpace
        case insufficientExportSpace
        case invalidExportData

        var errorDescription: String? {
            switch self {
            case .noBooks: return String(localized: "There are no books to back up.")
            case .archiveTooLarge: return String(localized: "This backup is too large to open safely.")
            case .malformed: return String(localized: "This backup is damaged or isn't a StillRead backup.")
            case .unsupportedVersion: return String(localized: "This backup was made by a newer version of StillRead.")
            case .conflicts(let count):
                return String.localizedStringWithFormat(
                    NSLocalizedString("%d books already exist. Choose Restore Copies to keep both versions.", comment: ""), count)
            case .invalidBookFile(let name):
                return String(format: String(localized: "The backup contains an unsafe book file: %@"), name)
            case .missingBookFile(let name):
                return String(format: String(localized: "The backup is missing %@."), name)
            case .saveFailed: return String(localized: "StillRead couldn't save the restored books. Your existing library was not changed.")
            case .insufficientSpace: return String(localized: "Not enough storage to restore this backup.")
            case .insufficientExportSpace: return String(localized: "Not enough storage to create this backup.")
            case .invalidExportData: return String(localized: "This library contains invalid data and can't be backed up safely.")
            }
        }
    }

    struct RestorePreview: Identifiable, Sendable {
        let id = UUID()
        let stagedDirectory: URL
        fileprivate let manifest: Manifest
        let conflictingBookCount: Int

        var bookCount: Int { manifest.books.count }
        var markCount: Int { manifest.highlights.count }
    }

    struct ExportPlan: Sendable {
        fileprivate let manifest: Manifest
        fileprivate let sourceFiles: [(source: URL, entryName: String)]
    }

    struct RestoreResult: Sendable {
        let restoredBookCount: Int
        let restoredMarkCount: Int
        let restoredAsCopies: Int
    }

    /// SwiftData 对象只能在主线程取值；先把它们快照成 Sendable 的导出计划，
    /// 再调用 createArchive(from:) 在后台拷贝大文件，避免书架卡住。
    @MainActor
    static func prepareExport(books: [Book], highlights: [Highlight]) throws -> ExportPlan {
        guard !books.isEmpty else { throw BackupError.noBooks }
        try validateExportRecords(books: books, highlights: highlights)
        Paths.ensure()
        var sourceFiles: [(source: URL, entryName: String)] = []
        for book in books {
            guard let values = try? book.fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else {
                throw BackupError.missingBookFile(book.title.isEmpty ? book.fileURL.lastPathComponent : book.title)
            }
            guard let fileSize = values.fileSize, fileSize >= 0,
                  fileSize <= Zip.Limits.backup.maxEntryBytes else {
                throw BackupError.archiveTooLarge
            }
            sourceFiles.append((book.fileURL, "books/\(archiveName(for: book.bookID, ext: book.ext))"))
            if let coverValues = try? book.coverURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
               coverValues.isRegularFile == true, coverValues.isSymbolicLink != true,
               let coverSize = coverValues.fileSize, coverSize >= 0,
               coverSize <= 32 * 1024 * 1024, validCover(book.coverURL) {
                sourceFiles.append((book.coverURL, "covers/\(book.bookID).png"))
            }
        }
        return ExportPlan(manifest: Manifest(books: books.map(BookRecord.init),
                                            highlights: highlights.map(HighlightRecord.init),
                                            settings: SettingsRecord.current),
                          sourceFiles: sourceFiles)
    }

    /// 创建临时归档；调用方将 returned URL 交给 fileMover，让用户选保存位置。
    static func createArchive(from plan: ExportPlan) async throws -> URL {
        try await Task.detached(priority: .utility) {
            try createArchiveSynchronously(from: plan)
        }.value
    }

    private static func createArchiveSynchronously(from plan: ExportPlan) throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("stillread-backup-\(UUID().uuidString)", isDirectory: true)
        let day = String(ISO8601DateFormatter().string(from: Date()).prefix(10))
        let output = fm.temporaryDirectory.appendingPathComponent("StillRead-\(day)-\(UUID().uuidString).\(fileExtension)")
        defer { try? fm.removeItem(at: root) }

        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let manifestURL = root.appendingPathComponent("manifest.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(plan.manifest).write(to: manifestURL, options: .atomic)

        let entries = [(manifestURL, "manifest.json")] + plan.sourceFiles.map { ($0.source, $0.entryName) }
        let archiveBytes = try validateStoredBackupEntries(entries)
        try requireExportSpace(at: output.deletingLastPathComponent(), bytes: archiveBytes)
        try Zip.createStored(entries: entries, to: output)
        return output
    }

    /// 先完整校验，不改当前书库。冲突时由 UI 决定取消或以副本方式恢复。
    static func prepareRestore(from archive: URL, existingBookIDs: Set<String>) throws -> RestorePreview {
        let fm = FileManager.default
        let values = try archive.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw BackupError.malformed }
        guard (values.fileSize ?? 0) <= Zip.Limits.backup.maxArchiveBytes else { throw BackupError.archiveTooLarge }

        let manifestData: Data
        do {
            manifestData = try Zip.readStoredEntry(archive, named: "manifest.json", limits: .backup,
                                                   allowingName: isBackupEntry)
        } catch Zip.ZipError.insufficientSpace {
            throw BackupError.insufficientSpace
        } catch {
            throw BackupError.malformed
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(Manifest.self, from: manifestData)
        guard manifest.format == Manifest.formatName else { throw BackupError.malformed }
        guard manifest.version <= Manifest.currentVersion else { throw BackupError.unsupportedVersion }
        try validateManifest(manifest)
        let allowedEntries = declaredEntryNames(for: manifest)

        let stage = fm.temporaryDirectory.appendingPathComponent("stillread-restore-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            do {
                try Zip.extract(archive, to: stage, limits: .backup, allowingName: { allowedEntries.contains($0) })
            } catch Zip.ZipError.insufficientSpace {
                throw BackupError.insufficientSpace
            } catch {
                throw BackupError.malformed
            }
            try validate(manifest, in: stage)

            let conflicts = manifest.books.filter {
                existingBookIDs.contains($0.bookID) || fm.fileExists(atPath: Paths.books.appendingPathComponent(archiveName(for: $0.bookID, ext: $0.ext)).path)
            }.count
            return RestorePreview(stagedDirectory: stage, manifest: manifest, conflictingBookCount: conflicts)
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
    }

    /// 只在用户明确选择「恢复为副本」后 duplicateConflicts 传 true；默认绝不覆盖本地书。
    @MainActor
    static func apply(_ preview: RestorePreview,
                      existingBookIDs: Set<String>,
                      context: ModelContext,
                      duplicateConflicts: Bool) async throws -> RestoreResult {
        let fm = FileManager.default
        // 用独立 context 写入，失败 rollback 时绝不能把书架页面里尚未保存的阅读进度一起撤掉。
        let restoreContext = ModelContext(context.container)
        restoreContext.autosaveEnabled = false
        let persistedBookIDs = Set(try restoreContext.fetch(FetchDescriptor<Book>()).map(\.bookID))
        let knownBookIDs = existingBookIDs.union(persistedBookIDs)
        let runtimeConflictCount = preview.manifest.books.filter {
            knownBookIDs.contains($0.bookID) || fm.fileExists(atPath: Paths.books.appendingPathComponent(archiveName(for: $0.bookID, ext: $0.ext)).path)
        }.count
        guard runtimeConflictCount == 0 || duplicateConflicts else {
            throw BackupError.conflicts(runtimeConflictCount)
        }
        try requireFreeSpace(for: preview)

        var idMap: [String: String] = [:]
        var copiedURLs: [URL] = []
        var temporaryURLs: [URL] = []
        var insertedBooks: [Book] = []
        var insertedHighlights: [Highlight] = []
        var copiedCount = 0
        let recovery = RestoreRecovery.app
        let transaction = try recovery.begin()

        do {
            for record in preview.manifest.books {
                let destinationID: String
                if knownBookIDs.contains(record.bookID) || fm.fileExists(atPath: Paths.books.appendingPathComponent(archiveName(for: record.bookID, ext: record.ext)).path) {
                    destinationID = UUID().uuidString
                    copiedCount += 1
                } else {
                    destinationID = record.bookID
                }
                idMap[record.bookID] = destinationID
                let source = preview.stagedDirectory.appendingPathComponent("books", isDirectory: true)
                    .appendingPathComponent(archiveName(for: record.bookID, ext: record.ext))
                let destination = Paths.books.appendingPathComponent(archiveName(for: destinationID, ext: record.ext))
                copiedURLs.append(try await copyRecoveredFile(from: source, to: destination,
                                                              temporaryURLs: &temporaryURLs, recovery: recovery,
                                                              transaction: transaction, bookID: destinationID,
                                                              ext: record.ext, cover: false))

                let coverSource = preview.stagedDirectory.appendingPathComponent("covers", isDirectory: true)
                    .appendingPathComponent("\(record.bookID).png")
                if fm.fileExists(atPath: coverSource.path) {
                    let coverDestination = Paths.covers.appendingPathComponent("\(destinationID).png")
                    copiedURLs.append(try await copyRecoveredFile(from: coverSource, to: coverDestination,
                                                                  temporaryURLs: &temporaryURLs, recovery: recovery,
                                                                  transaction: transaction, bookID: destinationID,
                                                                  ext: record.ext, cover: true))
                }

                let book = Book(bookID: destinationID, title: record.title, author: record.author,
                                ext: record.ext, totalUnits: record.totalUnits, textLayout: record.textLayout ?? 0)
                book.textTitle = record.textTitle ?? ""
                book.addedAt = record.addedAt
                book.lastOpenedAt = record.lastOpenedAt
                book.chapterIndex = record.chapterIndex
                book.scrollRatio = record.scrollRatio
                book.readingOffset = record.readingOffset ?? -1
                book.pdfPage = record.pdfPage
                restoreContext.insert(book)
                insertedBooks.append(book)
            }

            for record in preview.manifest.highlights {
                guard let destinationBookID = idMap[record.bookID] else { throw BackupError.malformed }
                let highlight = Highlight(bookID: destinationBookID, kind: record.kind,
                                          chapterIndex: record.chapterIndex, pageIndex: record.pageIndex,
                                          scrollRatio: record.scrollRatio, text: record.text,
                                          startOffset: record.startOffset, length: record.length,
                                          colorRaw: record.colorRaw)
                highlight.bookmarkOffset = record.bookmarkOffset ?? -1
                highlight.createdAt = record.createdAt
                restoreContext.insert(highlight)
                insertedHighlights.append(highlight)
            }
            try restoreContext.save()
        } catch let error as BackupError {
            insertedHighlights.forEach(restoreContext.delete)
            insertedBooks.forEach(restoreContext.delete)
            restoreContext.rollback()
            copiedURLs.forEach { try? fm.removeItem(at: $0) }
            temporaryURLs.forEach { try? fm.removeItem(at: $0) }
            if copiedURLs.allSatisfy({ !fm.fileExists(atPath: $0.path) }) { try? fm.removeItem(at: transaction) }
            throw error
        } catch {
            insertedHighlights.forEach(restoreContext.delete)
            insertedBooks.forEach(restoreContext.delete)
            restoreContext.rollback()
            copiedURLs.forEach { try? fm.removeItem(at: $0) }
            temporaryURLs.forEach { try? fm.removeItem(at: $0) }
            if copiedURLs.allSatisfy({ !fm.fileExists(atPath: $0.path) }) { try? fm.removeItem(at: transaction) }
            throw BackupError.saveFailed
        }

        try? fm.removeItem(at: transaction)
        preview.manifest.settings.apply()
        discard(preview)
        return RestoreResult(restoredBookCount: insertedBooks.count,
                             restoredMarkCount: insertedHighlights.count,
                             restoredAsCopies: copiedCount)
    }

    static func discard(_ preview: RestorePreview) {
        try? FileManager.default.removeItem(at: preview.stagedDirectory)
    }

    @MainActor
    private static func copyRecoveredFile(from source: URL, to destination: URL,
                                          temporaryURLs: inout [URL], recovery: RestoreRecovery,
                                          transaction: URL, bookID: String, ext: String, cover: Bool) async throws -> URL {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else { throw BackupError.conflicts(1) }
        let temporary = transaction
            .appendingPathComponent(".restore-\(UUID().uuidString)")
        temporaryURLs.append(temporary)
        do {
            try await Task.detached(priority: .utility) {
                guard !FileManager.default.fileExists(atPath: temporary.path) else {
                    throw BackupError.conflicts(1)
                }
                try FileManager.default.copyItem(at: source, to: temporary)
            }.value
            guard !fm.fileExists(atPath: destination.path) else { throw BackupError.conflicts(1) }
            try recovery.record(transaction, bookID: bookID, ext: ext, cover: cover, temporary: temporary)
            try fm.moveItem(at: temporary, to: destination)
            temporaryURLs.removeAll { $0 == temporary }
            return destination
        } catch {
            try? fm.removeItem(at: temporary)
            temporaryURLs.removeAll { $0 == temporary }
            throw error
        }
    }

    private static func validate(_ manifest: Manifest, in stage: URL) throws {
        try validateManifest(manifest)
        var totalBytes: Int64 = 0
        let booksRoot = stage.appendingPathComponent("books", isDirectory: true).standardizedFileURL
        for book in manifest.books {
            let file = booksRoot.appendingPathComponent(archiveName(for: book.bookID, ext: book.ext)).standardizedFileURL
            guard file.path.hasPrefix(booksRoot.path + "/") else { throw BackupError.invalidBookFile(book.bookID) }
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw BackupError.invalidBookFile(file.lastPathComponent) }
            totalBytes += Int64(values.fileSize ?? 0)
            guard totalBytes <= Int64(Zip.Limits.backup.maxTotalBytes) else { throw BackupError.archiveTooLarge }
        }
        try rejectUnexpectedFiles(in: booksRoot,
                                  allowedNames: Set(manifest.books.map { archiveName(for: $0.bookID, ext: $0.ext) }))
        let coversRoot = stage.appendingPathComponent("covers", isDirectory: true).standardizedFileURL
        try rejectUnexpectedFiles(in: coversRoot,
                                  allowedNames: Set(manifest.books.map { "\($0.bookID).png" }))
        if FileManager.default.fileExists(atPath: coversRoot.path) {
            for cover in try FileManager.default.contentsOfDirectory(at: coversRoot, includingPropertiesForKeys: nil) {
                guard validCover(cover) else { throw BackupError.invalidBookFile(cover.lastPathComponent) }
            }
        }
    }

    private static func validCover(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 10_000, height <= 10_000 else { return false }
        return width * height <= 40_000_000
    }

    private static func validateManifest(_ manifest: Manifest) throws {
        guard manifest.version > 0, manifest.books.count <= 10_000,
              manifest.highlights.count <= 100_000 else { throw BackupError.malformed }
        var bookIDs = Set<String>()
        for book in manifest.books {
            guard UUID(uuidString: book.bookID) != nil,
                  bookIDs.insert(book.bookID).inserted,
                  supportedExtensions.contains(book.ext),
                  book.title.count <= 1_000, book.author.count <= 1_000,
                  book.totalUnits > 0, book.totalUnits <= 1_000_000,
                  (0...1_000_000).contains(book.chapterIndex), (0...1_000_000).contains(book.pdfPage),
                  book.scrollRatio.isFinite, (0...1).contains(book.scrollRatio),
                  (book.readingOffset ?? -1) >= -1,
                  Book.textLayouts.contains(book.textLayout ?? 0),
                  (book.textTitle ?? "").count <= 1_000 else { throw BackupError.malformed }
        }
        for mark in manifest.highlights {
            guard bookIDs.contains(mark.bookID), (mark.kind == "highlight" || mark.kind == "bookmark"),
                  (0...1_000_000).contains(mark.chapterIndex), (0...1_000_000).contains(mark.pageIndex),
                  mark.startOffset >= 0, mark.length >= 0,
                  mark.startOffset <= 50_000_000, mark.length <= 50_000_000,
                  mark.text.count <= 20_000, mark.scrollRatio.isFinite, (0...1).contains(mark.scrollRatio),
                  (mark.bookmarkOffset ?? -1) >= -1 else { throw BackupError.malformed }
        }
        guard manifest.settings.isValid else { throw BackupError.malformed }
    }

    private static func rejectUnexpectedFiles(in directory: URL, allowedNames: Set<String>) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let files = try FileManager.default.contentsOfDirectory(at: directory,
                                                                 includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                                                                 options: [])
        for file in files {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  allowedNames.contains(file.lastPathComponent) else {
                throw BackupError.malformed
            }
        }
    }

    @MainActor
    private static func validateExportRecords(books: [Book], highlights: [Highlight]) throws {
        var bookIDs = Set<String>()
        for book in books {
            guard UUID(uuidString: book.bookID) != nil,
                  bookIDs.insert(book.bookID).inserted,
                  supportedExtensions.contains(book.ext),
                  book.title.count <= 1_000, book.author.count <= 1_000,
                  book.totalUnits > 0, book.totalUnits <= 1_000_000,
                  (0...1_000_000).contains(book.chapterIndex), (0...1_000_000).contains(book.pdfPage),
                  book.scrollRatio.isFinite, (0...1).contains(book.scrollRatio),
                  book.readingOffset >= -1,
                  Book.textLayouts.contains(book.textLayout),
                  book.textTitle.count <= 1_000 else { throw BackupError.invalidExportData }
        }
        for mark in highlights {
            guard bookIDs.contains(mark.bookID), (mark.kind == "highlight" || mark.kind == "bookmark"),
                  (0...1_000_000).contains(mark.chapterIndex), (0...1_000_000).contains(mark.pageIndex),
                  mark.startOffset >= 0, mark.length >= 0,
                  mark.startOffset <= 50_000_000, mark.length <= 50_000_000,
                  mark.text.count <= 20_000, mark.scrollRatio.isFinite, (0...1).contains(mark.scrollRatio),
                  mark.bookmarkOffset >= -1 else { throw BackupError.invalidExportData }
        }
    }

    private static func requireFreeSpace(for preview: RestorePreview) throws {
        let fm = FileManager.default
        var requiredBytes = 0
        for book in preview.manifest.books {
            let source = preview.stagedDirectory.appendingPathComponent("books", isDirectory: true)
                .appendingPathComponent(archiveName(for: book.bookID, ext: book.ext))
            let cover = preview.stagedDirectory.appendingPathComponent("covers", isDirectory: true)
                .appendingPathComponent("\(book.bookID).png")
            for file in [source, cover] where fm.fileExists(atPath: file.path) {
                let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                let (next, overflow) = requiredBytes.addingReportingOverflow(size)
                guard !overflow else { throw BackupError.insufficientSpace }
                requiredBytes = next
            }
        }
        let values = try? Paths.books.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let available = values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)
        let reserve = max(Int64(256 * 1024 * 1024), Int64(requiredBytes) / 10)
        guard let available, available >= Int64(requiredBytes) + reserve else {
            throw BackupError.insufficientSpace
        }
    }

    private static func archiveName(for id: String, ext: String) -> String { "\(id).\(ext)" }

    private static func declaredEntryNames(for manifest: Manifest) -> Set<String> {
        var names: Set<String> = ["manifest.json"]
        for book in manifest.books {
            names.insert("books/\(archiveName(for: book.bookID, ext: book.ext))")
            // 封面为可选资源；允许缺失，但出现时必须属于本 manifest 的书。
            names.insert("covers/\(book.bookID).png")
        }
        return names
    }

    /// createStored 是 store 模式，故下面的长度就是最终 ZIP 的精确字节数（无注释/扩展字段）。
    private static func validateStoredBackupEntries(_ entries: [(URL, String)]) throws -> Int {
        let limits = Zip.Limits.backup
        guard entries.count <= limits.maxEntries else { throw BackupError.archiveTooLarge }
        var archiveBytes = 22 // end of central directory
        for (file, name) in entries {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size >= 0, size <= limits.maxEntryBytes else {
                throw BackupError.archiveTooLarge
            }
            let nameBytes = name.lengthOfBytes(using: .utf8)
            let entryBytes = size + 76 + (nameBytes * 2) // local 30 + central 46 + names
            let (next, overflow) = archiveBytes.addingReportingOverflow(entryBytes)
            guard !overflow, next <= limits.maxArchiveBytes else { throw BackupError.archiveTooLarge }
            archiveBytes = next
        }
        return archiveBytes
    }

    private static func requireExportSpace(at directory: URL, bytes: Int) throws {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let available = values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)
        let reserve = max(Int64(256 * 1024 * 1024), Int64(bytes) / 10)
        guard let available, available >= Int64(bytes) + reserve else {
            throw BackupError.insufficientExportSpace
        }
    }

    private static func isBackupEntry(_ name: String) -> Bool {
        if name == "manifest.json" { return true }
        if name.hasPrefix("books/") {
            let parts = String(name.dropFirst("books/".count)).split(separator: ".", maxSplits: 1).map(String.init)
            return parts.count == 2 && UUID(uuidString: parts[0]) != nil &&
                supportedExtensions.contains(parts[1].lowercased())
        }
        if name.hasPrefix("covers/") {
            let parts = String(name.dropFirst("covers/".count)).split(separator: ".", maxSplits: 1).map(String.init)
            return parts.count == 2 && UUID(uuidString: parts[0]) != nil && parts[1].lowercased() == "png"
        }
        return false
    }
}

private extension BackupService {
    struct Manifest: Codable {
        static let formatName = "stillread-backup"
        static let currentVersion = 2
        let format: String
        let version: Int
        let createdAt: Date
        let books: [BookRecord]
        let highlights: [HighlightRecord]
        let settings: SettingsRecord

        init(books: [BookRecord], highlights: [HighlightRecord], settings: SettingsRecord) {
            self.format = Self.formatName
            self.version = books.contains { $0.textLayout != nil || $0.textTitle != nil } ? Self.currentVersion : 1
            self.createdAt = Date()
            self.books = books
            self.highlights = highlights
            self.settings = settings
        }
    }

    struct BookRecord: Codable {
        let bookID: String
        let title: String
        let author: String
        let ext: String
        let addedAt: Date
        let lastOpenedAt: Date?
        let chapterIndex: Int
        let scrollRatio: Double
        let readingOffset: Int?
        let pdfPage: Int
        let totalUnits: Int
        let textLayout: Int?
        let textTitle: String?

        init(_ book: Book) {
            bookID = book.bookID
            title = book.title
            author = book.author
            ext = book.ext
            addedAt = book.addedAt
            lastOpenedAt = book.lastOpenedAt
            chapterIndex = book.chapterIndex
            scrollRatio = book.scrollRatio
            readingOffset = book.readingOffset >= 0 ? book.readingOffset : nil
            pdfPage = book.pdfPage
            totalUnits = book.totalUnits
            textLayout = book.textLayout == 0 ? nil : book.textLayout
            textTitle = book.textTitle.isEmpty ? nil : book.textTitle
        }
    }

    struct HighlightRecord: Codable {
        let bookID: String
        let kind: String
        let chapterIndex: Int
        let pageIndex: Int
        let scrollRatio: Double
        let text: String
        let startOffset: Int
        let length: Int
        let colorRaw: String
        let bookmarkOffset: Int?
        let createdAt: Date

        init(_ highlight: Highlight) {
            bookID = highlight.bookID
            kind = highlight.kind
            chapterIndex = highlight.chapterIndex
            pageIndex = highlight.pageIndex
            scrollRatio = highlight.scrollRatio
            text = highlight.text
            startOffset = highlight.startOffset
            length = highlight.length
            colorRaw = highlight.colorRaw
            bookmarkOffset = highlight.bookmarkOffset >= 0 ? highlight.bookmarkOffset : nil
            createdAt = highlight.createdAt
        }
    }

    struct SettingsRecord: Codable {
        let theme: String?
        let fontScale: Double?
        let lineHeight: Double?
        let fontName: String?
        let speechRate: Double?
        let margin: Double?
        let autoScrollSpeed: Double?
        let followSystemDark: Bool?

        private static let fontScaleRange = 0.8...2.0
        private static let lineHeightRange = 1.2...2.4
        private static let speechRateRange = 0.5...2.0
        private static let marginRange = 12.0...60.0
        private static let autoScrollSpeedRange = 0.5...3.0

        static var current: Self {
            let defaults = UserDefaults.standard
            return Self(theme: defaults.string(forKey: SettingsKey.theme),
                        fontScale: clamped(defaults.object(forKey: SettingsKey.fontScale) as? Double, fontScaleRange),
                        lineHeight: clamped(defaults.object(forKey: SettingsKey.lineHeight) as? Double, lineHeightRange),
                        fontName: defaults.string(forKey: SettingsKey.fontName),
                        speechRate: clamped(defaults.object(forKey: SettingsKey.speechRate) as? Double, speechRateRange),
                        margin: clamped(defaults.object(forKey: SettingsKey.margin) as? Double, marginRange),
                        autoScrollSpeed: clamped(defaults.object(forKey: SettingsKey.autoScrollSpeed) as? Double, autoScrollSpeedRange),
                        followSystemDark: defaults.object(forKey: SettingsKey.followSystemDark) as? Bool ?? true)
        }

        var isValid: Bool {
            (theme == nil || ReadTheme(rawValue: theme!) != nil) &&
            (fontName == nil || ReadFont(rawValue: fontName!) != nil) &&
            inRange(fontScale, Self.fontScaleRange) && inRange(lineHeight, Self.lineHeightRange) &&
            inRange(speechRate, Self.speechRateRange) && inRange(margin, Self.marginRange) &&
            inRange(autoScrollSpeed, Self.autoScrollSpeedRange)
        }

        func apply() {
            let defaults = UserDefaults.standard
            set(theme, SettingsKey.theme, defaults)
            set(Self.clamped(fontScale, Self.fontScaleRange), SettingsKey.fontScale, defaults)
            set(Self.clamped(lineHeight, Self.lineHeightRange), SettingsKey.lineHeight, defaults)
            set(fontName, SettingsKey.fontName, defaults)
            set(Self.clamped(speechRate, Self.speechRateRange), SettingsKey.speechRate, defaults)
            set(Self.clamped(margin, Self.marginRange), SettingsKey.margin, defaults)
            set(Self.clamped(autoScrollSpeed, Self.autoScrollSpeedRange), SettingsKey.autoScrollSpeed, defaults)
            if let followSystemDark { defaults.set(followSystemDark, forKey: SettingsKey.followSystemDark) }
        }

        private func inRange(_ value: Double?, _ range: ClosedRange<Double>) -> Bool {
            guard let value else { return true }
            return value.isFinite && value >= range.lowerBound - 1e-6 && value <= range.upperBound + 1e-6
        }

        private static func clamped(_ value: Double?, _ range: ClosedRange<Double>) -> Double? {
            guard let value, value.isFinite else { return value }
            return min(max(value, range.lowerBound), range.upperBound)
        }

        private func set<T>(_ value: T?, _ key: String, _ defaults: UserDefaults) {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
    }
}
