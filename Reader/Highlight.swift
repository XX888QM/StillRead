import Foundation
import SwiftData
import SwiftUI
import WebKit

@Model
final class Highlight {
    var bookID: String = ""
    var kind: String = "highlight"      // highlight / bookmark
    var chapterIndex: Int = 0           // EPUB 章序号；PDF 存 0
    var pageIndex: Int = 0              // PDF 页码；EPUB 存 0
    var scrollRatio: Double = 0         // 书签记的章内位置
    /// 书签锚定的章内字符偏移；-1 表示旧书签，回退到 scrollRatio。
    var bookmarkOffset: Int = -1
    var text: String = ""
    var startOffset: Int = 0            // 划线在该章纯文本里的字符偏移
    var length: Int = 0
    var colorRaw: String = HLColor.yellow.rawValue
    var createdAt: Date = Date()

    init(bookID: String,
         kind: String,
         chapterIndex: Int = 0,
         pageIndex: Int = 0,
         scrollRatio: Double = 0,
         text: String = "",
         startOffset: Int = 0,
         length: Int = 0,
         colorRaw: String = HLColor.yellow.rawValue) {
        self.bookID = bookID
        self.kind = kind
        self.chapterIndex = chapterIndex
        self.pageIndex = pageIndex
        self.scrollRatio = scrollRatio
        self.text = text
        self.startOffset = startOffset
        self.length = length
        self.colorRaw = colorRaw
        self.createdAt = Date()
    }

    var isBookmark: Bool { kind == "bookmark" }
    var color: HLColor { HLColor(rawValue: colorRaw) ?? .yellow }

    /// 页面上 <mark> 的 id。同一章里位置+长度一样就是同一条，不用额外存一个 uuid；
    /// 万一真存出两条一模一样的，页面上也只会套一次，正好当去重
    var domID: String { "\(chapterIndex)-\(startOffset)-\(length)" }
}

enum HLColor: String, CaseIterable, Identifiable {
    case yellow, green, blue, pink

    var id: String { rawValue }

    var label: String {
        switch self {
        case .yellow: return String(localized: "Yellow")
        case .green: return String(localized: "Green")
        case .blue: return String(localized: "Blue")
        case .pink: return String(localized: "Pink")
        }
    }

    var tint: Color {
        switch self {
        case .yellow: return .yellow
        case .green: return .green
        case .blue: return .blue
        case .pink: return .pink
        }
    }

    /// 半透明才不会把字盖死；深色背景下再压低一点，让底色继续偏暗、浅色字才看得清
    func css(dark: Bool) -> String {
        let a = dark ? "0.28" : "0.38"
        switch self {
        case .yellow: return "rgba(255,214,10,\(a))"
        case .green: return "rgba(52,199,89,\(a))"
        case .blue: return "rgba(0,122,255,\(a))"
        case .pink: return "rgba(255,45,85,\(a))"
        }
    }
}

/// 从标记列表跳过来时要滚到哪：书签给章内比例，划线给字符偏移
enum ScrollTarget: Equatable {
    case ratio(Double)
    case offset(Int)
    case anchor(String)
}

/// userContentController 会强引用 message handler，直接塞 Coordinator 就是循环引用。
/// 中间垫一层弱引用，Coordinator 该释放的时候就能释放
final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

