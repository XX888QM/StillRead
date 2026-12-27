import SwiftUI
import SwiftData
import WebKit

struct EpubReaderView: View {
    let book: Book
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    @AppStorage(SettingsKey.theme) private var themeRaw = ReadTheme.light.rawValue
    @AppStorage(SettingsKey.followSystemDark) private var followSystemDark = true
    @AppStorage(SettingsKey.fontScale) private var fontScale = 1.2
    @AppStorage(SettingsKey.lineHeight) private var lineHeight = 1.8
    @AppStorage(SettingsKey.fontName) private var fontRaw = ReadFont.system.rawValue
    @AppStorage(SettingsKey.speechRate) private var speechRateMultiplier = 1.0
    @AppStorage(SettingsKey.margin) private var margin = 26.0
    @AppStorage(SettingsKey.autoScrollSpeed) private var autoScrollSpeed = 1.0
    @AppStorage("readerToolsHintSeen") private var readerToolsHintSeen = false

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var readingSession = ReadingSession()
    @State private var blocker: WKContentRuleList?
    @State private var markError: String?
    @State private var positionReady = false
    @State private var chapterSpeechTask: Task<Void, Never>?
    @State private var epub: Epub?
    @State private var loadError: String?
    @State private var chapter = 0
    @State private var sectionAnchor: String?
    @State private var restoreRatio: Double = 0
    @State private var restoreOffset: Int = -1
    @State private var currentRatio: Double = 0
    @State private var currentOffset: Int = -1
    @State private var currentPreview = ""
    @State private var chapterMinutes: [Double]?
    @State private var showChrome = true
    @State private var showSettings = false
    @State private var showTOC = false
    @State private var speech = SpeechService()
    @State private var chapterParagraphs: [String] = []
    @State private var chapterParagraphOffsets: [Int] = []
    @State private var chapterReady = false
    @State private var showMarks = false
    @State private var tappedMark: Highlight?
    @State private var pendingScroll: ScrollTarget?
    @State private var pendingScrollFile: URL?
    @State private var hasSelection = false
    @State private var commitSignal = 0
    @State private var showSearch = false
    @State private var autoScrolling = false
    @State private var autoScrollTick = 0
    @State private var sectionStarts: [String: Int] = [:]
    @State private var pendingNarration: (UUID, ScrollTarget)?
    @State private var viewport = ReadingViewport()
    @State private var takingSnapshot = false
    @State private var pageFits = false
    @State private var systemDark = ReadTheme.systemIsDark
    @State private var sleepMinutes = 0
    /// 从搜索结果跳过来时要在页面里定位的「第几次出现的这个词」
    @State private var searchJump: SearchJump?
    /// 语速改动的防抖句柄，见下面 onChange(of: speechRateMultiplier)
    @State private var rateApplyTask: Task<Void, Never>?
    /// 拖章节滑块时先只记目标，松手再跳；不然拖过的每一章都要加载一遍
    @State private var sliderTarget: Double?

    private var toolsVisible: Bool { showChrome || voiceOverEnabled || loadError != nil }
    private var canRead: Bool { chapterReady && positionReady && loadError == nil }
    private var panelOpen: Bool { showSettings || showTOC || showSearch || showMarks || tappedMark != nil || markError != nil }
    private var counting: Bool { (canRead && !panelOpen && scenePhase == .active) || speech.state == .speaking }
    private var shouldScroll: Bool { autoScrolling && canRead && !panelOpen && !hasSelection && !takingSnapshot && scenePhase == .active }
    private var speechActive: Bool { speech.state != .idle || speech.pendingSpeechID != nil }
    private var visibleHighlights: [Highlight] { MarkStore.chapterHighlights(in: marks, chapter: chapter) }
    private var keepScreenOn: Bool { autoScrolling || speech.state == .speaking }

    // ponytail: 一次查出所有书的标记再按 bookID 过滤。个人书库量级很小，
    // 省掉为了 @Query 谓词专门写一个 init；哪天标记上千条再换成带谓词的查询
    @Query private var allMarks: [Highlight]

    private var theme: ReadTheme { ReadTheme.resolved(themeRaw, followSystem: followSystemDark, systemDark: systemDark) }
    private var font: ReadFont { ReadFont(rawValue: fontRaw) ?? .system }
    private var marks: [Highlight] { allMarks.filter { $0.bookID == book.bookID } }
    private var currentEntry: Int? {
        guard let epub else { return nil }
        return epub.toc.firstIndex { $0.chapterIndex == chapter && $0.anchor == sectionAnchor }
            ?? epub.toc.firstIndex { $0.chapterIndex == chapter }
    }

