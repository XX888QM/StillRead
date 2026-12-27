import AppKit
import WebKit

@main
@MainActor
final class HighlightWebCheck: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private var additions: [[String: Any]] = []

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let probe = HighlightWebCheck()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.userContentController.add(probe, name: "reader")
        config.userContentController.addUserScript(WKUserScript(
            source: highlightUserScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true
        ))
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 390, height: 750), configuration: config)
        web.navigationDelegate = probe
        web.loadHTMLString("<body style='color:#b8b8b8'>第一段第二段</body>", baseURL: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { fatalError("WebKit timeout") }
        withExtendedLifetime(web) { app.run() }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], body["kind"] as? String == "add" else { return }
        additions.append(body)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            do {
                let passed = try await webView.callAsyncJavaScript("""
                    const s = getSelection(), node = document.body.firstChild;
                    function select(length) {
                      s.setBaseAndExtent(node, 0, node, length);
                      document.dispatchEvent(new Event('selectionchange'));
                    }
                    select(3);
                    await new Promise(resolve => setTimeout(resolve, 300));
                    select(6);
                    s.removeAllRanges();
                    document.dispatchEvent(new Event('selectionchange'));
                    __hl.commit();
                    __hl.commit();
                    document.body.innerHTML = 'İstanbul 📖 <span>先读</span>书，读书 ıi Straße';
                    const text = document.body.textContent;
                    __hl.apply(0, 3, 'pink', 'a');
                    function flashed(query, n, fromEnd, skip) {
                      if (!__hl.findNth(query, n, fromEnd, skip)) return '';
                      return Array.from(document.querySelectorAll('mark:not([data-hl-id])'),
                        el => el.textContent).join('');
                    }
                    if (flashed('读书', 0) !== '读书' || flashed('读书', 1) !== '读书') return false;
                    if (flashed('i', 0) !== 'i' || flashed('STRASSE', 0) !== 'Straße') return false;
                    if (flashed('书', 1) !== '书') return false;
                    const last = document.querySelector('mark:not([data-hl-id])');
                    if (getComputedStyle(last).color !== 'rgb(28, 28, 30)') return false;
                    await new Promise(resolve => setTimeout(resolve, 1100));
                    if (document.body.textContent !== text || document.querySelectorAll('mark').length !== 1
                        || document.querySelector('mark[data-hl-id="a"]').textContent !== 'İst') return false;
                    document.body.innerHTML = '📖搜<span>索</span>结果';
                    if (flashed('搜索', 0) !== '搜索') return false;
                    const parts = document.querySelectorAll('mark');
                    s.setBaseAndExtent(parts[0].firstChild, 0, parts[1].firstChild, 1);
                    document.dispatchEvent(new Event('selectionchange'));
                    await new Promise(resolve => setTimeout(resolve, 1300));
                    if (document.querySelector('mark') || s.toString() !== '搜索') return false;
                    if (flashed('搜索', 0) !== '搜索') return false;
                    document.dispatchEvent(new Event('selectionchange'));
                    s.removeAllRanges();
                    document.dispatchEvent(new Event('selectionchange'));
                    if (flashed('结果', 0) !== '结果') return false;
                    __hl.commit();
                    document.body.innerHTML = '<script>目标</script><style>目标</style>'
                        + '<i hidden>目标</i><div style="display:none"><b>目标</b></div>'
                        + '<i aria-hidden="TRUE">目标</i><b style="visibility:collapse">目标</b>'
                        + '<b style="visibility:hidden">目标</b>📖目<em hidden>目标</em>标'
                        + '<span id="last" aria-hidden="false">目标</span>co&shy;operate';
                    const original = document.body.textContent;
                    if (flashed('目标', 0) !== '目标' || document.querySelector('#last mark')) return false;
                    if (flashed('目标', 1) !== '目标' || !document.querySelector('#last mark')) return false;
                    if (__hl.findNth('目标', 2) || document.body.textContent !== original) return false;
                    if (flashed('cooperate', 0) !== 'co\\u00adoperate') return false;
                    document.body.innerHTML = '<div style="visibility:hidden">暗<span>暗</span>'
                        + '<span style="visibility:visible">可<b>见</b><i style="visibility:collapse">暗</i></span>暗</div>'
                        + '<div style="display:none"><b style="visibility:visible">暗</b></div>';
                    if (flashed('可见', 0) !== '可见' || __hl.findNth('暗', 0)) return false;
                    const fragment = document.createRange();
                    fragment.selectNodeContents(document.body);
                    if (__hl.selection(fragment)?.text !== '可见') return false;
                    document.body.innerHTML = '📚<b>目</b><em hidden>插入📖内容</em><i>标</i>';
                    s.setBaseAndExtent(document.querySelector('b').firstChild, 0, document.querySelector('i').firstChild, 1);
                    document.dispatchEvent(new Event('selectionchange'));
                    const selected = __hl.selection();
                    s.removeAllRanges();
                    document.dispatchEvent(new Event('selectionchange'));
                    __hl.commit();
                    __hl.sync([{id: 'saved', start: selected.start, length: selected.length, color: 'pink'}]);
                    if (document.querySelector('em mark')
                        || Array.from(document.querySelectorAll('mark'), m => m.textContent).join('') !== '目标') return false;
                    document.body.innerHTML = 'aaaaa';
                    if (flashed('aaa', 0, true) !== 'aaa' || document.body.firstChild.nodeValue !== 'aa') return false;
                    document.body.innerHTML = '\\n<h1>书</h1>\\n<p>aaaaa</p>';
                    if (flashed('aaa', 0, false, 5) !== 'aaa'
                        || document.querySelector('p').firstChild.nodeValue !== 'aa') return false;
                    document.body.innerHTML = '📖ß   <i hidden>暗</i>aaaaa';
                    return flashed('aaa', 0, false, 6) === 'aaa' && document.querySelector('mark').previousSibling.nodeValue === 'aa';
                    """, arguments: [:], in: nil, contentWorld: .page)
                precondition(passed as? Bool == true)
                precondition(additions.count == 3)
                precondition(additions[0]["text"] as? String == "第一段第二段")
                precondition(additions[0]["start"] as? Int == 0 && additions[0]["length"] as? Int == 6)
                precondition(additions[1]["text"] as? String == "搜索")
                precondition(additions[1]["start"] as? Int == 2 && additions[1]["length"] as? Int == 2)
                precondition(additions[2]["text"] as? String == "目标")
                precondition(additions[2]["start"] as? Int == 2 && additions[2]["length"] as? Int == 8)
                NSApp.terminate(nil)
            } catch {
                fatalError(error.localizedDescription)
            }
        }
    }
}
