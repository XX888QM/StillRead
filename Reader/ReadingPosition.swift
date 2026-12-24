// JavaScript injected into EPUB/TXT chapters to retain the visible reading position.
let readingPositionUserScript = #"""
(function () {
  if (window.__readingPosition) return;
  var api = window.__readingPosition = { restoring: false };
  var width = innerWidth, height = innerHeight, anchor = null, frame = 0, snapshotTimer = 0;
  var capturedY = scrollY;

  function charRect(node, offset) {
    var range = document.createRange();
    range.setStart(node, offset);
    range.setEnd(node, Math.min(offset + 1, node.length));
    return range.getBoundingClientRect();
  }
  function textWalker() {
    return document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, null);
  }
  // This only runs after scrolling has settled or when the native app explicitly saves.
  // Keeping it out of capture() avoids walking an entire long chapter on every scroll frame.
  function textOffset(node, offset) {
    var w = textWalker(), pos = 0, n;
    while ((n = w.nextNode())) {
      if (n === node) return pos + Math.max(0, Math.min(offset, n.length));
      pos += n.length;
    }
    return -1;
  }
  function textNodeAt(offset) {
    var w = textWalker(), pos = 0, n;
    while ((n = w.nextNode())) {
      if (offset < pos + n.length) return { node: n, offset: Math.max(0, offset - pos) };
      pos += n.length;
    }
    return null;
  }
  function previewAt(node, offset) {
    if (!node) return '';
    var w = textWalker(), started = false, text = '', n;
    while ((n = w.nextNode()) && text.length < 120) {
      if (n === node) started = true;
      if (!started) continue;
      var start = n === node ? offset : 0;
      while (start < n.length && text.length < 120) {
        text = (text + n.nodeValue.slice(start, start + 256)).replace(/\s+/g, ' ').trimStart();
        start += 256;
      }
    }
    return text.replace(/\s+/g, ' ').trim().slice(0, 120);
  }
  function capture() {
    // Resize can emit scroll before resize: keep the last anchor from the old layout.
    if (api.restoring || width !== innerWidth || height !== innerHeight || !document.body) return;
    capturedY = scrollY;
    if (scrollY <= 1) { anchor = { top: true }; return; }
    var line = Math.min(64, innerHeight / 4);
    // Hit-test visible text instead of scanning every earlier paragraph on each scroll.
    for (var y = line; y < Math.min(innerHeight, line + 128); y += 32) {
      for (var x = 1; x <= 3; x++) {
        var range = document.caretRangeFromPoint(innerWidth * x / 4, y);
        if (!range || range.startContainer.nodeType !== Node.TEXT_NODE) continue;
        var node = range.startContainer, offset = Math.min(range.startOffset, node.length - 1);
        if (offset < 0) continue;
        var r = charRect(node, offset);
        if (r.height > 0 && r.bottom > line && r.top < innerHeight) {
          anchor = { node: node, offset: offset, y: r.top }; return;
        }
      }
    }
    // Image-only pages still have a stable element to retain.
    var el = document.elementFromPoint(innerWidth / 2, line);
    if (el && el !== document.body && el !== document.documentElement) {
      var r = el.getBoundingClientRect();
      anchor = { element: el, fraction: r.height ? (line - r.top) / r.height : 0, y: line };
    } else anchor = null;
  }
  function restore() {
    if (!anchor) return false;
    if (anchor.top) { scrollTo(0, 0); return true; }
    if (anchor.textOffset !== undefined) {
      var point = textNodeAt(anchor.textOffset);
      if (point) {
        anchor = { node: point.node, offset: point.offset, y: anchor.y || Math.min(64, innerHeight / 4) };
        return restore();
      }
      if (anchor.fallbackRatio === undefined) return false;
      anchor = { ratio: anchor.fallbackRatio };
      return restore();
    }
    if (anchor.ratio !== undefined) {
      scrollTo(0, Math.max(0, document.documentElement.scrollHeight - innerHeight) * anchor.ratio);
      return true;
    }
    if (anchor.element && anchor.element.isConnected) {
      var r = anchor.element.getBoundingClientRect();
      scrollTo(0, scrollY + r.top + r.height * anchor.fraction - anchor.y);
      return true;
    }
    if (anchor.node && anchor.node.isConnected && anchor.offset < anchor.node.length) {
      scrollTo(0, scrollY + charRect(anchor.node, anchor.offset).top - anchor.y);
      return true;
    }
    return false;
  }
  function progress() {
    var max = document.documentElement.scrollHeight - innerHeight;
    return max <= 1 || max - scrollY <= 24 ? 1 : Math.max(0, Math.min(1, scrollY / max));
  }
  function report() {
    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.position) {
      window.webkit.messageHandlers.position.postMessage({ kind: 'positionRestored', ratio: progress(), fits: document.documentElement.scrollHeight - innerHeight <= 1 });
    }
  }
  function snapshot(captureNow) {
    if (captureNow) capture();
    var node = anchor && anchor.node, offset = anchor && anchor.offset;
    if (anchor && anchor.top) { var top = textNodeAt(0); node = top && top.node; offset = top && top.offset; }
    var position = node ? textOffset(node, offset) : -1;
    return {
      ratio: progress(),
      offset: position,
      preview: position >= 0 ? previewAt(node, offset) : ''
    };
  }
  function reportSnapshot(captureNow) {
    var value = snapshot(captureNow);
    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.position) {
      window.webkit.messageHandlers.position.postMessage({ kind: 'position', ratio: value.ratio, offset: value.offset, preview: value.preview });
    }
    return value;
  }
  function schedule() {
    cancelAnimationFrame(frame);
    width = innerWidth; height = innerHeight;
    api.restoring = true;
    frame = requestAnimationFrame(function () {
      frame = requestAnimationFrame(function () {
        var initial = anchor && (anchor.ratio !== undefined || anchor.once);
        var restored = restore();
        api.restoring = false;
        capturedY = scrollY;
        // Keep the exact character across repeated reflows, not a new point on its line.
        if (initial || !restored) capture();
        report();
        reportSnapshot(false);
      });
    });
  }
  api.restoreInitial = function (ratio, offset) {
    var safeRatio = Number.isFinite(ratio) ? Math.max(0, Math.min(1, ratio)) : 0;
    anchor = Number.isFinite(offset) && offset >= 0 ? { textOffset: Math.floor(offset), fallbackRatio: safeRatio } : { ratio: safeRatio };
    schedule();
  };
  api.reflow = schedule;
  api.capture = capture;
  api.snapshot = function () { return snapshot(true); };
  api.scrollToOffset = function (offset) {
    var point = Number.isFinite(offset) && offset >= 0 ? textNodeAt(Math.floor(offset)) : null;
    if (!point) return false;
    var r = charRect(point.node, point.offset);
    scrollTo(0, scrollY + r.top - Math.min(64, innerHeight / 4));
    capture(); reportSnapshot(false);
    return true;
  };
  api.scrollToElement = function (id) {
    var e = document.getElementById(id) || document.getElementsByName(id)[0];
    if (!e) return false;
    anchor = { element: e, fraction: 0, y: Math.min(64, innerHeight / 4), once: true };
    schedule();
    return true;
  };
  api.cancel = function (event) {
    if (event && !event.isTrusted) return;
    cancelAnimationFrame(frame);
    api.restoring = false;
    anchor = null;
    width = innerWidth; height = innerHeight;
    if (event && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.position) {
      window.webkit.messageHandlers.position.postMessage({ kind: 'userScroll' });
    }
    frame = requestAnimationFrame(function () { capture(); reportSnapshot(false); });
  };
  addEventListener('scroll', function () {
    if (api.restoring || width !== innerWidth || height !== innerHeight || scrollY === capturedY) return;
    cancelAnimationFrame(frame);
    frame = requestAnimationFrame(capture);
    clearTimeout(snapshotTimer);
    snapshotTimer = setTimeout(function () { reportSnapshot(true); }, 250);
  }, { passive: true });
  addEventListener('resize', function (event) {
    if (!event.isTrusted) return;
    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.position) {
      window.webkit.messageHandlers.position.postMessage({ kind: 'reflow' });
    }
    // One correction after layout settles; further resizes replace it, user input cancels it.
    schedule();
  });
  ['touchstart', 'pointerdown', 'wheel', 'keydown'].forEach(function (event) {
    document.addEventListener(event, api.cancel, { passive: true, capture: true });
  });
  // Highlighting splits/replaces text nodes without scrolling.
  if (document.body) new MutationObserver(capture).observe(document.body, { childList: true, characterData: true, subtree: true });
  frame = requestAnimationFrame(capture);
})();
"""#

struct AutoScrollPacer {
    private var carry = 0.0
    private var issued = false
    private var lastY = -1.0
    private(set) var stalledTicks = 0

    mutating func step(y: Double, speed: Double) -> (pixels: Int, reachedEnd: Bool) {
        var reachedEnd = false
        if abs(y - lastY) >= 0.25 {
            stalledTicks = 0
        } else if issued || stalledTicks > 0 {
            stalledTicks += 1
            if stalledTicks == 30 {
                stalledTicks = 0
                reachedEnd = true
            }
        }
        lastY = y
        carry += 1.2 * speed
        let pixels = Int(carry)
        carry -= Double(pixels)
        issued = pixels > 0
        return (pixels, reachedEnd)
    }
}
