import SwiftUI

enum ReadTheme: String, CaseIterable, Identifiable {
    case light, sepia, green, dark

    var id: String { rawValue }

    var name: String {
        switch self {
        case .light: return String(localized: "Light")
        case .sepia: return String(localized: "Sepia")
        case .green: return String(localized: "Green")
        case .dark: return String(localized: "Dark")
        }
    }

    /// 背景 / 正文颜色（十六进制，给 CSS 和 SwiftUI 共用）
    var background: String {
        switch self {
        case .light: return "#FFFFFF"
        case .sepia: return "#F5ECD9"
        case .green: return "#D9E8D2"
        case .dark: return "#1A1A1A"
        }
    }

    var foreground: String {
        switch self {
        case .light: return "#1C1C1E"
        case .sepia: return "#4A3C2A"
        case .green: return "#263721"
        case .dark: return "#B8B8B8"
        }
    }

    var bgColor: Color { Color(hex: background) }
    var fgColor: Color { Color(hex: foreground) }
    var isDark: Bool { self == .dark }

    @MainActor static var systemIsDark: Bool {
        (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.traitCollection.userInterfaceStyle == .dark
    }

    static func resolved(_ raw: String, followSystem: Bool, systemDark: Bool) -> ReadTheme {
        followSystem && systemDark ? .dark : ReadTheme(rawValue: raw) ?? .light
    }
}

enum SettingsKey {
    static let theme = "read.theme"
    static let fontScale = "read.fontScale"
    static let lineHeight = "read.lineHeight"
    static let fontName = "read.fontName"
    static let speechRate = "read.speechRate"   // 朗读语速倍率，0.5~2.0，默认 1.0
    static let margin = "read.margin"           // 左右页边距（点），16~60，默认 26
    static let autoScrollSpeed = "read.autoScrollSpeed"  // 自动滚动速度倍率，0.5~3.0，默认 1.0
    static let followSystemDark = "read.followSystemDark"
    static let speechRates = (10...40).map { Double($0) / 20 }

    static func reset() {
        [theme, fontScale, lineHeight, fontName, speechRate, margin, autoScrollSpeed, followSystemDark]
            .forEach(UserDefaults.standard.removeObject(forKey:))
    }
}

enum ReadFont: String, CaseIterable, Identifiable {
    case system, songti, heiti, kaiti

    var id: String { rawValue }

    var name: String {
        switch self {
        case .system: return String(localized: "System")
        case .songti: return String(localized: "Songti")
        case .heiti: return String(localized: "Heiti")
        case .kaiti: return String(localized: "Kaiti")
        }
    }

    /// CSS font-family
    var css: String {
        switch self {
        case .system: return "-apple-system, system-ui, sans-serif"
        case .songti: return "\"Songti SC\", serif"
        case .heiti: return "\"PingFang SC\", \"Heiti SC\", sans-serif"
        case .kaiti: return "\"Kaiti SC\", \"STKaiti\", serif"
        }
    }
}

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        let v = UInt32(s, radix: 16) ?? 0
        self.init(.sRGB,
                  red: Double((v >> 16) & 0xFF) / 255,
                  green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255,
                  opacity: 1)
    }
}

