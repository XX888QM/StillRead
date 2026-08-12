import SwiftUI
import UIKit

struct AppSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var showReadingSettings = false
    @State private var showResetConfirmation = false

    private var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(short) (\(build))"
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
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(Color.accentColor)
        .sheet(isPresented: $showReadingSettings) { ReaderSettingsSheet() }
        .alert("Reset Reading Preferences", isPresented: $showResetConfirmation) {
            Button("Reset", role: .destructive) { SettingsKey.reset() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will restore all reading preferences to their defaults.")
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
