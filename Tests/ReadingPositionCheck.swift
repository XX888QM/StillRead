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
        withExtendedLifetime(probe) { app.run() }
    }
}

@MainActor
private final class Probe: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    var userScrolls = 0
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
        if let body = message.body as? [String: Any], body["kind"] as? String == "userScroll" { userScrolls += 1 }
    }
    func pause(_ seconds: Double = 0.3) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
    func check(_ condition: Bool, _ message: String) {
        guard condition else { print("FAIL: \(message)"); exit(1) }
        print("PASS: \(message)")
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
                await pause()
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
                await pause()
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
                let shortRatio = try await js("document.body.innerHTML = '<p>The end.</p>'; scrollTo(0, 0); window.__readingPosition.snapshot().ratio;") as! Double
                check(shortRatio == 1, "a chapter that fits on one screen counts as fully read")
                NSApp.terminate(nil)
            } catch { print("ERROR: \(error)"); exit(1) }
        }
    }
}
