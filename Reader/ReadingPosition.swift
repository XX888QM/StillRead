// JavaScript injected into EPUB/TXT chapters to retain the visible reading position.
let readingPositionUserScript = #"""
(function () {
  if (window.__readingPosition) return;
  var api = window.__readingPosition = { restoring: false };
  var width = innerWidth, height = innerHeight, anchor = null, frame = 0;
  var capturedY = scrollY;

  function charRect(node, offset) {
    var range = document.createRange();
    range.setStart(node, offset);
    range.setEnd(node, Math.min(offset + 1, node.length));
    return range.getBoundingClientRect();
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
  function report() {
    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.position) {
      window.webkit.messageHandlers.position.postMessage({ kind: 'positionRestored', ratio: Math.max(0, Math.min(1, scrollY / Math.max(1, document.documentElement.scrollHeight - innerHeight))) });
    }
  }
  function schedule() {
    cancelAnimationFrame(frame);
    width = innerWidth; height = innerHeight;
    api.restoring = true;
    frame = requestAnimationFrame(function () {
      frame = requestAnimationFrame(function () {
        var initial = anchor && anchor.ratio !== undefined;
        var restored = restore();
        api.restoring = false;
        capturedY = scrollY;
        // Keep the exact character across repeated reflows, not a new point on its line.
        if (initial || !restored) capture();
        report();
      });
    });
  }
  api.restoreInitial = function (ratio) {
    anchor = { ratio: Number.isFinite(ratio) ? Math.max(0, Math.min(1, ratio)) : 0 };
    schedule();
  };
  api.capture = capture;
  api.cancel = function (event) {
    if (event && !event.isTrusted) return;
    cancelAnimationFrame(frame);
    api.restoring = false;
    anchor = null;
    width = innerWidth; height = innerHeight;
    if (event && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.position) {
      window.webkit.messageHandlers.position.postMessage({ kind: 'userScroll' });
    }
    frame = requestAnimationFrame(function () { capture(); report(); });
  };
  addEventListener('scroll', function () {
    if (api.restoring || width !== innerWidth || height !== innerHeight || scrollY === capturedY) return;
    cancelAnimationFrame(frame);
    frame = requestAnimationFrame(capture);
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
