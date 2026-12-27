import Foundation
import Observation
import Synchronization

struct ParagraphPayload: Decodable {
    let paragraphs: [String]
    let offsets: [Int]
    let sectionStarts: [String: Int]

    static func decode(_ text: String?) -> Self? {
        guard let text, let payload = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
              payload.paragraphs.count == payload.offsets.count,
              payload.sectionStarts.values.allSatisfy(payload.paragraphs.indices.contains) else { return nil }
        return payload
    }
}

@Observable
final class PendingSpeech: Sendable {
    private let request = Mutex<(id: UUID, transition: Bool)?>(nil)

    var id: UUID? {
        access(keyPath: \.id)
        return request.withLock { $0?.id }
    }

    func begin(transition: Bool = false) -> UUID {
        let id = UUID()
        withMutation(keyPath: \.id) {
            request.withLock { $0 = (id, transition) }
        }
        return id
    }

    @discardableResult
    func remove(matching id: UUID? = nil, initialOnly: Bool = false) -> Bool {
        withMutation(keyPath: \.id) {
            request.withLock { pending in
                guard let current = pending, id == nil || id == current.id,
                      !initialOnly || !current.transition else { return false }
                pending = nil
                return true
            }
        }
    }
}

struct SpeechChapter {
    private var indices: [ObjectIdentifier: Int] = [:]
    private var started = false
    private(set) var lastID: ObjectIdentifier?

    mutating func clearQueue() {
        indices.removeAll()
        lastID = nil
    }

    mutating func append(_ id: ObjectIdentifier, at index: Int) {
        indices[id] = index
        lastID = id
    }

    mutating func start(_ id: ObjectIdentifier, needsRequeue: Bool) -> (index: Int, first: Bool)? {
        guard !needsRequeue, let index = indices[id] else { return nil }
        defer { started = true }
        return (index, !started)
    }

    mutating func finish(_ id: ObjectIdentifier) -> Bool {
        guard indices.removeValue(forKey: id) != nil, id == lastID else { return false }
        lastID = nil
        return true
    }
}

#if os(iOS)
import AVFoundation
import MediaPlayer
import NaturalLanguage

/// EPUB 朗读服务：整章按段落切成 utterance 依次入队，系统自动接龙往下念。
/// 一个阅读页面一个实例，调用方（EpubReaderView）负责在退出阅读页时 stop()。
/// 进后台、锁屏继续念（Info.plist 开了 audio 后台模式），锁屏界面/耳机线控可以暂停继续。
@Observable
final class SpeechService: NSObject {
    enum State { case idle, speaking, paused }

    private(set) var state: State = .idle
    private(set) var paragraphIndex = 0   // 当前念到本章第几段
    /// 当前念的这段原文，页面靠它找到对应段落滚过去（段落可能来自 WebView，也可能来自 Swift 侧解析，编号对不上，文字对得上）
    var currentParagraph: String? { paragraphs.indices.contains(paragraphIndex) ? paragraphs[paragraphIndex] : nil }

    /// 锁屏界面显示的书名 / 章节名
    var nowPlayingTitle = ""
    var nowPlayingSubtitle = "" { didSet { if state != .idle { updateNowPlaying() } } }

    /// 一章念完（最后一段播完）时回调；翻不翻下一章由调用方决定
    var onFinishChapter: (() -> Void)?
    var onStartChapter: (() -> Void)?

    private let synth = AVSpeechSynthesizer()
    private var paragraphs: [String] = []
    private var voice: AVSpeechSynthesisVoice?
    private var rate: Float = AVSpeechUtteranceDefaultSpeechRate
    @ObservationIgnored private var chapter = SpeechChapter()

    private var remoteTargets: [Any] = []
    private var pausedByInterruption = false
    private var needsRequeue = false
    private var awaitingChapter = false
    nonisolated let pending = PendingSpeech()

    var pendingSpeechID: UUID? { pending.id }
    func beginPendingSpeech() -> UUID { pending.begin() }
    func acceptPendingSpeech(_ id: UUID) -> Bool { pending.remove(matching: id) }
    func cancelPendingSpeech() { pending.remove() }