    @ViewBuilder
    private var content: some View {
        if let loadError {
            ContentUnavailableView("Can't Open This Book", systemImage: "book.closed", description: Text(loadError))
        } else if let epub, let blocker, epub.chapters.indices.contains(chapter) {
            ChapterWebView(fileURL: epub.chapters[chapter].url,
                           mediaType: epub.chapters[chapter].mediaType,
                           blocker: blocker,
                           viewport: viewport,
                           sections: epub.toc.filter { $0.chapterIndex == chapter }.compactMap(\.anchor),
                           sectionAnchor: $sectionAnchor,
                           readAccess: epub.root,
                           css: css,
                           restoreRatio: $restoreRatio,
                           restoreOffset: $restoreOffset,
                           currentRatio: $currentRatio,
                           currentOffset: currentOffset,
                           speakText: speech.state == .speaking ? speech.currentParagraph : nil,
                           speechIndex: speech.paragraphIndex,
                           highlightsJSON: highlightsJSON,
                           pendingScroll: $pendingScroll,
                           pendingScrollFile: $pendingScrollFile,
                           commitSignal: commitSignal,
                           autoScrollTick: autoScrollTick,
                           autoScrollStep: autoScrollSpeed,
                           searchJump: searchJump,
                           onSelectionChanged: { has in
                               withAnimation(.easeInOut(duration: 0.15)) { hasSelection = has }
                           },
                           onSelection: { text, start, length in addHighlight(text, start, length) },
                           onTapHighlight: { id in tappedMark = visibleHighlights.first { $0.domID == id } },
                           onTap: { if !voiceOverEnabled { showChrome.toggle() } },
                           onEdge: { forward in turn(forward ? 1 : -1) },
                           onLink: { url in openLink(url) },
                           onReachEnd: {
                               // 自动滚动到章末：还有下一章就接着滚，最后一章就停下
                               guard shouldScroll else { return }
                               if chapter < epub.chapters.count - 1 { turn(1) } else { autoScrolling = false }
                           },
                           onReadingPosition: { ratio, offset, preview in
                               positionReady = true
                               currentRatio = ratio
                               if offset >= 0 {
                                   currentOffset = offset
                                   currentPreview = preview
                               } else {
                                   // Image-only or malformed chapters have no durable text anchor.
                                   // Never carry an earlier chapter's offset into this new ratio.
                                   currentOffset = -1
                                   currentPreview = ""
                               }
                           },
                           onFits: { pageFits = $0; positionReady = true },
                           onFailure: { error in
                               loadError = error.localizedDescription
                               stopSpeech()
                               autoScrolling = false
                               positionReady = false
                               chapterReady = false
                               takingSnapshot = false
                               hasSelection = false
                           },
                           onParagraphs: { paras, offsets, starts in
                               chapterReady = true
                               chapterParagraphs = paras
                               chapterParagraphOffsets = offsets
                               sectionStarts = starts
                               resumeAtTargetIfReady()
                               #if DEBUG
                               // 联调用：xcrun simctl launch ... -openBook epub -speak 1
                               if ProcessInfo.processInfo.arguments.contains("-speak"),
                                  speech.state == .idle, !paras.isEmpty {
                                   speech.speak(paragraphs: paras, rateMultiplier: speechRateMultiplier)
                               }
                               #endif
                               // 换章时朗读的接续在 turn/jump 里用 Swift 侧取的段落做（后台 WebView 不加载），这里不再重启朗读
                           })
            .id(chapter)
        } else {
            ProgressView().controlSize(.large)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if toolsVisible {
                topBar
                if !readerToolsHintSeen && chapterReady {
                    readerToolsHint
                }
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .overlay(alignment: .bottom) {
                    if hasSelection && canRead {
                        highlightButton
                    } else if showNextChapter {
                        nextChapterButton
                    }
                }
            if speech.state != .idle {
                speechBar
            } else if autoScrolling {
                autoScrollBar
            } else if toolsVisible && epub != nil && loadError == nil {
                bottomBar
            } else if chapterReady && loadError == nil {
                footer
            }
        }
        .background(theme.bgColor.ignoresSafeArea())
        .statusBarHidden(!toolsVisible)
        .toolbar(.hidden, for: .navigationBar)
        .tint(Color.accentColor)
        // 夜间背景时工具栏、弹窗也跟着变暗，不然半夜一点屏幕就是一条白光
        .preferredColorScheme(theme.isDark ? .dark : nil)
        .task { await load() }
        .onChange(of: canRead) { _, ready in
            if ready { save() }
        }
        .onChange(of: counting, initial: true) { _, active in
            readingSession.update(active: active, context: context)
        }
        .onDisappear {
            readingSession.update(active: false, context: context)
            takingSnapshot = false
            speech.onStartChapter = nil
            speech.onFinishChapter = nil
            rateApplyTask?.cancel()
            stopSpeech()
            save()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        // 朗读、自动滚动时手不碰屏幕，系统几十秒就会锁屏把它打断
        .task(id: [Int((currentRatio.isFinite ? currentRatio : 0) * 200), chapter, showChrome ? 1 : 0, keepScreenOn ? 1 : 0,
                   scenePhase == .active ? 1 : 0]) {
            UIApplication.shared.isIdleTimerDisabled = true
            try? await Task.sleep(for: .seconds(600))
            if !Task.isCancelled { UIApplication.shared.isIdleTimerDisabled = keepScreenOn }
        }
        .task(id: sleepMinutes) {
            guard sleepMinutes > 0 else { return }
            try? await Task.sleep(for: .seconds(sleepMinutes * 60))
            guard !Task.isCancelled else { return }
            sleepMinutes = 0
            speech.pause()
        }
        .onChange(of: speech.state) { _, state in if state == .idle { sleepMinutes = 0 } }
        .onChange(of: colorScheme) { _, _ in systemDark = ReadTheme.systemIsDark }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { systemDark = ReadTheme.systemIsDark }
            guard phase != .active else { return }
            restoreRatio = currentRatio
            restoreOffset = currentOffset
            save()
            try? context.save()
        }
        .onChange(of: chapter) { _, _ in
            pageFits = false
            sectionAnchor = nil
            speech.nowPlayingSubtitle = epub?.chapters[safe: chapter]?.title ?? ""
        }
        .onChange(of: speechRateMultiplier) { _, rate in
            // 设置面板里的语速是连续滑块，从 0.5 拖到 2.0 会连续触发十几次；
            // 改语速要把整章重新入队，每一步都应用就会听到朗读一顿一顿地重启。
            // 停手 0.35 秒再应用一次
            rateApplyTask?.cancel()
            rateApplyTask = Task {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                speech.setRateMultiplier(rate)
            }
        }
        .sheet(isPresented: $showSettings) { ReaderSettingsSheet() }
        .sheet(isPresented: $showTOC) { tocSheet }
        .sheet(isPresented: $showSearch) {
            BookSearchView(chapters: epub?.chapters ?? []) { hit in
                jump(to: hit.chapterIndex)
                searchJump = hit.jump
            }
        }
        .task(id: counting) {
            guard counting else { return }
            // 阅读计时：每分钟往当天记录里加 60 秒。视图消失时 task 自动取消，
            // 所以退出阅读器就自动停表，不用手动清理
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { break }
                readingSession.tick(context: context)
                systemDark = ReadTheme.systemIsDark
            }
        }
        .task(id: shouldScroll) {
            // 自动滚动的心跳。用 task 而不是 Timer：视图消失时自动取消，不用手动清理
            guard shouldScroll else { return }
            while !Task.isCancelled && shouldScroll {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, shouldScroll else { break }
                if UIApplication.shared.applicationState == .active { autoScrollTick += 1 }
            }
        }
        .sheet(isPresented: $showMarks) {
            HighlightsView(bookID: book.bookID,
                           chapterTitles: (epub?.chapters ?? []).map(\.title),
                           isPDF: false) { mark in jump(to: mark) }
        }
        .alert("Could Not Save Mark", isPresented: Binding(
            get: { markError != nil }, set: { if !$0 { markError = nil } }
        )) {
            Button("OK") { markError = nil }
        } message: { Text(markError ?? "") }
        .confirmationDialog("Highlight",
                            isPresented: Binding(get: { tappedMark != nil },
                                                 set: { if !$0 { tappedMark = nil } }),
                            titleVisibility: .visible) {
            ForEach(HLColor.allCases) { color in
                Button(color.label) {
                    if let mark = tappedMark {
                        saveMark { try MarkStore.setColor(color, for: mark, in: context) }
                    }
                    tappedMark = nil
                }
            }
            Button("Delete", role: .destructive) {
                if let mark = tappedMark { saveMark { try MarkStore.delete(mark, in: context) } }
                tappedMark = nil
            }
        }
    }