/// 划线用的 JS。偏移量口径：Range.toString() 按规范只拼接文本节点内容，
/// 跟 TreeWalker 逐个文本节点累加出来的长度是同一套坐标，取选区和套高亮两边才对得上。
/// 不用 XPath / CSS 选择器定位，EPUB 的 HTML 结构太随意，偏移法稳得多
let highlightUserScript = """
(function () {
  if (window.__hl) return;
  var NS = window.__hl = {};

  function textWalker() {
    return document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, null);
  }

  NS.selection = function () {
    var s = window.getSelection();
    if (!s || s.rangeCount === 0 || s.isCollapsed) return null;
    var r = s.getRangeAt(0);
    var text = r.toString();
    if (!text.trim()) return null;
    var pre = document.createRange();
    pre.selectNodeContents(document.body);
    try { pre.setEnd(r.startContainer, r.startOffset); } catch (e) { return null; }
    return { text: text, start: pre.toString().length, length: text.length };
  };

  // 选区记在 JS 这边：用户点原生按钮那一下会把网页选区清掉，
  // 所以先存下来，等 Swift 说「划线」再用存的这份
  NS.pending = null;

  function report() {
    var s = NS.selection();
    NS.pending = s;
    window.webkit.messageHandlers.reader.postMessage({ kind: 'sel', has: !!s });
  }

  document.addEventListener('selectionchange', function () {
    clearTimeout(NS._t);
    NS._t = setTimeout(report, 250);
  });

  /// 把记下来的选区交给 Swift 存库
  NS.commit = function () {
    var s = NS.pending;
    if (!s) return;
    NS.pending = null;
    window.webkit.messageHandlers.reader.postMessage({
      kind: 'add', text: s.text, start: s.start, length: s.length
    });
    var sel = window.getSelection();
    if (sel) sel.removeAllRanges();
    window.webkit.messageHandlers.reader.postMessage({ kind: 'sel', has: false });
  };

  NS.apply = function (start, len, color, id) {
    if (document.querySelector('mark[data-hl-id="' + id + '"]')) return;
    var end = start + len, w = textWalker(), pos = 0, n, parts = [];
    while ((n = w.nextNode())) {
      var nlen = n.nodeValue.length;
      var a = Math.max(start - pos, 0), b = Math.min(end - pos, nlen);
      if (b > a) parts.push([n, a, b]);
      pos += nlen;
      if (pos >= end) break;
    }
    // 选区跨了几个文本节点就分段包
    for (var i = 0; i < parts.length; i++) {
      var node = parts[i][0], a2 = parts[i][1], b2 = parts[i][2];
      if (b2 < node.nodeValue.length) node.splitText(b2);
      if (a2 > 0) node = node.splitText(a2);
      var m = document.createElement('mark');
      m.setAttribute('data-hl-id', id);
      m.setAttribute('style', 'background:' + color + ';color:inherit;border-radius:2px;');
      node.parentNode.replaceChild(m, node);
      m.appendChild(node);
    }
  };

  function unwrap(m) {
    var p = m.parentNode;
    if (!p) return;
    while (m.firstChild) p.insertBefore(m.firstChild, m);
    p.removeChild(m);
    p.normalize();
  }

  // 一次把页面对齐到数据库：多的 mark 解掉、改了色的换色、缺的补上
  NS.sync = function (list) {
    var keep = {}, seen = {}, i;
    for (i = 0; i < list.length; i++) keep[list[i].id] = list[i].color;
    var ms = document.querySelectorAll('mark[data-hl-id]');
    for (i = ms.length - 1; i >= 0; i--) {
      var m = ms[i], id = m.getAttribute('data-hl-id');
      if (keep[id] === undefined) unwrap(m);
      else { m.style.background = keep[id]; seen[id] = 1; }
    }
    for (i = 0; i < list.length; i++) {
      if (!seen[list[i].id]) NS.apply(list[i].start, list[i].length, list[i].color, list[i].id);
    }
  };

  NS.hitTest = function (x, y) {
    var e = document.elementFromPoint(x, y), id = '';
    while (e && e !== document.body) {
      if (e.localName === 'a' && e.hasAttribute('href')) return '#link';
      if (!id && e.localName === 'mark' && e.getAttribute('data-hl-id')) id = e.getAttribute('data-hl-id');
      e = e.parentElement;
    }
    return id;
  };

  /// 把整章文本按"折叠连续空白"拼成一个串，同时记下每个字符对应的 DOM 位置。
  /// 这样跟 Swift 侧 plainText 的口径完全一样，「第几次出现」两边数出来必然一致；
  /// 逐个文本节点单独搜的老办法会因为跨节点、连续空白而错位
  function flatten() {
    var w = textWalker(), chars = [], map = [], node;
    while ((node = w.nextNode())) {
      var s = node.nodeValue;
      for (var i = 0; i < s.length; i++) {
        if (/\\s/.test(s[i])) {
          if (chars.length && chars[chars.length - 1] === ' ') continue;
          chars.push(' ');
        } else {
          chars.push(s[i]);
        }
        map.push({ node: node, offset: i });
      }
    }
    return { text: chars.join(''), map: map };
  }

  /// 跳到本章第 n 次出现 q 的地方（n 从 0 起），滚过去并黄闪一下
  NS.findNth = function (q, n) {
    if (!q) return false;
    var flat = flatten();
    var hay = flat.text.toLowerCase();
    var needle = q.replace(/\\s+/g, ' ').toLowerCase();
    if (!needle) return false;
    var at = -1, from = 0, count = 0;
    while ((at = hay.indexOf(needle, from)) !== -1) {
      if (count === n) break;
      count++;
      from = at + needle.length;
    }
    if (at === -1) return false;
    var startPos = flat.map[at];
    var endPos = flat.map[Math.min(at + needle.length - 1, flat.map.length - 1)];
    if (!startPos || !endPos) return false;
    var r = document.createRange();
    r.setStart(startPos.node, startPos.offset);
    r.setEnd(endPos.node, Math.min(endPos.node.nodeValue.length, endPos.offset + 1));
    var top = r.getBoundingClientRect().top;
    window.scrollTo(0, Math.max(0, window.scrollY + top - window.innerHeight * 0.3));
    var flash = document.createElement('mark');
    flash.setAttribute('style', 'background:#FFD54F;color:inherit;transition:background 1.2s;');
    try { r.surroundContents(flash); } catch (e) { return true; }
    setTimeout(function () {
      flash.style.background = 'transparent';
      setTimeout(function () { unwrap(flash); }, 1300);
    }, 900);
    return true;
  };

  NS.scrollToOffset = function (off) {
    var w = textWalker(), pos = 0, n;
    while ((n = w.nextNode())) {
      var l = n.nodeValue.length;
      if (pos + l > off) {
        var r = document.createRange();
        r.setStart(n, Math.max(0, off - pos));
        r.setEnd(n, Math.min(l, off - pos + 1));
        var top = r.getBoundingClientRect().top;
        window.scrollTo(0, Math.max(0, window.scrollY + top - window.innerHeight * 0.2));
        return true;
      }
      pos += l;
    }
    return false;
  };
})();
"""
