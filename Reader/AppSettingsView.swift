import SwiftUI
import UIKit
import SwiftData
import UniformTypeIdentifiers

struct AppSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.modelContext) private var context
    @Query private var books: [Book]
    @Query private var highlights: [Highlight]
    @State private var showReadingSettings = false
    @State private var showResetConfirmation = false
    @State private var backupWorking = false
    @State private var exportURL: URL?
    @State private var showExport = false
    @State private var showImport = false
    @State private var restorePreview: BackupService.RestorePreview?
    @State private var showRestoreConfirmation = false
    @State private var backupMessage: String?

    /// 只显示版本号，不显示括号里的构建号——用户不关心，看着也乱
    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    /// 显示界面**实际**用的那门语言，而不是系统首选语言：
    /// 系统设成 App 不支持的语言（比如波兰语）时界面会兜底成英文，这里也得跟着说英文，别误导。
    /// 用完整标识符（zh-Hant / pt-BR）而不是只取语言码，否则繁体用户看到的是「中文」、
    /// 巴西用户看到的是「葡萄牙文」，分不清是哪一版
    private var languageName: String {
        let identifier = Bundle.main.preferredLocalizations.first ?? "en"
        let display = Locale.current.localizedString(forIdentifier: identifier)
            ?? Locale.current.localizedString(forLanguageCode: identifier)
        return display ?? identifier
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { showReadingSettings = true } label: {
                        Label("Reading Preferences", systemImage: "textformat.size")
                    }
                    .foregroundStyle(.primary)

                    Button(role: .destructive) { showResetConfirmation = true } label: {
                        Label("Reset Reading Preferences", systemImage: "arrow.counterclockwise")
                    }
                } header: {
                    Text("Reading")
                } footer: {
                    Text("Adjust font, spacing, margins, theme, speech, and auto-scroll settings.")
                }

                Section {
                    Button { exportBackup() } label: {
                        Label("Export Backup", systemImage: "square.and.arrow.up")
                    }
                    Button { showImport = true } label: {
                        Label("Restore Backup", systemImage: "square.and.arrow.down")
                    }
                    if backupWorking { ProgressView("Preparing Backup…") }
                } header: {
                    Text("Backup")
                } footer: {
                    Text("Save your books, reading progress, bookmarks, highlights, and reading preferences to a file.")
                }
                .disabled(backupWorking)

                Section {
                    LabeledContent("Current Language", value: languageName)
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    } label: {
                        Label("Open System Settings", systemImage: "globe")
                    }
                } header: {
                    Text("Language")
                } footer: {
                    Text("StillRead follows your iPhone or iPad language automatically.")
                }

                Section {
                    NavigationLink {
                        LegalDocumentView(document: .privacy)
                    } label: {
                        Label("Privacy Policy", systemImage: "hand.raised")
                    }
                    NavigationLink {
                        LegalDocumentView(document: .terms)
                    } label: {
                        Label("Terms of Use", systemImage: "doc.text")
                    }
                } header: {
                    Text("Privacy & Legal")
                } footer: {
                    Text("Books and reading data stay on this device. StillRead has no account, ads, analytics, or tracking.")
                }

                Section("Support") {
                    Link(destination: URL(string: "mailto:yunxin@yunxinzc.com?subject=StillRead%20Support")!) {
                        Label("Email Support", systemImage: "envelope")
                    }
                }

                Section("About") {
                    LabeledContent("App", value: "StillRead")
                    LabeledContent("Version", value: version)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(backupWorking)
                }
            }
        }
        .tint(Color.accentColor)
        .sheet(isPresented: $showReadingSettings) { ReaderSettingsSheet() }
        .interactiveDismissDisabled(backupWorking)
        .fileMover(isPresented: $showExport, file: exportURL) { result in
            if case .failure(let error) = result { backupMessage = error.localizedDescription }
            removeTemporaryExport()
        } onCancellation: {
            removeTemporaryExport()
        }
        .fileImporter(isPresented: $showImport, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): prepareRestore(from: url)
            case .failure(let error): backupMessage = error.localizedDescription
            }
        }
        .alert("Restore Backup?", isPresented: $showRestoreConfirmation) {
            Button("Restore") { restoreBackup() }
            Button("Cancel", role: .cancel) {
                if let preview = restorePreview { BackupService.discard(preview) }
                restorePreview = nil
            }
        } message: {
            if let preview = restorePreview {
                Text(String.localizedStringWithFormat(
                    NSLocalizedString("Books: %d · Marks: %d\nExisting books will be kept. Matching books will be restored as copies. Reading preferences will be replaced.", comment: ""),
                    preview.bookCount, preview.markCount))
            }
        }
        .alert("Backup", isPresented: Binding(get: { backupMessage != nil },
                                                set: { if !$0 { backupMessage = nil } })) {
            Button("OK") { backupMessage = nil }
        } message: {
            Text(backupMessage ?? "")
        }
        .alert("Reset Reading Preferences", isPresented: $showResetConfirmation) {
            Button("Reset", role: .destructive) { SettingsKey.reset() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will restore all reading preferences to their defaults.")
        }
    }

    private func exportBackup() {
        backupWorking = true
        Task {
            defer { backupWorking = false }
            do {
                let plan = try BackupService.prepareExport(books: books, highlights: highlights)
                exportURL = try await BackupService.createArchive(from: plan)
                showExport = true
            } catch { backupMessage = error.localizedDescription }
        }
    }

    private func removeTemporaryExport() {
        if let exportURL { try? FileManager.default.removeItem(at: exportURL) }
        exportURL = nil
    }

    private func prepareRestore(from url: URL) {
        backupWorking = true
        let existingIDs = Set(books.map(\.bookID))
        Task {
            defer { backupWorking = false }
            do {
                restorePreview = try await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try BackupService.prepareRestore(from: url, existingBookIDs: existingIDs)
                }.value
                showRestoreConfirmation = true
            } catch { backupMessage = error.localizedDescription }
        }
    }

    private func restoreBackup() {
        guard let preview = restorePreview else { return }
        restorePreview = nil
        backupWorking = true
        Task {
            defer { backupWorking = false }
            do {
                let result = try await BackupService.apply(preview, existingBookIDs: Set(books.map(\.bookID)),
                                                           context: context, duplicateConflicts: true)
                backupMessage = String.localizedStringWithFormat(
                    NSLocalizedString("Backup restored. Books: %d · Marks: %d.", comment: ""),
                    result.restoredBookCount, result.restoredMarkCount)
            } catch {
                BackupService.discard(preview)
                backupMessage = error.localizedDescription
            }
        }
    }
}

private enum LegalDocument {
    case privacy, terms

    var title: LocalizedStringKey {
        switch self {
        case .privacy: "Privacy Policy"
        case .terms: "Terms of Use"
        }
    }
}

private struct LegalDocumentView: View {
    let document: LegalDocument

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Effective date: August 12, 2026")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(document == .privacy ? String(localized: "privacy.fullText")
                                          : String(localized: "terms.fullText"))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding()
        }
        .navigationTitle(document.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