/// 阅读设置面板（EPUB 用全部项，PDF 只用得上亮度主题，所以 PDF 不显示这个面板）
struct ReaderSettingsSheet: View {
    @AppStorage(SettingsKey.theme) private var themeRaw = ReadTheme.light.rawValue
    @AppStorage(SettingsKey.fontScale) private var fontScale = 1.2
    @AppStorage(SettingsKey.lineHeight) private var lineHeight = 1.8
    @AppStorage(SettingsKey.fontName) private var fontRaw = ReadFont.system.rawValue
    @AppStorage(SettingsKey.margin) private var margin = 26.0
    @AppStorage(SettingsKey.autoScrollSpeed) private var autoScrollSpeed = 1.0
    @AppStorage(SettingsKey.speechRate) private var speechRate = 1.0
    @AppStorage(SettingsKey.followSystemDark) private var followSystemDark = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Background") {
                    HStack(spacing: 14) {
                        ForEach(ReadTheme.allCases) { t in
                            let selected = ReadTheme.resolved(themeRaw, followSystem: followSystemDark, systemDark: ReadTheme.systemIsDark) == t
                            Button {
                                themeRaw = t.rawValue
                                if !t.isDark, ReadTheme.systemIsDark { followSystemDark = false }
                            } label: {
                                VStack(spacing: 6) {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(t.bgColor)
                                        .frame(height: 52)
                                        .overlay(
                                            Text("Aa")
                                                .font(.system(size: 18, weight: .medium))
                                                .foregroundStyle(t.fgColor)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .stroke(selected ? Color.accentColor : Color.gray.opacity(0.25),
                                                        lineWidth: selected ? 2.5 : 1)
                                        )
                                        .overlay(alignment: .topTrailing) {
                                            if selected {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .symbolRenderingMode(.palette)
                                                    .foregroundStyle(.white, Color.accentColor)
                                                    .font(.system(size: 16))
                                                    .padding(3)
                                                    .background(t.bgColor, in: Circle())
                                                    .offset(x: 6, y: -6)
                                            }
                                        }
                                    Text(t.name).font(.caption2).foregroundStyle(.secondary)
                                }
                                .frame(minWidth: 44, minHeight: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? [.isSelected] : [])
                        }
                    }
                    .padding(.vertical, 4)
                    Toggle("Dark Mode Follows System", isOn: $followSystemDark)
                }
                Section("Font Size") {
                    HStack {
                        Text("A").font(.footnote)
                        Slider(value: $fontScale, in: 0.8...1.6, step: 0.05)
                            .accessibilityLabel(Text("Font Size"))
                        Text("A").font(.title3)
                    }
                    Text(String(format: String(localized: "Sample text %d%%"), Int((fontScale * fontScale * 100).rounded())))
                        .font(.system(size: 16 * fontScale * fontScale))
                        .foregroundStyle(.secondary)
                }

                Section("Line Spacing") {
                    Slider(value: $lineHeight, in: 1.2...2.4, step: 0.1)
                        .accessibilityLabel(Text("Line Spacing"))
                    Text(String(format: String(localized: "%.1fx"), lineHeight))
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("Margins") {
                    HStack {
                        Image(systemName: "rectangle.compress.vertical")
                            .foregroundStyle(.secondary).font(.footnote)
                        Slider(value: $margin, in: 12...60, step: 2)
                            .accessibilityLabel(Text("Margins"))
                        Image(systemName: "rectangle.expand.vertical")
                            .foregroundStyle(.secondary).font(.footnote)
                    }
                    Text(String(format: String(localized: "%d pt"), Int(margin)))
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("Font") {
                    Picker("Font", selection: $fontRaw) {
                        ForEach(ReadFont.allCases) { f in Text(f.name).tag(f.rawValue) }
                    }
                    .pickerStyle(.segmented)
                }

                Section("Auto-Scroll Speed") {
                    Slider(value: $autoScrollSpeed, in: 0.5...3.0, step: 0.25)
                        .accessibilityLabel(Text("Auto-Scroll Speed"))
                    Text(String(format: String(localized: "%.2fx"), autoScrollSpeed))
                        .font(.footnote).foregroundStyle(.secondary)
                }

                // 原来语速只在「正在朗读」的控制条上才有，没开始念之前没法预调，
                // 而设置入口的说明里又写了能调朗读，对不上
                Section("Read Aloud") {   // 原来只写「速度」，看不出是朗读的速度
                    Slider(value: Binding(get: { speechRate }, set: { speechRate = ($0 * 20).rounded() / 20 }),
                           in: 0.5...2.0, step: 0.05)
                        .accessibilityLabel(Text("Speed"))
                    Text(String(format: String(localized: "%.2fx"), speechRate))
                        .font(.footnote).foregroundStyle(.secondary)
                }

            }
            .navigationTitle("Reading Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(Color.accentColor)
        // 半屏弹出，改字号、背景时能直接看到正文的变化；要看全部选项再往上拉
        .presentationDetents([.medium, .large])
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
    }
}