    override init() {
        super.init()
        synth.delegate = self
        // 来电、Siri、别的 App 抢音频：系统会暂停合成器，这边状态得跟上，结束后按系统建议接着念
        NotificationCenter.default.addObserver(self, selector: #selector(audioInterrupted(_:)),
                                               name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(audioRouteChanged(_:)),
                                               name: AVAudioSession.routeChangeNotification, object: nil)
    }

    @objc private func audioRouteChanged(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        if pending.remove(initialOnly: true) { return }
        DispatchQueue.main.async { self.pausedByInterruption = false; self.pause(at: .immediate) }
    }

    @objc private func audioInterrupted(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        if type == .began, pending.remove(initialOnly: true) { return }
        DispatchQueue.main.async {
            switch type {
            case .began:
                guard self.state == .speaking else { return }
                self.pause(at: .immediate)
                self.pausedByInterruption = true
            case .ended:
                guard self.pausedByInterruption else { return }
                self.pausedByInterruption = false
                let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
                    .map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
                if options.contains(.shouldResume) { self.resume() }
            @unknown default:
                break
            }
        }
    }

    deinit {
        // ponytail: 兜底用，正常退出走 EpubReaderView.onDisappear 里的 stop()，
        // 这里防的是万一某种情况下 onDisappear 没触发，别让声音关不掉
        synth.stopSpeaking(at: .immediate)
        detachRemoteCommands()
    }

    /// 开始/接着念一章。startIndex 用来从当前读到的地方接着念，而不是每次从头
    func speak(paragraphs: [String], startIndex: Int = 0, rateMultiplier: Double, startPaused: Bool = false) {
        cancelPendingSpeech()
        // 章节还没加载完或者是纯图片章节：没字可念，别挂一个空的锁屏播放卡
        guard !paragraphs.isEmpty else { if state != .idle { stop() }; return }
        awaitingChapter = false
        chapter = SpeechChapter()
        if paragraphs != self.paragraphs { voice = Self.detectVoice(paragraphs) }
        self.paragraphs = paragraphs
        rate = Self.rate(for: rateMultiplier)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        let start = max(0, min(startIndex, paragraphs.count - 1))
        if startPaused {
            clearQueue()
            paragraphIndex = start
            needsRequeue = true
            state = .paused
        } else {
            try? AVAudioSession.sharedInstance().setActive(true)
            enqueue(from: start)
        }
        attachRemoteCommands()
        updateNowPlaying()
    }

    func pause(at boundary: AVSpeechBoundary = .word) {
        guard state == .speaking else { pausedByInterruption = false; return }
        if !awaitingChapter { synth.pauseSpeaking(at: boundary) }
        state = .paused
        updateNowPlaying()
    }

    func resume() {
        guard state == .paused else { return }
        pausedByInterruption = false
        try? AVAudioSession.sharedInstance().setActive(true)
        if awaitingChapter {
            state = .speaking
        } else if needsRequeue {
            enqueue(from: paragraphIndex)
        } else if chapter.lastID == nil {
            state = .speaking
            finishChapter()
            return
        } else {
            synth.continueSpeaking()
            state = .speaking
        }
        updateNowPlaying()
    }

    func skip(_ delta: Int) {
        guard state != .idle, !awaitingChapter else { return }
        guard paragraphIndex + delta < paragraphs.count else { finishChapter(); return }
        let target = max(paragraphIndex + delta, 0)
        if state == .paused {
            paragraphIndex = target
            needsRequeue = true
        } else {
            enqueue(from: target)
        }
    }

    private func finishChapter() {
        guard !awaitingChapter else { return }
        awaitingChapter = true
        onFinishChapter?()
    }

    func beginChapterTransition() -> UUID? {
        guard state != .idle else { return nil }
        awaitingChapter = true
        clearQueue()
        paragraphs = []
        paragraphIndex = 0
        return pending.begin(transition: true)
    }

