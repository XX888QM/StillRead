import AppKit
import WebKit

// Run with: swiftc Reader/ReadingPosition.swift Tests/ReadingPositionCheck.swift -o /tmp/reader-position-check
@main
@MainActor
struct ReadingPositionCheck {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let probe = Probe()
        probe.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { probe.check(false, "WebKit test timed out") }
        withExtendedLifetime(probe) { app.run() }
    }
}

@MainActor
private final class Probe: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    var userScrolls = 0
    var section: String?
    var ratio: Double?
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 402, height: 750), styleMask: [.titled], backing: .buffered, defer: false)
    let web: WKWebView
    override init() {
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(WKUserScript(source: readingPositionUserScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 402, height: 750), configuration: config)
        super.init()
        config.userContentController.add(self, contentWorld: .defaultClient, name: "position")
    }
    func start() {
        var slow = AutoScrollPacer(), fast = AutoScrollPacer(), slowY = 0.0, fastY = 0.0, turned = false
        for _ in 0..<40 {
            let a = slow.step(y: slowY, speed: 0.5), b = fast.step(y: fastY, speed: 1.5)
            slowY += Double(a.pixels); fastY += Double(b.pixels)
            turned = turned || a.reachedEnd || b.reachedEnd
        }
        check(abs(slowY - 24) <= 1 && abs(fastY - 72) <= 1 && !turned,
              "auto-scroll keeps fractional speed without a false chapter end (0.5x=\(slowY), 1.5x=\(fastY))")
        let stalledAt = (1...40).first { _ in slow.step(y: slowY, speed: 0.5).reachedEnd } ?? 0
        check((30...33).contains(stalledAt), "auto-scroll reports the chapter end after about 30 stalled ticks (ticks=\(stalledAt))")
        window.contentView = web
        window.orderFront(nil)
        web.navigationDelegate = self
        let prose = String(repeating: "A reader should continue from the same sentence after changing screen width. ", count: 10)
        let paragraphs = (1...60).map { i in "<p id='p\(i)'>Paragraph \(i). \(i < 31 ? "Short heading." : prose)</p>" }.joined()
        web.loadHTMLString("""
        <!doctype html><html><head><meta name='viewport' content='width=device-width, initial-scale=1'>
        <style>html,body{font-size:120%;line-height:1.8;-webkit-text-size-adjust:none}body{margin:0 auto;max-width:680px;padding:52px 26px 48px}p{margin:0 0 1.15em}</style>
        <script>window.__readingPosition = {restoreInitial: function(){ throw new Error('EPUB collision'); }, scrollToOffset: function(){ window.pageWorldOffsetHijacked = true; return false; }};</script>
        </head><body>\(paragraphs)</body></html>
        """, baseURL: nil)
    }
    func js(_ source: String) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            web.evaluateJavaScript(source, in: nil, in: .defaultClient) { continuation.resume(with: $0) }
        }
    }
    /// Mirrors the app's native bookmark-jump call. This must stay in the isolated world:
    /// EPUB JavaScript can define the same global name in the page world.
    func swiftOffsetJump(_ offset: Int) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            web.evaluateJavaScript("window.__readingPosition && __readingPosition.scrollToOffset(\(offset));", in: nil, in: .defaultClient) { result in
                switch result {
                case .success(let value):
                    continuation.resume(returning: value)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if let body = message.body as? [String: Any], body["kind"] as? String == "position" {
            section = body["section"] as? String
            ratio = body["ratio"] as? Double
        }
        if let body = message.body as? [String: Any], body["kind"] as? String == "userScroll" { userScrolls += 1 }
    }
    func pause(_ seconds: Double = 0.3) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
    func waitForRestoration(line: Int = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while try await js("window.__readingPosition.restoring") as! Bool {
            guard ContinuousClock.now < deadline else {
                check(false, "reading position restoration timed out at line \(line)")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    func check(_ condition: Bool, _ message: String) {
        guard condition else { print("FAIL: \(message)"); exit(1) }
        print("PASS: \(message)")
    }
    func checkSections() async throws {
        _ = try await js("""
            document.body.innerHTML = '<div id="a" style="height:400px">甲</div><div id="b" style="height:200px">乙</div>';
            window.__readingPosition.setSections(['a','b']);
            window.__readingPosition.restoreInitial(0);
            """)
        try await waitForRestoration()
        check(ratio == 1, "the short chapter fits before showing the toolbar")
        window.setContentSize(NSSize(width: 402, height: 650))
        await pause()
        let atEnd = "scrollY > 0 && scrollY + innerHeight >= document.documentElement.scrollHeight - 1"
        let shortEnd = try await js(atEnd) as! Bool
        check(shortEnd && ratio == 1, "showing the toolbar retains the short chapter end")
        _ = try await js("scrollTo(0,0); window.__readingPosition.restoreInitial(1,0)")
        try await waitForRestoration()
        check(try await js(atEnd) as! Bool, "reopening a completed chapter prefers the end over a saved first character")
        window.setContentSize(NSSize(width: 402, height: 750))
        await pause()
        _ = try await js("window.__readingPosition.scrollToElement('b')")
        try await waitForRestoration()
        check(section == "b", "same-screen navigation selects the explicit section")
        _ = try await js("window.__readingPosition.cancel(); window.__readingPosition.restoreInitial(0)")
        try await waitForRestoration()
        check(section == "a", "same-screen chapter start clears a previous section selection")
        _ = try await js("""
            document.body.innerHTML = '<div id="a" style="height:1600px">甲</div><p id="b">乙</p><p id="c">丙</p>';
            window.__readingPosition.setSections(['a','b','c']);
            window.__readingPosition.restoreInitial(1);
            """)
        try await waitForRestoration()
        window.setContentSize(NSSize(width: 402, height: 650))
        await pause()
        let longEnd = try await js(atEnd) as! Bool
        check(longEnd && ratio == 1, "showing the toolbar retains the long chapter end")
        _ = try await js("window.__readingPosition.scrollToElement('b')")
        try await waitForRestoration()
        window.setContentSize(NSSize(width: 402, height: 750))
        await pause()
        check(section == "b", "reflow keeps the selected short section when both final sections fit")
        let automated = try await js("""
            scrollTo(0, 0);
            var first = window.__readingPosition.snapshot().section;
            scrollBy(0, 3000);
            [first, window.__readingPosition.snapshot().section];
            """)
        check(automated as? [String] == ["a","c"], "auto-scroll snapshots track the current section before scroll events settle")
    }
    func checkSpeechSections() async throws {
        let payload = try await js("""
            document.body.innerHTML = '<span hidden>暗😀</span><div style="display: none"><p>暗</p></div><span aria-hidden="TRUE">暗</span>'
                + '<style>.omit{display:none}</style><span class="omit">暗</span><p id="a">&shy;co&shy;operate<span hidden>暗</span></p>'
                + '<section id="empty"><span hidden>暗</span></section><a name="b"></a><p aria-hidden="false">正文<br style="display:none"/>续文<span id="c">尾声</span></p><p id="end">&shy;</p>';
            window.__readingPosition.setSections(['a','empty','b','c','end']);
            var result = JSON.parse(window.__readingPosition.speechParagraphs());
            result.expected = ['co','正文','续文','尾声'].map(function (s) { return document.body.textContent.indexOf(s); });
            result;
            """) as! [String: Any]
        check(payload["paragraphs"] as? [String] == ["cooperate","正文","续文","尾声"],
              "speech skips hidden content and soft hyphens while keeping TXT paragraph breaks")
        check(payload["offsets"] as? [Int] == (payload["expected"] as! [Int]),
              "speech keeps original UTF-16 offsets across skipped text and soft hyphens")
        check(payload["sectionStarts"] as? [String: Int] == ["a": 0, "b": 1, "c": 3],
              "section starts handle inline and named anchors without borrowing text from the next section")
        check(try await js("window.__readingPosition.followSpeech('cooperate',0)") as! Bool,
              "speech follows words with discretionary hyphens")
        try await waitForRestoration()
        _ = try await js("window.__readingPosition.followSpeech('续文',2)")
        try await waitForRestoration()
        check(section == "b", "speech updates the selected section even on a single screen")
        let visible = try await js("""
            window.__readingPosition.setSections([]);
            document.body.innerHTML = '<style>.concealed{visibility:hidden}</style><div class="concealed">暗<span>暗</span><span style="visibility:visible">可见</span>暗</div>'
                + '<p>甲<span style="visibility:hidden">暗</span><span style="visibility:collapse">暗</span>乙<br style="display:none"/>丙</p>'
                + '<div style="display:none"><span style="visibility:visible">暗</span></div>';
            var spoken = JSON.parse(window.__readingPosition.speechParagraphs());
            spoken.paragraphs.map(function (s, i) { return [s, document.body.textContent[spoken.offsets[i]]]; });
            """)
        check(visible as? [[String]] == [["可见", "可"], ["甲乙", "甲"], ["丙", "丙"]],
              "speech keeps visible descendants, UTF-16 positions and TXT breaks while filtering hidden and collapsed text")
        let linked = try await js("""
            document.body.innerHTML = '<p id="toc">甲<span id="linked">乙</span><br id="break" style="display:none"/>丙<span id="other">丁</span></p>';
            window.__readingPosition.setSections(['toc','break']);
            JSON.parse(window.__readingPosition.speechParagraphs('linked'));
            """) as! [String: Any]
        check(linked["paragraphs"] as? [String] == ["甲", "乙", "丙丁"] &&
              linked["sectionStarts"] as? [String: Int] == ["toc": 0, "linked": 1, "break": 2],
              "only the requested extra inline anchor and TOC targets including br start speech paragraphs")
        check(try await js("window.__readingPosition.followSpeech('乙', 1)") as! Bool,
              "speech follows a non-TOC anchor after the DOM invalidates the paragraph cache")
        try await waitForRestoration()
        check(section == "toc", "following a non-TOC link retains the surrounding TOC selection")
        let breaks = try await js("""
            window.__readingPosition.setSections([]);
            JSON.parse(window.__readingPosition.speechParagraphs('break')).sectionStarts;
            """)
        check(breaks as? [String: Int] == ["break": 1], "a linked hidden br starts speech at the following text")
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            do {
                await pause()
                _ = try await js("window.__readingPosition.restoreInitial(0.4);")
                window.setContentSize(NSSize(width: 450, height: 760))
                await pause()
                let openedRatio = try await js("scrollY / (document.documentElement.scrollHeight-innerHeight)") as! Double
                check(abs(openedRatio - 0.4) < 0.001, "resize during initial restore keeps saved progress")
                window.setContentSize(NSSize(width: 402, height: 750))
                await pause()
                let pageHasBridge = try await web.evaluateJavaScript("!!window.webkit?.messageHandlers?.position") as! Bool
                check(!pageHasBridge, "EPUB page cannot access position bridge; same-name object cannot hijack restore")
                _ = try await js("document.getElementById('p28').scrollIntoView()")
                await pause()
                window.setContentSize(NSSize(width: 900, height: 620))
                await pause()
                let top = try await js("document.getElementById('p28').getBoundingClientRect().top") as! Double
                check(abs(top) < 60, "mixed short/long paragraphs keep paragraph 28 visible after widening (top=\(top))")
                window.setContentSize(NSSize(width: 402, height: 750))
                await pause()
                let back = try await js("document.getElementById('p28').getBoundingClientRect().top") as! Double
                check(abs(back) < 60, "narrowing keeps paragraph 28 (top=\(back))")
                // Start a resize, then explicitly navigate before its queued restoration runs.
                _ = try await js("window.__readingPosition.restoreInitial(0.2); window.__readingPosition.cancel(); document.getElementById('p40').scrollIntoView();")
                await pause(1.0)
                let jump = try await js("document.getElementById('p40').getBoundingClientRect().top") as! Double
                check(abs(jump) < 2, "explicit navigation wins over queued reflow")
                _ = try await js("window.__readingPosition.restoreInitial(0.2); window.__readingPosition.cancel(); scrollBy(0,400);")
                let y = try await js("scrollY") as! Double
                await pause(1.0)
                let after = try await js("scrollY") as! Double
                check(abs(after-y) < 2, "native user cancellation prevents queued restoration pulling back a scroll")
                _ = try await js("scrollTo(0,0)")
                await pause()
                window.setContentSize(NSSize(width: 900, height: 620))
                await pause()
                check((try await js("scrollY") as! Double) == 0, "chapter start stays at top")
                _ = try await js("""
                    var fragment = document.createDocumentFragment();
                    for (var i=0; i<12000; i++) { var p=document.createElement('p'); p.id='large'+i; p.textContent='Large chapter paragraph '+i; fragment.appendChild(p); }
                    document.body.appendChild(fragment);
                    document.getElementById('large11980').scrollIntoView();
                    """)
                await pause()
                let reads = try await js("""
                    (function() {
                      var count=0, original=Range.prototype.getBoundingClientRect;
                      Range.prototype.getBoundingClientRect=function(){count++;return original.call(this);};
                      try { window.__readingPosition.capture(); return count; }
                      finally { Range.prototype.getBoundingClientRect=original; }
                    })()
                    """) as! Int
                check(reads < 256, "large chapter capture has bounded layout queries (queries=\(reads))")
                window.setContentSize(NSSize(width: 402, height: 750))
                await pause()
                let largeTop = try await js("document.getElementById('large11980').getBoundingClientRect().top") as! Double
                check(abs(largeTop) < 60, "large chapter keeps the visible paragraph after resizing")
                _ = try await js("document.getElementById('p40').scrollIntoView();")
                await pause()
                let saved = try await js("window.__readingPosition.snapshot()") as! [String: Any]
                let savedOffset = saved["offset"] as! Int
                let savedPreview = saved["preview"] as! String
                check(savedOffset > 0 && !savedPreview.isEmpty, "visible text snapshot returns a persistent offset and preview")
                _ = try await js("scrollTo(0, 0)")
                _ = try await swiftOffsetJump(savedOffset)
                let pageHijacked = try await web.evaluateJavaScript("window.pageWorldOffsetHijacked === true") as! Bool
                let nativeJump = try await js("window.__readingPosition.snapshot().offset") as! Int
                check(!pageHijacked && abs(nativeJump - savedOffset) < 2,
                      "native bookmark offset jump uses the isolated position bridge instead of EPUB page code")
                _ = try await js("scrollTo(0, 0); window.__readingPosition.restoreInitial(0, \(savedOffset));")
                try await waitForRestoration()
                let restored = try await js("window.__readingPosition.snapshot()") as! [String: Any]
                let restoredOffset = restored["offset"] as! Int
                check(abs(restoredOffset - savedOffset) < 2, "saved text offset restores the same visible text instead of only a ratio (delta=\(restoredOffset - savedOffset))")
                _ = try await js("""
                    var p=document.getElementById('p40'), node=p.firstChild;
                    var middle=node.splitText(1); var mark=document.createElement('mark');
                    middle.parentNode.replaceChild(mark,middle);mark.appendChild(middle);void 0;
                    """)
                await pause()
                window.setContentSize(NSSize(width: 900, height: 620))
                await pause()
                let markedTop = try await js("document.getElementById('p40').getBoundingClientRect().top") as! Double
                check(abs(markedTop) < 60, "highlight DOM changes keep the visible paragraph after resizing (top=\(markedTop))")
                let beforeUntrusted = userScrolls
                _ = try await web.evaluateJavaScript("document.dispatchEvent(new Event('touchstart'));document.dispatchEvent(new Event('wheel'));document.dispatchEvent(new Event('keydown'));void 0;")
                await pause()
                check(userScrolls == beforeUntrusted, "EPUB synthetic input cannot drive the isolated native bridge")
                window.setContentSize(NSSize(width: 402, height: 750))
                await pause()
                _ = try await js("document.getElementById('p40').scrollIntoView();scrollBy(0,300);")
                await pause()
                let repeatedBefore = try await js("document.getElementById('p40').getBoundingClientRect().top") as! Double
                for _ in 0..<4 {
                    window.setContentSize(NSSize(width: 900, height: 620))
                    await pause()
                    window.setContentSize(NSSize(width: 402, height: 750))
                    await pause()
                }
                let repeatedAfter = try await js("document.getElementById('p40').getBoundingClientRect().top") as! Double
                check(abs(repeatedAfter-repeatedBefore) < 2, "repeated reflow does not accumulate drift inside a long paragraph (drift=\(repeatedAfter-repeatedBefore))")
                _ = try await js("window.addEventListener('resize',function(){document.body.innerHTML=document.body.innerHTML;},{once:true});")
                window.setContentSize(NSSize(width: 900, height: 620))
                await pause()
                _ = try await js("window.raceRange=document.caretRangeFromPoint(innerWidth/4,64);raceRange.setEnd(raceRange.startContainer,Math.min(raceRange.startOffset+1,raceRange.startContainer.length));window.raceTop=raceRange.getBoundingClientRect().top;")
                window.setContentSize(NSSize(width: 402, height: 750))
                await pause()
                let recoveredDelta = try await js("raceRange.getBoundingClientRect().top-raceTop") as! Double
                check(abs(recoveredDelta) < 2, "DOM replacement during reflow recovers an anchor for the next resize (delta=\(recoveredDelta))")
                _ = try await js("document.getElementById('p45').scrollIntoView();scrollBy(0,300);")
                await pause()
                let styledBefore = (try await js("window.__readingPosition.snapshot()") as! [String: Any])["offset"] as! Int
                _ = try await js("document.documentElement.style.fontSize='180%';window.__readingPosition.reflow();")
                try await waitForRestoration()
                let styledAfter = (try await js("window.__readingPosition.snapshot()") as! [String: Any])["offset"] as! Int
                _ = try await js("document.documentElement.style.fontSize='';")
                check(styledBefore > 0 && abs(styledAfter - styledBefore) < 120,
                      "font size change keeps the same text on screen (delta=\(styledAfter - styledBefore))")
                let whitespacePreview = try await js("""
                    document.body.textContent = ' '.repeat(1000000) + 'Visible words';
                    scrollTo(0, 0);
                    window.__readingPosition.snapshot().preview;
                    """) as! String
                check(whitespacePreview == "Visible words", "long whitespace does not hide the bookmark preview")
                let unboundedSlice = try await js("""
                    (function(){
                      document.body.textContent = 'X'.repeat(1000000); scrollTo(0,0);
                      window.__readingPosition.capture();
                      var original=String.prototype.slice, unbounded=false;
                      String.prototype.slice=function(start,end){
                        if(this.length > 100000 && end === undefined) unbounded=true;
                        return original.apply(this,arguments);
                      };
                      try { window.__readingPosition.snapshot(); return unbounded; }
                      finally { String.prototype.slice=original; }
                    })()
                    """) as! Bool
                check(!unboundedSlice, "bookmark preview does not copy an entire oversized text node")
                let imageOnly = try await js("""
                    document.body.innerHTML = '<div style="height:6000px;background:#eee"></div>';
                    scrollTo(0, 600);
                    window.__readingPosition.snapshot();
                    """) as! [String: Any]
                check((imageOnly["offset"] as? Int) == -1 && (imageOnly["preview"] as? String) == "",
                      "image-only content reports no text anchor so native state can fall back to its current ratio")
                let illustrated = try await js("""
                    document.body.innerHTML = '<svg width="160" height="1200"></svg><p>正文开头</p><p style="height:1800px">后文</p>';
                    scrollTo(0, 0);
                    window.__readingPosition.snapshot();
                    """) as! [String: Any]
                check(illustrated["ratio"] as? Double == 0 && illustrated["offset"] as? Int == -1,
                      "a leading illustration keeps a top bookmark instead of anchoring to offscreen text")
                _ = try await swiftOffsetJump(0)
                check((try await js("scrollY") as! Double) > 1000, "a highlight at offset zero still jumps to the first character")
                _ = try await js("window.__readingPosition.restoreInitial(0, 0);")
                try await waitForRestoration()
                check((try await js("scrollY") as! Double) == 0, "a legacy zero-offset bookmark restores the illustrated chapter start")
                _ = try await js("window.__readingPosition.restoreInitial(0.4, 0);")
                try await waitForRestoration()
                check((try await js("scrollY") as! Double) > 1000, "the first character remains a valid anchor away from the top")
                let moving = try await js("""
                    window.__readingPosition.reflow();
                    scrollTo(0, 350);
                    var movingSnapshot = window.__readingPosition.snapshot();
                    window.__readingPosition.cancel();
                    movingSnapshot;
                    """) as! [String: Any]
                check(moving["y"] as? Double == 350 && moving["offset"] as? Int == -1,
                      "a moving viewport never pairs a new ratio with a stale text anchor")
                let shortRatio = try await js("document.body.innerHTML = '<p>The end.</p>'; scrollTo(0, 0); window.__readingPosition.snapshot().ratio;") as! Double
                check(shortRatio == 1, "a chapter that fits on one screen counts as fully read")
                try await checkSections()
                try await checkSpeechSections()
                _ = try await js("""
                    document.body.innerHTML = '<div id="first" style="height:1600px">起点</div><p id="last">终点</p><span id="note">尾注</span>';
                    window.__readingPosition.setSections(['first','last']);
                    window.__readingPosition.scrollToElement('last');
                    """)
                try await waitForRestoration()
                precondition(section == "last")
                _ = try await js("window.__readingPosition.scrollToElement('first')")
                try await waitForRestoration()
                precondition(section == "first")
                _ = try await js("window.__readingPosition.scrollToElement('note')")
                try await waitForRestoration()
                precondition(section == "last")
                _ = try await js("""
                    document.body.innerHTML = '<div id="first" style="height:1200px">起点</div><p id="middle">中途</p><div style="height:1200px">末尾</div>';
                    window.__readingPosition.setSections(['first','middle']);
                    window.__readingPosition.restoreInitial(0.5, 2);
                    """)
                try await waitForRestoration()
                precondition(section == "middle")
                let spoken = try await js("""
                    document.body.innerHTML = '  开😀始<section>序<span>言</span></section><article>前<div>嵌<mark>套</mark></div>后</article><script>ignore</script><style>p{}</style>第三行<br/>第四行';
                    JSON.parse(window.__readingPosition.speechParagraphs());
                    """) as! [String: Any]
                check(spoken["paragraphs"] as? [String] == ["开😀始", "序言", "前", "嵌套", "后", "第三行", "第四行"],
                      "speech includes mixed block and inline text in order without styles or scripts")
                check(spoken["offsets"] as? [Int] == [2, 6, 8, 9, 11, 21, 24],
                      "speech offsets count every UTF-16 text node including skipped text")
                let follows = try await js("""
                    document.body.innerHTML = '<p>重复段落</p><p style="height:1100px">中段</p><p id="later">重复段落</p><p>末尾</p><div style="height:900px"></div>';
                    window.__readingPosition.speechParagraphs();
                    window.__readingPosition.followSpeech('重复段落', 2);
                    """) as! Bool
                try await waitForRestoration()
                let repeatedY = try await js("scrollY") as! Double
                check(follows && repeatedY > 1000, "speech follows the requested occurrence of a repeated paragraph")
                _ = try await js("document.getElementById('later').innerHTML = '重<mark>复段</mark>落'; scrollTo(0,0);")
                await pause()
                let followsNearest = try await js("""
                    var nextFrame = window.requestAnimationFrame;
                    window.requestAnimationFrame = function (callback) {
                      window.requestAnimationFrame = nextFrame;
                      return nextFrame.call(window, function () { setTimeout(callback, 450); });
                    };
                    window.__readingPosition.followSpeech('重复 段落', 3);
                    """) as! Bool
                try await waitForRestoration()
                let nearestY = try await js("scrollY") as! Double
                check(followsNearest && abs(nearestY - repeatedY) < 2, "speech finds the nearest matching paragraph after a highlight and index change (delta=\(nearestY - repeatedY))")
                let noJump = try await js("window.__readingPosition.followSpeech('重复段落但结尾不同', 0);") as! Bool
                await pause()
                let unchangedY = try await js("scrollY") as! Double
                check(!noJump && unchangedY == nearestY, "unmatched speech leaves the current page in place")
                _ = try await js("scrollTo(0,0); window.__readingPosition.followSpeech('重复段落 末尾', 1);")
                try await waitForRestoration()
                check((try await js("scrollY") as! Double) > 1000, "speech follows an utterance spanning consecutive DOM paragraphs")
                NSApp.terminate(nil)
            } catch { print("ERROR: \(error)"); exit(1) }
        }
    }
}
