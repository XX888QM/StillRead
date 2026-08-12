import AVFoundation
import NaturalLanguage
import Observation

/// EPUB 朗读服务：整章按段落切成 utterance 依次入队，系统自动接龙往下念。
/// 一个阅读页面一个实例，调用方（EpubReaderView）负责在退出/进后台时 stop()。
@Observable
final class SpeechService: NSObject {
    enum State { case idle, speaking, paused }

    private(set) var state: State = .idle
    private(set) var paragraphIndex = 0   // 当前念到本章第几段，供滚动跟随用

    /// 一章念完（最后一段播完）时回调；翻不翻下一章由调用方决定
    var onFinishChapter: (() -> Void)?

    private let synth = AVSpeechSynthesizer()
    private var paragraphs: [String] = []
    private var voice: AVSpeechSynthesisVoice?
    private var rate: Float = AVSpeechUtteranceDefaultSpeechRate
    private var lastUtteranceID: ObjectIdentifier?
    private var utteranceIndex: [ObjectIdentifier: Int] = [:]

    override init() {
        super.init()
        synth.delegate = self
    }

    deinit {
        // ponytail: 兜底用，正常退出走 EpubReaderView.onDisappear 里的 stop()，
        // 这里防的是万一某种情况下 onDisappear 没触发，别让声音关不掉
        synth.stopSpeaking(at: .immediate)
    }

    /// 开始/接着念一章。startIndex 用来从当前读到的地方接着念，而不是每次从头
    func speak(paragraphs: [String], startIndex: Int = 0, rateMultiplier: Double) {
        guard !paragraphs.isEmpty else { return }
        if paragraphs != self.paragraphs { voice = Self.detectVoice(paragraphs) }
        self.paragraphs = paragraphs
        rate = Self.rate(for: rateMultiplier)
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        enqueue(from: max(0, min(startIndex, paragraphs.count - 1)))
    }

    func pause() {
        guard state == .speaking else { return }
        synth.pauseSpeaking(at: .word)
        state = .paused
    }

    func resume() {
        guard state == .paused else { return }
        synth.continueSpeaking()
        state = .speaking
    }

    func stop() {
        synth.stopSpeaking(at: .immediate)
        utteranceIndex.removeAll()
        lastUtteranceID = nil
        paragraphs = []
        paragraphIndex = 0
        state = .idle
        // 会话不还回去，别的 App（音乐、播客）会一直被我们压着音量
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 语速滑块变了。已经入队的 utterance 语速改不了，只能从当前段重新入队；
    /// 如果本来是暂停状态，重新入队会让合成器先"动"一下，这里立刻再暂停接住
    func setRateMultiplier(_ multiplier: Double) {
        let newRate = Self.rate(for: multiplier)
        guard newRate != rate else { return }
        rate = newRate
        guard state != .idle else { return }
        let wasPaused = state == .paused
        enqueue(from: paragraphIndex)
        if wasPaused {
            synth.pauseSpeaking(at: .immediate)
            state = .paused
        }
    }

    private func enqueue(from index: Int) {
        synth.stopSpeaking(at: .immediate)
        utteranceIndex.removeAll()
        lastUtteranceID = nil
        guard paragraphs.indices.contains(index) else { state = .idle; return }
        var lastID: ObjectIdentifier?
        for i in index..<paragraphs.count {
            let u = AVSpeechUtterance(string: paragraphs[i])
            u.rate = rate
            u.voice = voice
            let id = ObjectIdentifier(u)
            utteranceIndex[id] = i
            lastID = id
            synth.speak(u)
        }
        lastUtteranceID = lastID
        paragraphIndex = index
        state = .speaking
    }

    private static func rate(for multiplier: Double) -> Float {
        let r = AVSpeechUtteranceDefaultSpeechRate * Float(multiplier)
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
        guard let i = utteranceIndex[ObjectIdentifier(utterance)] else { return }
        DispatchQueue.main.async { self.paragraphIndex = i }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        let isLast = id == lastUtteranceID
        DispatchQueue.main.async {
            self.utteranceIndex[id] = nil
            guard isLast, self.state != .idle else { return }
            self.onFinishChapter?()
        }
    }
}