    func stop() {
        cancelPendingSpeech()
        awaitingChapter = false
        pausedByInterruption = false
        clearQueue()
        paragraphs = []
        paragraphIndex = 0
        state = .idle
        detachRemoteCommands()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        // 会话不还回去，别的 App（音乐、播客）会一直被我们压着音量
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: 锁屏 / 控制中心 / 耳机线控

    private func attachRemoteCommands() {
        guard remoteTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        func bind(_ command: MPRemoteCommand, _ action: @escaping (SpeechService) -> Void) -> Any {
            command.addTarget { [weak self] _ in
                guard let self else { return .commandFailed }
                DispatchQueue.main.async { action(self) }
                return .success
            }
        }
        remoteTargets = [
            bind(center.playCommand) { $0.resume() },
            bind(center.pauseCommand) { $0.pause() },
            bind(center.togglePlayPauseCommand) { $0.state == .speaking ? $0.pause() : $0.resume() },
            bind(center.nextTrackCommand) { $0.skip(1) },
            bind(center.previousTrackCommand) { $0.skip(-1) },
        ]
    }

    private func detachRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        for target in remoteTargets {
            center.playCommand.removeTarget(target)
            center.pauseCommand.removeTarget(target)
            center.togglePlayPauseCommand.removeTarget(target)
            center.nextTrackCommand.removeTarget(target)
            center.previousTrackCommand.removeTarget(target)
        }
        remoteTargets = []
    }

    private func updateNowPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: nowPlayingSubtitle.isEmpty ? nowPlayingTitle : nowPlayingSubtitle,
            MPMediaItemPropertyAlbumTitle: nowPlayingTitle,
            MPNowPlayingInfoPropertyPlaybackRate: state == .speaking ? 1.0 : 0.0,
        ]
    }

    /// 语速滑块变了。已经入队的 utterance 语速改不了，只能从当前段重新入队；
    /// 如果本来是暂停状态，重新入队会让合成器先"动"一下，这里立刻再暂停接住
    func setRateMultiplier(_ multiplier: Double) {
        let newRate = Self.rate(for: multiplier)
        guard newRate != rate else { return }
        rate = newRate
        guard state != .idle, !awaitingChapter else { return }
        if state == .paused {
            needsRequeue = true
        } else {
            enqueue(from: paragraphIndex)
        }
    }

    private func clearQueue() {
        needsRequeue = false
        chapter.clearQueue()
        synth.stopSpeaking(at: .immediate)
    }

    private func enqueue(from index: Int) {
        clearQueue()
        guard paragraphs.indices.contains(index) else { state = .idle; return }
        for i in index..<paragraphs.count {
            let u = AVSpeechUtterance(string: paragraphs[i])
            u.rate = rate
            u.voice = voice
            chapter.append(ObjectIdentifier(u), at: i)
            synth.speak(u)
        }
        paragraphIndex = index
        state = .speaking
    }

    private static func rate(for multiplier: Double) -> Float {
        let m = Float(multiplier)
        let r = AVSpeechUtteranceDefaultSpeechRate + (m < 1 ? m - 1 : (m - 1) / 6)
        return min(max(r, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
    }

    /// 用章节文本判断语言选嗓音。NLLanguageRecognizer 给中文返回的是按文字系统分的
    /// zh-Hans/zh-Hant，但 AVSpeechSynthesisVoice 认的是按地区分的 zh-CN/zh-TW，这里做个映射；
    /// 其它语种直接透传给系统去匹配，匹配不到会返回 nil，交给系统默认嗓音兜底
    private static func detectVoice(_ paragraphs: [String]) -> AVSpeechSynthesisVoice? {
        let sample = String(paragraphs.joined(separator: " ").prefix(1000))
        guard !sample.isEmpty else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        guard var code = recognizer.dominantLanguage?.rawValue else { return nil }
        if code == "zh-Hans" { code = "zh-CN" }
        if code == "zh-Hant" { code = "zh-TW" }
        return AVSpeechSynthesisVoice(language: code)
    }
}

extension SpeechService: AVSpeechSynthesizerDelegate {
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            guard !self.awaitingChapter, let start = self.chapter.start(ObjectIdentifier(utterance), needsRequeue: self.needsRequeue) else { return }
            self.paragraphIndex = start.index
            if start.first { self.onStartChapter?() }
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            guard self.chapter.finish(ObjectIdentifier(utterance)) else { return }
            if self.state == .speaking { self.finishChapter() }
        }
    }
}
#endif