    /// 选中文字后浮出来的划线按钮
    private var highlightButton: some View {
        Button {
            commitSignal += 1
        } label: {
            Label("Highlight", systemImage: "highlighter")
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 18)
                .frame(height: 44)
                .background(Color.accentColor, in: Capsule())
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
        }
        .padding(.bottom, 14)
    }

    private var showNextChapter: Bool {
        canRead && !toolsVisible && !autoScrolling && speech.state == .idle
            && currentRatio >= 1 && chapter < (epub?.chapters.count ?? 1) - 1
    }

    private var nextChapterButton: some View {
        Button { turn(1) } label: {
            HStack(spacing: 6) {
                Text("Next Section")
                Image(systemName: "chevron.right").flipsForRightToLeftLayoutDirection(true)
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 18)
            .frame(height: 40)
            .background(.thinMaterial, in: Capsule())
            .foregroundStyle(Color.accentColor)
        }
        .padding(.bottom, 10)
    }

    private var footer: some View {
        HStack {
            Text(positionText)
            Spacer()
            TimelineView(.everyMinute) { timeline in Text(timeline.date, style: .time) }
        }
        .font(.caption2)
        .foregroundStyle(theme.fgColor.opacity(0.5))
        .lineLimit(1)
        .padding(.horizontal, 20)
        .frame(height: 20)
        .background(theme.bgColor.ignoresSafeArea(edges: .bottom))
        .allowsHitTesting(false)
    }

    // MARK: - 上下浮层

    /// 顶栏只留「返回 + 章节名 + 目录 + 字号 + 更多」，其余动作收进「更多」菜单。
    /// 原来 5 个图标平铺，书签/标记/目录三个图标长得像，章节名被挤成一小截
    private var topBar: some View {
        HStack(spacing: 0) {
            Button {
                withCurrentPosition {
                    save()
                    dismiss()
                }
            } label: {
                Image(systemName: "chevron.left")
                    .flipsForRightToLeftLayoutDirection(true)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Bookshelf"))

            Text(currentEntry.flatMap { epub?.toc[safe: $0]?.title } ?? epub?.chapters[safe: chapter]?.title ?? book.title)
                .font(.footnote)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)

            Button { showTOC = true } label: {
                Image(systemName: "list.bullet")
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Contents"))
            .disabled(epub == nil)

            Button { showSettings = true } label: {
                Image(systemName: "textformat.size")
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Reading Settings"))

            Menu {
                let bookmark = currentBookmark
                Button {
                    if let bookmark {
                        saveMark { try MarkStore.delete(bookmark, in: context) }
                    } else {
                        withCurrentPosition { addBookmark() }
                    }
                } label: {
                    Label(bookmark == nil ? "Add Bookmark" : "Remove Bookmark",
                          systemImage: bookmark == nil ? "bookmark" : "bookmark.slash")
                }
                .disabled(!canRead)
                Button { showMarks = true } label: {
                    Label("My Marks", systemImage: "list.bullet.rectangle")
                }
                Button { showSearch = true } label: {
                    Label("Search in Book", systemImage: "magnifyingglass")
                }
                .disabled(!canRead)
                Divider()
                Button {
                    toggleSpeech()
                } label: {
                    Label(speechActive ? "Stop" : "Read Aloud",
                          systemImage: speechActive ? "speaker.slash" : "speaker.wave.2")
                }
                .disabled(!canRead && !speechActive)
                Button { toggleAutoScroll() } label: {
                    Label(autoScrolling ? "Stop Auto-Scroll" : "Auto-Scroll",
                          systemImage: autoScrolling ? "pause.circle" : "arrow.down.circle")
                }
                .disabled(!canRead && !autoScrolling)
            } label: {
                Image(systemName: currentBookmark == nil ? "ellipsis.circle" : "bookmark.fill")
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("More"))
        }
        .padding(.horizontal, 4)
        .background(.bar)
    }

    /// 只在首次看到阅读工具时出现；放在工具栏下面而不是压在正文上，读者可以立即关闭。
    private var readerToolsHint: some View {
        HStack(spacing: 10) {
            Image(systemName: "hand.tap")
                .foregroundStyle(Color.accentColor)
            Text("Tap the page to show reading tools. More has bookmarks, search, read aloud, and auto-scroll.")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Done") {
                readerToolsHintSeen = true
                if !voiceOverEnabled { showChrome = false }
            }
                .font(.caption.weight(.semibold))
                .accessibilityLabel(Text("Done"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.thinMaterial)
        .accessibilityElement(children: .combine)
    }

    /// 底栏一行滑块 + 一行文字（进度和剩余时长合成一句，原来分两行显得啰嗦）
    private var bottomBar: some View {
        VStack(spacing: 4) {
            HStack(spacing: 0) {
                Button { turn(-1) } label: {
                    Image(systemName: "chevron.left.circle.fill")
                        .flipsForRightToLeftLayoutDirection(true)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(chapter == 0 ? Color.secondary.opacity(0.4) : Color.accentColor)
                        .font(.system(size: 22))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .disabled(chapter == 0)
                .accessibilityLabel(Text("Previous Section"))
                Slider(value: Binding(
                    get: { sliderTarget ?? Double(chapter) },
                    set: { value in
                        // 拖动中只记目标；VoiceOver 增减不会触发 onEditingChanged，直接跳
                        if sliderTarget != nil { sliderTarget = value } else { jump(to: Int(value.rounded())) }
                    }
                ), in: 0...Double(max((epub?.chapters.count ?? 1) - 1, 1)), step: 1) { editing in
                    if editing {
                        sliderTarget = Double(chapter)
                    } else if let target = sliderTarget {
                        sliderTarget = nil
                        jump(to: Int(target.rounded()))
                    }
                }
                .tint(Color.accentColor)
                .accessibilityLabel(Text("Contents"))
                Button { turn(1) } label: {
                    Image(systemName: "chevron.right.circle.fill")
                        .flipsForRightToLeftLayoutDirection(true)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(chapter >= (epub?.chapters.count ?? 1) - 1 ? Color.secondary.opacity(0.4) : Color.accentColor)
                        .font(.system(size: 22))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .disabled(chapter >= (epub?.chapters.count ?? 1) - 1)
                .accessibilityLabel(Text("Next Section"))
            }
            Text(statusLine)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .background(.bar)
    }

    /// 「第 1/3 节 · 12% · 还剩 5 分钟」
    private var statusLine: String {
        if let target = sliderTarget, let title = epub?.chapters[safe: Int(target.rounded())]?.title {
            return title
        }
        var parts = [positionText]
        if let t = timeLeftText { parts.append(t) }
        return parts.joined(separator: " · ")
    }

    private var positionText: String {
        String(format: String(localized: "Section %d of %d · %d%%"),
               chapter + 1, epub?.chapters.count ?? 1, Int(progressNow * 100))
    }

    /// 朗读中才出现的控制条：暂停/继续、停止、语速；不跟 showChrome 挂钩，念着的时候一直在
    private var speechBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                Button { speech.skip(-1) } label: {
                    Image(systemName: "backward.end.fill")
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Previous Paragraph"))

                Button {
                    if speech.state == .speaking { speech.pause() } else { speech.resume() }
                } label: {
                    Image(systemName: speech.state == .speaking ? "pause.fill" : "play.fill")
                        .foregroundStyle(Color.accentColor)
                        .font(.system(size: 20))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(speech.state == .speaking ? "Pause" : "Resume"))

                Button { speech.skip(1) } label: {
                    Image(systemName: "forward.end.fill")
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Next Paragraph"))

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { stopSpeech() }
                } label: {
                    Image(systemName: "stop.fill")
                        .foregroundStyle(Color.accentColor)
                        .font(.system(size: 20))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Stop"))

                Spacer()

                Menu {
                    Picker("Sleep Timer", selection: $sleepMinutes) {
                        Text("Off").tag(0)
                        ForEach([15, 30, 60], id: \.self) { minutes in
                            Text(String(format: String(localized: "%d min"), minutes)).tag(minutes)
                        }
                    }
                } label: {
                    Image(systemName: sleepMinutes > 0 ? "moon.zzz.fill" : "moon.zzz")
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Sleep Timer"))

                /// 只改存储值，实际应用交给上面的 onChange（那里做了防抖）。
                /// 别在这儿再直接调一次 setRateMultiplier，否则一次点击会重排两遍队列
                Menu {
                    Picker("Speed", selection: $speechRateMultiplier) {
                        ForEach(SettingsKey.speechRates, id: \.self) { rate in
                            Text(String(format: String(localized: "%.2fx"), rate)).tag(rate)
                        }
                    }
                } label: {
                    Text(String(format: String(localized: "%.2fx"), speechRateMultiplier))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Speed"))
            }
            if speech.state == .speaking {
                Text("Speaking…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
    }

    /// 自动滚动中的控制条：停止、减速、加速。工具栏收起时也一直在，不用再去「更多」菜单里找
    private var autoScrollBar: some View {
        HStack(spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { autoScrolling = false }
            } label: {
                Image(systemName: "stop.fill")
                    .foregroundStyle(Color.accentColor)
                    .font(.system(size: 20))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Stop Auto-Scroll"))

            Text("Auto-Scroll")
                .font(.footnote)
                .foregroundStyle(.secondary)

            Spacer()

            Button { autoScrollSpeed = max(0.5, autoScrollSpeed - 0.25) } label: {
                Image(systemName: "minus")
                    .foregroundStyle(autoScrollSpeed <= 0.5 ? Color.secondary.opacity(0.4) : Color.accentColor)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(autoScrollSpeed <= 0.5)
            .accessibilityLabel(Text("Decrease Speed"))

            Text(String(format: String(localized: "%.2fx"), autoScrollSpeed))
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 44)

            Button { autoScrollSpeed = min(3.0, autoScrollSpeed + 0.25) } label: {
                Image(systemName: "plus")
                    .foregroundStyle(autoScrollSpeed >= 3.0 ? Color.secondary.opacity(0.4) : Color.accentColor)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(autoScrollSpeed >= 3.0)
            .accessibilityLabel(Text("Increase Speed"))
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private var tocSheet: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                let entries = epub?.toc ?? []
                let current = currentEntry
                List(Array(entries.enumerated()), id: \.offset) { i, c in
                    Button {
                        jump(to: c.chapterIndex, target: c.anchor.map(ScrollTarget.anchor) ?? .ratio(0))
                        showTOC = false
                    } label: {
                        HStack {
                            Text(c.title).lineLimit(2)
                            Spacer()
                            if i == current { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                    }
                    .foregroundStyle(i == current ? Color.accentColor : Color.primary)
                }
                // 一百多章的书，打开目录直接停在当前章，不用自己往下翻找
                .onAppear { if let current { proxy.scrollTo(current, anchor: .center) } }
            }
            .navigationTitle("Contents")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var progressNow: Double {
        let total = Double(max(epub?.chapters.count ?? 1, 1))
        return min(1, (Double(chapter) + currentRatio) / total)
    }

    /// 本章 + 全书剩余阅读时长；字数还没统计完就是 nil，不显示（别让 0 或占位符闪一下）
    private var timeLeftText: String? {
        guard let chapterMinutes, chapterMinutes.indices.contains(chapter) else { return nil }
        let sectionLeft = chapterMinutes[chapter] * (1 - currentRatio)
        let bookLeft = sectionLeft + chapterMinutes[(chapter + 1)...].reduce(0, +)
        return String(format: String(localized: "%@ left in section · %@ left in book"),
                      durationText(sectionLeft), durationText(bookLeft))
    }

    private func durationText(_ minutes: Double) -> String {
        if minutes < 1 { return String(localized: "Less than 1 min") }
        let total = Int(minutes.rounded())
        if total < 60 { return String(format: String(localized: "%d min"), total) }
        return String(format: String(localized: "%d h %d min"), total / 60, total % 60)
    }

    // MARK: - 动作

    private func load() async {
        // 一章念完：还有下一章就接着翻页往下念，已经是最后一章就彻底停下
        speech.onFinishChapter = {
            if let epub, chapter < epub.chapters.count - 1 {
                turn(1, advancingSpeech: true)   // turn 里会接着念新的一章
            } else {
                speech.stop()
            }
        }
        speech.onStartChapter = {
            guard !canRead, loadError == nil, speech.state != .idle else { return }
            book.chapterIndex = chapter
            book.scrollRatio = 0
            book.readingOffset = -1
            book.lastOpenedAt = Date()
            try? context.save()
        }
        speech.nowPlayingTitle = book.title
        do {
            blocker = try await RemoteContentBlocker.rules()
        } catch {
            loadError = String(localized: "Could not load offline reading protection. Please try again.")
            return
        }
        guard !Task.isCancelled else { return }
        let url = book.fileURL
        let cache = book.cacheDir
        let start = book.chapterIndex
        let ratio = book.scrollRatio
        let offset = book.readingOffset
        let title = book.textTitle.isEmpty ? book.title : book.textTitle
        let layout = book.textLayout
        let expectedCount = book.totalUnits, expectedDigest = book.sourceDigest
        do {
            let parsed = try await Task.detached(priority: .userInitiated) {
                // 传书名进去：TXT 的缓存被系统清掉时要靠它重新生成章节标题
                try Epub.open(fileURL: url, cacheDir: cache, title: title, textLayout: layout,
                              expectedChapterCount: expectedCount, expectedDigest: expectedDigest)
            }.value
            guard !Task.isCancelled else { return }
            epub = parsed
            if book.sourceDigest == nil { book.sourceDigest = parsed.sourceDigest }
            book.totalUnits = parsed.chapters.count
            chapter = min(max(start, 0), max(parsed.chapters.count - 1, 0))
            speech.nowPlayingSubtitle = parsed.chapters[safe: chapter]?.title ?? ""
            restoreRatio = ratio
            restoreOffset = offset
            currentRatio = ratio
            currentOffset = offset
            book.lastOpenedAt = Date()
            countReadingTime(for: parsed.chapters)
            // 已看过工具提示时才自动收起；首次必须等读者看完并主动关闭。
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled, readerToolsHintSeen, !voiceOverEnabled { showChrome = false }
        } catch {
            // 文件被用户从「文件」App 删掉是最常见的失败，系统给的报错里带一串 UUID 文件名，
            // 用户看不懂，换成人话；其余错误（书损坏之类）保留原文，好定位问题
            if !FileManager.default.fileExists(atPath: url.path) {
                loadError = String(localized: "This book’s file is missing. Restore the original file to keep your bookmarks and highlights.") + "\nBooks/" + url.lastPathComponent
            } else {
                loadError = error.localizedDescription
            }
        }
    }

    /// 后台把每章字数换算成分钟，算完再更新界面；章节多也不会卡打开书的主线程
    private func countReadingTime(for chapters: [Epub.Chapter]) {
        Task.detached(priority: .utility) {
            let minutes = Epub.readingMinutesPerChapter(chapters)
            await MainActor.run { chapterMinutes = minutes }
        }
    }

    private func turn(_ delta: Int, advancingSpeech: Bool = false) {
        // 往前翻回到上一章末尾，往后翻从头开始
        jump(to: chapter + delta, ratio: delta < 0 ? 1 : 0, advancingSpeech: advancingSpeech)
    }

    private func jump(to index: Int, ratio: Double = 0, target: ScrollTarget? = nil, advancingSpeech: Bool = false) {
        guard let epub, epub.chapters.indices.contains(index) else { return }
        let changing = index != chapter || loadError != nil
        guard changing || target != nil else { return }
        chapterSpeechTask?.cancel()
        pendingNarration = nil
        if speech.state == .idle { speech.cancelPendingSpeech() }
        if changing {
            save()
            viewport.coordinator = nil
            takingSnapshot = false
            loadError = nil
            restoreRatio = ratio
            restoreOffset = -1
            hasSelection = false
            chapter = index
            currentRatio = ratio
            currentOffset = -1
            currentPreview = ""
            chapterReady = false
            positionReady = false
            chapterParagraphs = []   // 新章节段落还没到，别让朗读读到上一章的旧文本
            chapterParagraphOffsets = []
            sectionStarts = [:]
            pageFits = false
        }
        searchJump = nil
        pendingScrollFile = target == nil ? nil : epub.chapters[index].url
        pendingScroll = target
        if let target, let id = speech.beginChapterTransition() {
            pendingNarration = (id, target)
            resumeAtTargetIfReady()
        } else if changing {
            continueSpeechInNewChapter(advancing: advancingSpeech)
        }
    }

    private func resumeAtTargetIfReady() {
        guard chapterReady, let (id, target) = pendingNarration else { return }
        pendingNarration = nil
        guard speech.state != .idle, speech.acceptPendingSpeech(id) else { return }
        let start: Int
        switch target {
        case .anchor(let anchor):
            guard let index = sectionStarts[anchor] else { stopSpeech(); return }
            start = index
        case .offset(let offset):
            start = chapterParagraphOffsets.lastIndex { $0 <= offset } ?? 0
        case .ratio(let ratio):
            start = Int(ratio * Double(chapterParagraphs.count))
        }
        speech.speak(paragraphs: chapterParagraphs, startIndex: start,
                     rateMultiplier: speechRateMultiplier, startPaused: speech.state == .paused)
    }

    /// 正在朗读时换了章（念完自动翻章，或者手动翻章/跳目录），接着念新章节。
    /// 段落直接从章节文件里取，不等 WebView：锁屏时 WebView 被挂起，等它就断了
    private func continueSpeechInNewChapter(advancing: Bool) {
        guard let item = epub?.chapters[safe: chapter], let id = speech.beginChapterTransition() else { return }
        let url = item.url, type = item.mediaType
        chapterSpeechTask = Task {
            let parsed = await Task.detached(priority: .userInitiated) { Self.spokenParagraphs(url: url, mediaType: type) }.value
            guard !Task.isCancelled, speech.state != .idle, epub?.chapters[safe: chapter]?.url == url,
                  speech.acceptPendingSpeech(id) else { return }
            // 后台时视图不一定刷新，锁屏章节名在这里直接改
            speech.nowPlayingSubtitle = epub?.chapters[safe: chapter]?.title ?? ""
            let wasPaused = speech.state == .paused
            let paras = chapterReady ? chapterParagraphs : parsed
            if !paras.isEmpty {
                speech.speak(paragraphs: paras, rateMultiplier: speechRateMultiplier, startPaused: wasPaused)   // 暂停中手动翻章，到新章也保持暂停
            } else if (advancing || !wasPaused), let epub, chapter < epub.chapters.count - 1 {
                turn(1, advancingSpeech: true)          // 纯图片章节没字可念，跳过
            } else {
                speech.stop()
            }
        }
    }

    fileprivate nonisolated static func spokenParagraphs(url: URL, mediaType: String) -> [String] {
        guard !mediaType.lowercased().hasPrefix("image/"), let data = try? Data(contentsOf: url) else { return [] }
        return Epub.paragraphs(from: TextEncoding.decode(data))
    }

    private func speakFromNextReadableChapter(_ id: UUID) {
        guard let epub else { return }
        let origin = chapter
        let later = epub.chapters[(origin + 1)...].map { ($0.url, $0.mediaType) }
        chapterSpeechTask?.cancel()
        let pending = speech.pending
        chapterSpeechTask = Task {
            let hit = await Task.detached(priority: .userInitiated) { () -> (Int, [String])? in
                for (i, item) in later.enumerated() {
                    guard pending.id == id else { return nil }
                    let paras = Self.spokenParagraphs(url: item.0, mediaType: item.1)
                    if !paras.isEmpty { return (origin + 1 + i, paras) }
                }
                return nil
            }.value
            guard !Task.isCancelled, speech.state == .idle, chapter == origin,
                  speech.acceptPendingSpeech(id) else { return }
            guard let hit else { return }
            jump(to: hit.0)
            speech.speak(paragraphs: hit.1, rateMultiplier: speechRateMultiplier)
        }
    }

    private func stopSpeech() {
        chapterSpeechTask?.cancel()
        chapterSpeechTask = nil
        pendingNarration = nil
        speech.stop()
    }

    private func withCurrentPosition(_ action: @escaping () -> Void) {
        guard !takingSnapshot else { return }
        guard canRead, autoScrolling || currentOffset < 0, let coordinator = viewport.coordinator else {
            action()
            return
        }
        takingSnapshot = true
        let origin = chapter
        coordinator.snapshotPosition { [weak coordinator] in
            guard let coordinator, viewport.coordinator === coordinator else { return }
            takingSnapshot = false
            if chapter == origin { action() }
        }
    }

    private func save() {
        guard canRead else { return }
        book.chapterIndex = chapter
        book.scrollRatio = currentRatio
        book.readingOffset = currentOffset
        book.lastOpenedAt = Date()
    }

    /// 顶部喇叭按钮：没在念就从当前读到的位置开始念，正在念/暂停中再点就整个停掉
    private func toggleSpeech() {
        if speechActive {
            stopSpeech()
            return
        }
        guard canRead, !takingSnapshot else { return }
        let id = speech.beginPendingSpeech()
        withCurrentPosition {
            guard speech.pendingSpeechID == id, speech.state == .idle, canRead else {
                speech.pending.remove(matching: id)
                return
            }
            autoScrolling = false   // 两个都开会抢着滚页面、各自翻章
            if chapterParagraphs.isEmpty {
                speakFromNextReadableChapter(id)
            } else if speech.acceptPendingSpeech(id) {
                speech.speak(paragraphs: chapterParagraphs, startIndex: speechStartIndex(),
                             rateMultiplier: speechRateMultiplier)
            }
        }
    }

    /// 自动滚动：靠一个 Timer 每 50ms 让 JS 往下挪一点点，比 CSS 动画好控制，
    /// 用户随时手动滑动也不会打架（scrollTo 用相对位移）
    private func toggleAutoScroll() {
        autoScrolling.toggle()
        if autoScrolling { stopSpeech() }
    }

    // MARK: - 书签 / 划线

    /// 同一章位置差不到 2% 就当同一个书签，再点是取消，不会存出一堆挨着的重复记录
    private var currentBookmark: Highlight? {
        guard canRead else { return nil }
        return marks.first {
            guard $0.isBookmark && $0.chapterIndex == chapter else { return false }
            return $0.bookmarkOffset >= 0 && currentOffset >= 0
                ? abs($0.bookmarkOffset - currentOffset) < 24
                : (pageFits && $0.bookmarkOffset < 0) || abs($0.scrollRatio - currentRatio) < 0.02
        }
    }

    private func saveMark(_ operation: () throws -> Void) {
        do { try operation() } catch { markError = error.localizedDescription }
    }

    private func addBookmark() {
        guard canRead, currentBookmark == nil else { return }
        let mark = Highlight(bookID: book.bookID, kind: "bookmark",
                             chapterIndex: chapter, scrollRatio: currentRatio,
                             text: bookmarkPreview())
        mark.bookmarkOffset = currentOffset
        saveMark { try MarkStore.insert(mark, in: context) }
    }

    /// ponytail: 书签预览文字直接从朗读那边已经取好的 chapterParagraphs 里按比例挑一段，
    /// 不再让 JS 跑一趟取屏幕顶部文字；位置差个一两段无所谓，够认出来是哪儿就行
    private func bookmarkPreview() -> String {
        if !currentPreview.isEmpty { return currentPreview }
        guard !chapterParagraphs.isEmpty else { return epub?.chapters[safe: chapter]?.title ?? "" }
        let idx = min(Int(currentRatio * Double(chapterParagraphs.count)), chapterParagraphs.count - 1)
        return String(chapterParagraphs[idx].prefix(120))
    }

    private func speechStartIndex() -> Int {
        guard !chapterParagraphs.isEmpty else { return 0 }
        guard currentOffset >= 0 else {
            return min(Int(currentRatio * Double(chapterParagraphs.count)), chapterParagraphs.count - 1)
        }
        return chapterParagraphOffsets.lastIndex(where: { $0 <= currentOffset }) ?? 0
    }

    private func openLink(_ url: URL) {
        let path = url.resolvingSymlinksInPath().path
        guard let index = epub?.chapters.firstIndex(where: {
            $0.url.lastPathComponent == url.lastPathComponent && $0.url.resolvingSymlinksInPath().path == path
        }) else { return }
        let anchor = url.fragment(percentEncoded: false).flatMap { $0.isEmpty ? nil : $0 }
        jump(to: index, target: anchor.map(ScrollTarget.anchor) ?? .ratio(0))
    }

    private func addHighlight(_ text: String, _ start: Int, _ length: Int) {
        guard canRead else {
            markError = String(localized: "Wait for the section to load, then try again.")
            return
        }
        guard (0...50_000_000).contains(start), (1...50_000_000).contains(length), text.count <= 20_000 else {
            markError = String(localized: "Could not save this selection. Try a shorter passage.")
            return
        }
        let mark = Highlight(bookID: book.bookID, kind: "highlight", chapterIndex: chapter,
                             text: text, startOffset: start, length: length)
        saveMark { try MarkStore.insert(mark, in: context) }
    }

    /// 从标记列表跳过去：先切章（同章就不动），再让 WebView 滚到大概位置
    private func jump(to mark: Highlight) {
        let target: ScrollTarget
        if mark.isBookmark {
            let atTop = mark.scrollRatio == 0 && mark.bookmarkOffset == 0
            target = mark.bookmarkOffset < 0 || atTop || mark.scrollRatio == 1 ? .ratio(mark.scrollRatio) : .offset(mark.bookmarkOffset)
        } else {
            target = .offset(mark.startOffset)
        }
        jump(to: mark.chapterIndex, target: target)
    }

    /// 传给页面的划线清单；颜色带上当前明暗，换主题会自动重新套一遍
    private var highlightsJSON: String {
        let dark = theme.isDark
        let items = visibleHighlights
            .map { ["id": $0.domID, "start": $0.startOffset,
                    "length": $0.length, "color": $0.color.css(dark: dark)] as [String: Any] }
        guard let data = try? JSONSerialization.data(withJSONObject: items),
              let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }

    private var css: String {
        let rule = theme.isDark ? "rgba(255,255,255,0.14)" : "rgba(0,0,0,0.1)"
        return """
        html, body {
          background: \(theme.background) !important;
          color: \(theme.foreground) !important;
          font-family: \(font.css) !important;
          font-size: \(Int(fontScale * 100))% !important;
          line-height: \(lineHeight) !important;
          -webkit-text-size-adjust: none;
        }
        body {
          margin: 0 !important;
          max-width: 680px !important;
          margin-left: auto !important;
          margin-right: auto !important;
          padding: 16px \(Int(margin))px 72px !important;
          text-align: justify;
          word-wrap: break-word;
          -webkit-hyphens: auto;
        }
        p, div, span, li { line-height: \(lineHeight) !important; }
        /* 书自带的字色和底色（灰底块、黑字）会盖过阅读主题，夜间模式下看不清。
           统一交给主题接管；<mark> 是我们自己的划线和搜索闪烁，不能动 */
        body *:not(mark):not(a) { color: \(theme.foreground) !important; }
        body *:not(mark):not(img):not(svg):not(image) { background-color: transparent !important; }
        p { margin: 0 0 1.15em 0 !important; }
        :where(html.__cjk) p { text-indent: 2em; }
        :where(html.__cjk) p[align=center], :where(html.__cjk) center p { text-indent: 0; }
        h1, h2, h3, h4, h5 {
          color: \(theme.foreground) !important;
          text-align: center;
          font-weight: 600 !important;
          line-height: 1.4 !important;
        }
        h1 {
          font-size: 1.3em !important;
          margin: 4px 0 8px 0 !important;
        }
        h1::after {
          content: "";
          display: block;
          width: 40px;
          height: 3px;
          margin: 18px auto 0 auto;
          background: \(rule);
          border-radius: 2px;
        }
        h2, h3, h4, h5 { margin: 1.6em 0 1em 0 !important; }
        a { color: \(theme.isDark ? "#6FA8DC" : "#2F6FB5") !important; }
        img, svg, image { max-width: 100% !important; height: auto !important; display: block; margin: 1.2em auto !important; }
        img.__inl { display: inline !important; margin: 0 !important; }
        table { max-width: 100% !important; }
        body *:not(mark) { max-width: 100% !important; }
        pre { white-space: pre-wrap !important; }
        """
    }
}

private final class ReadingViewport {
    weak var coordinator: ChapterWebView.Coordinator?
}

// MARK: - WKWebView 包装

private struct ChapterWebView: UIViewRepresentable {
    let fileURL: URL
    let mediaType: String
    let blocker: WKContentRuleList
    let viewport: ReadingViewport
    let sections: [String]
    @Binding var sectionAnchor: String?
    let readAccess: URL
    let css: String
    @Binding var restoreRatio: Double
    @Binding var restoreOffset: Int
    @Binding var currentRatio: Double
    let currentOffset: Int
    let speakText: String?
    let speechIndex: Int
    let highlightsJSON: String
    @Binding var pendingScroll: ScrollTarget?
    @Binding var pendingScrollFile: URL?
    let commitSignal: Int
    let autoScrollTick: Int
    let autoScrollStep: Double
    let searchJump: SearchJump?
    let onSelectionChanged: (Bool) -> Void
    let onSelection: (String, Int, Int) -> Void
    let onTapHighlight: (String) -> Void
    let onTap: () -> Void
    let onEdge: (Bool) -> Void
    let onLink: (URL) -> Void
    let onReachEnd: () -> Void
    let onReadingPosition: (Double, Int, String) -> Void
    let onFits: (Bool) -> Void
    let onFailure: (Error) -> Void
    let onParagraphs: ([String], [Int], [String: Int]) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.suppressesIncrementalRendering = false
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.userContentController.add(blocker)
        // 章节 XHTML 基本不带 viewport，WebView 会按 980px 排版再整体缩小：字偏小、
        // 点划线的坐标对不上，iPhone Duo 展开/转屏时也只是放大而不重排。强制按屏宽排版
        config.userContentController.addUserScript(
            WKUserScript(source: """
                var m = document.querySelector('meta[name="viewport"]') || document.createElementNS('http://www.w3.org/1999/xhtml', 'meta'); m.name = 'viewport';
                m.content = 'width=device-width, initial-scale=1';
                (document.head || document.documentElement).appendChild(m);
                """, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        config.userContentController.addUserScript(
            WKUserScript(source: highlightUserScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        config.userContentController.addUserScript(
            WKUserScript(source: readingPositionUserScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        // 隔一层弱引用：userContentController 会强引用 handler，直接给 Coordinator 就锁死不释放了
        config.userContentController.add(WeakMessageHandler(context.coordinator), name: "reader")
        config.userContentController.add(WeakMessageHandler(context.coordinator), contentWorld: .defaultClient, name: "position")
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.scrollView.delegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear

        let tap = UITapGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handleTap(_:)))
        tap.delegate = context.coordinator
        web.addGestureRecognizer(tap)

        context.coordinator.web = web
        viewport.coordinator = context.coordinator
        web.loadFileURL(fileURL, allowingReadAccessTo: readAccess)
        context.coordinator.loadedURL = fileURL
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.loadedURL != fileURL {
            context.coordinator.cancelScrollRestoration()
            context.coordinator.loadedURL = fileURL
            context.coordinator.didRestore = false
            context.coordinator.pageReady = false
            context.coordinator.paragraphsReady = false
            context.coordinator.lastSpokenParagraph = nil
            web.loadFileURL(fileURL, allowingReadAccessTo: readAccess)
        } else if context.coordinator.appliedCSS != css {
            context.coordinator.applyCSS(reflow: context.coordinator.pageReady)
        }
        // 页面没加载完就滚会落空，等 didFinish 之后的下一次刷新再跟
        context.coordinator.followSpeech()
        if context.coordinator.appliedHighlights != highlightsJSON {
            context.coordinator.syncHighlights()
        }
        // 浮动「划线」按钮点一下，commitSignal 就 +1，靠它把动作传到 JS
        if context.coordinator.lastCommitSignal != commitSignal {
            context.coordinator.lastCommitSignal = commitSignal
            if commitSignal > 0 { context.coordinator.commitHighlight() }
        }
        if context.coordinator.lastAutoScrollTick != autoScrollTick {
            context.coordinator.lastAutoScrollTick = autoScrollTick
            if autoScrollTick > 0 { context.coordinator.autoScrollStep(autoScrollStep) }
        }
        context.coordinator.applySearchJump()
        context.coordinator.applyPendingScroll()
    }

    /// message handler 挂在 config 上，webview 拆了要跟着摘掉
    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.cancelScrollRestoration()
        if coordinator.parent.viewport.coordinator === coordinator { coordinator.parent.viewport.coordinator = nil }
        coordinator.web = nil
        web.navigationDelegate = nil
        web.scrollView.delegate = nil
        web.stopLoading()
        web.configuration.userContentController.removeScriptMessageHandler(forName: "reader")
        web.configuration.userContentController.removeScriptMessageHandler(forName: "position", contentWorld: .defaultClient)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler,
                             UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var parent: ChapterWebView
        weak var web: WKWebView?
        var loadedURL: URL?
        var appliedCSS: String?
        var appliedHighlights: String?
        var didRestore = false
        var pageReady = false
        var paragraphsReady = false
        var lastSpokenParagraph: String?
        var lastSpeechIndex: Int?
        /// 自动滚动到底以后再停留多少拍才翻下一章（每拍 50ms），给读者把最后几行看完
        var autoScroll = AutoScrollPacer()
        var lastCommitSignal = 0
        var lastAutoScrollTick = 0
        var lastSearchJump: SearchJump?
        /// 用户滚动、主动跳转或离开页面后，取消尚未执行的定位重试。
        var restoreGen = 0

        init(_ parent: ChapterWebView) { self.parent = parent }

        // MARK: 划线

        /// JS 那边选区一变就报过来。
        /// ponytail: 不往系统长按菜单里塞「划线」项——iOS 16 起 WKWebView 的编辑菜单没有公开
        /// 的加项口子（UIMenuController 已废弃，animator 只能加动画），所以改成选中文字后
        /// 屏幕上浮出一个「划线」按钮，选区由 JS 记着，点按钮不受清选区影响
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard parent.viewport.coordinator === self, message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
            // EPUB scripts cannot impersonate the isolated reading-position bridge.
            if message.name == "position" {
                guard message.world == .defaultClient else { return }
                switch body["kind"] as? String {
                case "reflow": didRestore = false
                case "userScroll": restoreGen += 1; didRestore = true
                case "positionRestored":
                    guard pageReady, let ratio = body["ratio"] as? Double, ratio.isFinite else { return }
                    didRestore = true
                    parent.currentRatio = min(max(ratio, 0), 1)
                    parent.onFits(body["fits"] as? Bool ?? false)
                case "position":
                    guard pageReady else { return }
                    parent.sectionAnchor = body["section"] as? String
                    guard matchesPosition(body), let ratio = body["ratio"] as? Double, ratio.isFinite else { return }
                    let offset = min(max(body["offset"] as? Int ?? -1, -1), 50_000_000)
                    let preview = String((body["preview"] as? String ?? "").prefix(120))
                    parent.onReadingPosition(min(max(ratio, 0), 1), offset, preview)
                default: break
                }
                return
            }
            switch body["kind"] as? String {
            case "sel":
                parent.onSelectionChanged(body["has"] as? Bool ?? false)
            case "add":
                guard let text = body["text"] as? String,
                      let start = body["start"] as? Int,
                      let length = body["length"] as? Int else { return }
                parent.onSelection(text, start, length)
            default:
                break
            }
        }

        func commitHighlight() {
            web?.evaluateJavaScript("window.__hl && __hl.commit();")
        }

        /// 自动滚动一小步。1.0 倍 ≈ 每 50ms 挪 1.2pt，差不多是舒服的默读速度
        func autoScrollStep(_ multiplier: Double) {
            guard let web, pageReady, didRestore else { return }
            // 不按 contentSize 算到底没有：安全区留白会让最大偏移量对不上。
            // 上一步滚完位置没变，就说明滚不动了
            let step = autoScroll.step(y: web.scrollView.contentOffset.y, speed: multiplier)
            // 停 1.5 秒再翻章，给读者看完最后几行。这里是在 updateUIView 里被调的，
            // 当场改 SwiftUI 状态会被丢掉，挪到下一轮
            if step.reachedEnd {
                DispatchQueue.main.async { if self.parent.viewport.coordinator === self { self.parent.onReachEnd() } }
            }
            if step.pixels > 0 {
                web.evaluateJavaScript("if (!window.__readingPosition?.restoring) window.scrollBy(0, \(step.pixels));", in: nil, in: .defaultClient)
            }
            if autoScroll.stalledTicks == 0, parent.autoScrollTick % 20 == 0 { snapshotPosition() }
        }

        func applySearchJump() {
            guard pageReady, let jump = parent.searchJump, lastSearchJump != jump else { return }
            lastSearchJump = jump
            findAndFlash(jump)
        }

        /// 跳到本章第 n 次出现该关键词的位置，并黄色闪一下让人看见命中在哪
        func findAndFlash(_ jump: SearchJump) {
            guard let web else { return }
            cancelScrollRestoration()
            let gen = restoreGen
            guard let data = try? JSONEncoder().encode(jump.query) else { return }
            let js = "window.__hl && __hl.findNth(\(String(decoding: data, as: UTF8.self)), \(jump.occurrence), \(jump.fromEnd), \(jump.skip));"
            web.evaluateJavaScript(js)
            // 页面刚换章时排版没稳，隔一会儿再补一次
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                guard let self, self.restoreGen == gen else { return }
                self.web?.evaluateJavaScript(js)
            }
        }

        /// 页面上的 mark 一次对齐到数据库：新增、改色、删除都走这里，
        /// 所以删了记录页面上也不会留残标签
        func syncHighlights() {
            guard let web, pageReady else { return }
            appliedHighlights = parent.highlightsJSON
            web.evaluateJavaScript("window.__hl && __hl.sync(\(parent.highlightsJSON));")
        }

        /// 从标记列表跳过来的定位。跟恢复进度一个道理：排版要几帧才稳，隔一会儿再补一次
        func applyPendingScroll() {
            guard let web, pageReady, parent.pendingScrollFile == loadedURL, let target = parent.pendingScroll else { return }
            cancelScrollRestoration()
            let gen = restoreGen
            let js: String
            switch target {
            case .ratio(let r):
                js = "window.__readingPosition.restoreInitial(\(r));"
            case .offset(let off):
                js = "window.__readingPosition && __readingPosition.scrollToOffset(\(off));"
            case .anchor(let id):
                let name = (try? JSONEncoder().encode(id)).flatMap { String(data: $0, encoding: .utf8) } ?? "''"
                js = "window.__readingPosition && __readingPosition.scrollToElement(\(name));"
            }
            DispatchQueue.main.async {
                guard self.parent.viewport.coordinator === self, self.parent.pendingScroll == target else { return }
                self.parent.pendingScroll = nil
            }
            web.evaluateJavaScript(js, in: nil, in: .defaultClient)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, self.restoreGen == gen else { return }
                self.web?.evaluateJavaScript(js, in: nil, in: .defaultClient)
            }
        }

        func applyCSS(reflow: Bool = false) {
            guard let web else { return }
            appliedCSS = parent.css
            let js = """
            (function(){
              var s = document.getElementById('__reader_css');
              if (!s) { s = document.createElement('style'); s.id = '__reader_css';
                        (document.head || document.documentElement).appendChild(s); }
              s.textContent = `\(parent.css)`;
              var imgs = document.querySelectorAll('img');
              for (var i = 0; i < imgs.length; i++) {
                var b = imgs[i].closest('p,li,h1,h2,h3,h4,h5,h6,td,th,dd,dt');
                imgs[i].classList.toggle('__inl', !!b && b.textContent.trim() !== '');
              }
              var head = ((document.body || {}).textContent || '').slice(0, 600), ps = document.querySelectorAll('p'), spaced = false;
              for (var j = 0; j < ps.length && j < 20; j++) { if (/^[\\s\\u3000]/.test(ps[j].textContent)) spaced = true; }
              document.documentElement.classList.toggle('__cjk', /[\\u3400-\\u9fff]/.test(head) && !/[\\u3040-\\u30ff]/.test(head) && !spaced);
            })();
            """
            web.evaluateJavaScript(js)
            guard reflow else { return }
            didRestore = false
            web.evaluateJavaScript("window.__readingPosition.reflow();", in: nil, in: .defaultClient) { [weak self] result in
                if case .failure = result { self?.didRestore = true }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if parent.viewport.coordinator === self, (error as? URLError)?.code != .cancelled { parent.onFailure(error) }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if parent.viewport.coordinator === self, (error as? URLError)?.code != .cancelled { parent.onFailure(error) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard parent.viewport.coordinator === self else { return }
            let reloaded = pageReady
            pageReady = true
            applyCSS()
            didRestore = false
            let saved = reloaded ? parent.currentRatio : parent.restoreRatio
            let ratio = saved.isFinite ? min(max(saved, 0), 1) : 0
            let gen = restoreGen
            let offset = reloaded ? parent.currentOffset : max(parent.restoreOffset, -1)
            let sections = (try? JSONEncoder().encode(parent.sections)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            let restore = "window.__readingPosition.setSections(\(sections)); window.__readingPosition.restoreInitial(\(ratio), \(offset));"
            webView.evaluateJavaScript(restore, in: nil, in: .defaultClient) { [weak self] result in
                guard let self, self.restoreGen == gen else { return }
                if case .failure = result {
                    self.didRestore = true
                    let maxY = max(webView.scrollView.contentSize.height - webView.scrollView.bounds.height, 0)
                    webView.scrollView.setContentOffset(CGPoint(x: 0, y: maxY * ratio), animated: false)
                    self.parent.currentRatio = ratio
                    self.parent.onFits(maxY <= 1)
                }
            }
            paragraphsReady = false
            extractParagraphs()
            appliedHighlights = nil     // 新页面上一个 mark 都没有，整套重新套
            syncHighlights()
            applyPendingScroll()
            applySearchJump()
        }

        /// 给"叶子"块级元素（p/div/h1-6/li/blockquote 里不再嵌套同类标签的那些）按文档顺序编好号、
        /// 取纯文本，供朗读用；编号顺便写进 DOM 的 data-sp-idx，滚动跟随靠它定位。
        /// 用 WKWebView 自己的 DOM 取文本而不是在 Swift 里正则解析，两个好处：
        /// 一是浏览器自动处理了 HTML 实体（&amp; 之类），二是取出来的段落序号天然跟这里打的
        /// data-sp-idx 对得上，不用另外维护一份对应关系
        // ponytail: 表格、嵌套列表（li 里还有 ul/li）不在选取范围内，直接跳过不朗读；
        // 真遇到有声书排版这么复杂的 EPUB 再来扩 selector
        private func extractParagraphs() {
            guard let web else { return }
            var argument = ""
            if case .anchor(let id) = parent.pendingScroll, let data = try? JSONEncoder().encode(id) {
                argument = String(decoding: data, as: UTF8.self)
            }
            web.evaluateJavaScript("window.__readingPosition.speechParagraphs(\(argument))", in: nil, in: .defaultClient) { [weak self] result in
                guard let self, self.web != nil, self.parent.viewport.coordinator === self else { return }
                guard let payload = ParagraphPayload.decode(try? result.get() as? String) else {
                    let url = self.parent.fileURL, mediaType = self.parent.mediaType
                    Task { @MainActor [weak self] in
                        let paragraphs = await Task.detached(priority: .userInitiated) {
                            EpubReaderView.spokenParagraphs(url: url, mediaType: mediaType)
                        }.value
                        guard let self, self.parent.viewport.coordinator === self, self.loadedURL == url else { return }
                        self.parent.onParagraphs(paragraphs, [], [:])
                    }
                    return
                }
                self.paragraphsReady = true
                self.parent.onParagraphs(payload.paragraphs, payload.offsets, payload.sectionStarts)
                self.followSpeech()
            }
        }

        /// 朗读滚动跟随：按段落文字找元素（段落可能来自 Swift 侧解析，编号跟页面对不上）。
        /// 从上次找到的位置往后找，重复的段落不会跳回开头；找不到就算了，不是致命错误
        func followSpeech() {
            guard let text = parent.speakText else {
                lastSpokenParagraph = nil
                lastSpeechIndex = nil
                return
            }
            guard let web, pageReady, paragraphsReady,
                  lastSpeechIndex != parent.speechIndex || lastSpokenParagraph != text else { return }
            lastSpeechIndex = parent.speechIndex
            lastSpokenParagraph = text
            cancelScrollRestoration()
            // 两边都去掉空白再比：Swift 侧去标签时 <em> 这类行内标签会变成空格，页面文字里没有
            web.callAsyncJavaScript("return window.__readingPosition.followSpeech(text, index)",
                                    arguments: ["text": text, "index": parent.speechIndex], in: nil, in: .defaultClient)
        }

        func cancelScrollRestoration() {
            restoreGen += 1
            didRestore = true
            web?.evaluateJavaScript("window.__readingPosition?.cancel();", in: nil, in: .defaultClient)
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            cancelScrollRestoration()
        }

        /// 章节内部链接就在本 WebView 打开，外链丢给系统浏览器
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { return decisionHandler(.allow) }
            let mainFrame = action.targetFrame?.isMainFrame ?? true
            if url.isFileURL {
                if action.navigationType == .linkActivated, mainFrame,
                   url.resolvingSymlinksInPath().path != loadedURL?.resolvingSymlinksInPath().path {
                    decisionHandler(.cancel)
                    parent.onLink(url)
                } else {
                    decisionHandler(.allow)
                }
            } else if action.navigationType == .linkActivated {
                decisionHandler(.cancel)
                UIApplication.shared.open(url)
            } else {
                decisionHandler(mainFrame ? .cancel : .allow)
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard pageReady, didRestore else { return }
            let maxY = scrollView.contentSize.height - scrollView.bounds.height
            let ratio = maxY <= 1 || maxY - scrollView.contentOffset.y <= 24 ? 1 : min(max(scrollView.contentOffset.y / maxY, 0), 1)
            if ratio != parent.currentRatio { parent.onReadingPosition(ratio, -1, "") }
        }

        private func matchesPosition(_ body: [String: Any]) -> Bool {
            guard let scroll = web?.scrollView, let y = body["y"] as? Double else { return false }
            return abs(scroll.contentOffset.y - y * scroll.zoomScale) <= 2
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { snapshotPosition() }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            snapshotPosition()
        }

        /// UIKit 知道用户已经停下滚动时，立即存一次文字锚点；避免用户刚翻完就退出时只剩百分比。
        func snapshotPosition(after: (() -> Void)? = nil) {
            guard let web else { after?(); return }
            web.evaluateJavaScript("window.__readingPosition && __readingPosition.snapshot();", in: nil, in: .defaultClient) { [weak self] result in
                defer { after?() }
                guard let self, self.web != nil, self.parent.viewport.coordinator === self,
                      let value = try? result.get(),
                      let body = value as? [String: Any], self.matchesPosition(body),
                      let ratio = body["ratio"] as? Double,
                      ratio.isFinite else { return }
                self.parent.sectionAnchor = body["section"] as? String
                self.parent.onReadingPosition(min(max(ratio, 0), 1), min(max(body["offset"] as? Int ?? -1, -1), 50_000_000),
                                              String((body["preview"] as? String ?? "").prefix(120)))
            }
        }

        /// 先问一句点没点在高亮上：点高亮是弹菜单，不能顺手把章给翻了
        @objc func handleTap(_ g: UITapGestureRecognizer) {
            guard let web else { return }
            let point = g.location(in: web)
            let w = web.bounds.width
            web.evaluateJavaScript("window.__hl ? __hl.hitTest(\(Int(point.x)), \(Int(point.y))) : ''") { [weak self] result, _ in
                guard let self, self.parent.viewport.coordinator === self else { return }
                if let id = result as? String, !id.isEmpty {
                    self.parent.onTapHighlight(id)
                    return
                }
                if point.x < w * 0.25 {
                    self.page(forward: false)
                } else if point.x > w * 0.75 {
                    self.page(forward: true)
                } else {
                    self.parent.onTap()
                }
            }
        }

        /// 点左右边缘翻一屏（留一点上一屏的字接上文），翻到章首/章末再换章。
        /// 原来点边缘直接跳整章，随手一点就丢了读到的位置
        private func page(forward: Bool) {
            guard let web else { return }
            let sv = web.scrollView
            let maxY = max(sv.contentSize.height - sv.bounds.height, 0)
            let y = sv.contentOffset.y
            if forward ? y >= maxY - 2 : y <= 2 {
                guard pageReady, didRestore else { return }
                parent.onEdge(forward)
                return
            }
            cancelScrollRestoration()
            let step = sv.bounds.height * 0.88
            sv.setContentOffset(CGPoint(x: 0, y: min(max(y + (forward ? step : -step), 0), maxY)), animated: true)
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            snapshotPosition()
        }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

@MainActor
enum RemoteContentBlocker {
    private static var list: WKContentRuleList?
    static func rules() async throws -> WKContentRuleList {
        if let list { return list }
        let rules = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},{"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}}]"#
        guard let compiled = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "block-remote", encodedContentRuleList: rules) else { throw CocoaError(.featureUnsupported) }
        list = compiled
        return compiled
    }
}
