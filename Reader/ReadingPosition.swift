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
    if (capturedY !== scrollY) selectedSection = null;
    capturedY = scrollY;
    anchor = visibleAnchor();
    if (progress() === 1) {
      if (!anchor) anchor = {};
      anchor.ratio = 1;
    }
  }
  function visibleAnchor() {
    if (scrollY <= 1) return { top: true };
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
          return { node: node, offset: offset, y: r.top };
        }
      }
    }
    // Image-only pages still have a stable element to retain.
    var el = document.elementFromPoint(innerWidth / 2, line);
    if (el && el !== document.body && el !== document.documentElement) {
      var r = el.getBoundingClientRect();
      return { element: el, fraction: r.height ? (line - r.top) / r.height : 0, y: line };
    }
    return null;
  }
  function restore() {
    if (!anchor) return false;
    if (anchor.ratio !== undefined) {
      scrollTo(0, Math.max(0, document.documentElement.scrollHeight - innerHeight) * anchor.ratio);
      return true;
    }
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
    var current = capturedY === scrollY && !api.restoring && anchor;
    var node = current && current.node, offset = current && current.offset;
    if (current && current.top) {
      var top = textNodeAt(0);
      if (top && charRect(top.node, 0).top < innerHeight) { node = top.node; offset = 0; }
    }
    var position = node ? textOffset(node, offset) : -1, ratio = progress();
    return {
      y: scrollY,
      ratio: ratio,
      offset: position,
      section: sectionAt(position, ratio),
      preview: position >= 0 ? previewAt(node, offset) : ''
    };
  }
  var sections = [], selectedSection = null;
  function anchorElement(id) {
    return document.getElementById(id) || document.getElementsByName(id)[0];
  }
  api.setSections = function (ids) {
    selectedSection = null;
    speech = null;
    speechAnchor = null;
    sections = ids.map(function (id) {
      return { id: id, element: anchorElement(id) };
    }).filter(function (entry) { return entry.element; });
    var byElement = new Map(sections.map(function (entry) { return [entry.element, entry]; }));
    var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
    var node, pos = 0;
    while (byElement.size && (node = walker.nextNode())) {
      if (node.nodeType === Node.TEXT_NODE) pos += node.length;
      else if (byElement.has(node)) {
        byElement.get(node).offset = pos;
        byElement.delete(node);
      }
    }
  };
  function sectionAt(offset, ratio) {
    if (selectedSection && capturedY === scrollY) return selectedSection;
    var edge = scrollY > 1 && ratio === 1 ? innerHeight : Math.min(64, innerHeight / 4) + 2;
    for (var i = sections.length - 1; i >= 0; i--) {
      var entry = sections[i], top = entry.element.getBoundingClientRect().top;
      if (top <= edge || (offset >= 0 && entry.offset <= offset && top < innerHeight)) return entry.id;
    }
    return null;
  }
  function reportSnapshot(captureNow) {
    var value = snapshot(captureNow);
    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.position) {
      window.webkit.messageHandlers.position.postMessage({ kind: 'position', ...value });
    }
    return value;
  }
  function schedule() {
    cancelAnimationFrame(frame);
    clearTimeout(snapshotTimer);
    width = innerWidth; height = innerHeight;
    api.restoring = true;
    frame = requestAnimationFrame(function () {
      frame = requestAnimationFrame(function () {
        var initial = anchor && (anchor.ratio !== undefined || anchor.once);
        var section = anchor && anchor.section;
        var restored = restore();
        if (section || !restored) selectedSection = restored ? section : null;
        api.restoring = false;
        capturedY = scrollY;
        // Keep the exact character across repeated reflows, not a new point on its line.
        if (initial || !restored || progress() === 1) capture();
        report();
        reportSnapshot(false);
      });
    });
  }
  api.restoreInitial = function (ratio, offset) {
    selectedSection = null;
    var safeRatio = Number.isFinite(ratio) ? Math.max(0, Math.min(1, ratio)) : 0;
    var useText = safeRatio < 1 && Number.isFinite(offset) && offset >= 0 && (offset !== 0 || safeRatio !== 0);
    anchor = useText ? { textOffset: Math.floor(offset), fallbackRatio: safeRatio } : { ratio: safeRatio };
    schedule();
  };
  api.reflow = schedule;
  api.capture = capture;
  api.snapshot = function () { return snapshot(true); };
  var speech, speechAnchor;
  function readSpeech() {
    var blocks = 'p,div,h1,h2,h3,h4,h5,h6,li,blockquote,tr,section,article';
    var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
    var paragraphs = [], offsets = [], pos = 0, start = -1, text = '', block = null, node;
    var sectionStarts = Object.create(null), byElement = new Map(sections.map(function (entry) { return [entry.element, entry.id]; }));
    function hidden(element) {
      return element.matches('script,style,[hidden],[aria-hidden="true" i]') || getComputedStyle(element).display === 'none';
    }
    var skipped = hidden(document.body) ? document.body : null, pendingSection = byElement.get(document.body);
    var target = speechAnchor && anchorElement(speechAnchor), pendingTarget = target === document.body;
    function finish() {
      if (start >= 0) {
        offsets.push(start);
        paragraphs.push(text.replace(/\s+/g, ' ').trim());
      }
      text = ''; start = -1;
    }
    while ((node = walker.nextNode())) {
      if (skipped && !skipped.contains(node)) skipped = null;
      if (node.nodeType === Node.ELEMENT_NODE) {
        if (skipped) continue;
        var lineBreak = node.matches('br');
        if (!lineBreak && hidden(node)) {
          if (node.matches('script,style')) text += ' ';
          skipped = node;
          continue;
        }
        if (lineBreak || node.matches(blocks) || byElement.has(node) || node === target) finish();
        else if (node.matches('td,th')) text += ' ';
        if (byElement.has(node)) pendingSection = byElement.get(node);
        if (node === target) pendingTarget = true;
        continue;
      }
      var base = pos;
      pos += node.length;
      if (skipped || getComputedStyle(node.parentElement).visibility !== 'visible') continue;
      var owner = node.parentElement.closest(blocks);
      if (owner !== block) { finish(); block = owner; }
      if (start < 0) {
        var first = node.nodeValue.search(/[^\s\u00ad]/);
        if (first < 0) continue;
        start = base + first;
        if (pendingSection !== undefined) {
          sectionStarts[pendingSection] = paragraphs.length;
          pendingSection = undefined;
        }
        if (pendingTarget) {
          sectionStarts[speechAnchor] = paragraphs.length;
          pendingTarget = false;
        }
        if (block && !block.hasAttribute('data-sp-idx')) block.setAttribute('data-sp-idx', paragraphs.length);
      }
      text += node.nodeValue.replace(/\u00ad/g, '');
    }
    finish();
    return { paragraphs: paragraphs, offsets: offsets, sectionStarts: sectionStarts };
  }
  api.speechParagraphs = function (extraAnchor) {
    speechAnchor = typeof extraAnchor === 'string' && !sections.some(function (entry) { return entry.id === extraAnchor; }) ? extraAnchor : null;
    speech = readSpeech();
    return JSON.stringify(speech);
  };
  api.followSpeech = function (text, index) {
    if (typeof text !== 'string' || !Number.isSafeInteger(index) || index < 0) return false;
    var key = text.replace(/[\s\u00ad]+/g, '');
    if (!key) return false;
    if (!speech) speech = readSpeech();
    var count = speech.paragraphs.length, center = Math.min(index, count - 1);
    function matches(i) {
      var used = 0;
      for (; i < count; i++) {
        var part = speech.paragraphs[i].replace(/\s+/g, '');
        if (!key.startsWith(part, used)) return false;
        used += part.length;
        if (used === key.length) return true;
      }
      return false;
    }
    for (var distance = 0; distance < count; distance++) {
      var i = center - distance;
      if (i < 0 || !matches(i)) {
        i = center + distance;
        if (!distance || i >= count || !matches(i)) continue;
      }
      selectedSection = null;
      var section = null, latest = -1;
      for (var n = 0; n < sections.length; n++) {
        var id = sections[n].id, start = speech.sectionStarts[id];
        if (start <= i && start >= latest) { section = id; latest = start; }
      }
      anchor = { textOffset: speech.offsets[i], section: section, once: true };
      schedule();
      return true;
    }
    return false;
  };
  api.scrollToOffset = function (offset) {
    var point = Number.isFinite(offset) && offset >= 0 ? textNodeAt(Math.floor(offset)) : null;
    if (!point) return false;
    selectedSection = null;
    var r = charRect(point.node, point.offset);
    scrollTo(0, scrollY + r.top - Math.min(64, innerHeight / 4));
    capture(); reportSnapshot(false);
    return true;
  };
  api.scrollToElement = function (id) {
    var e = anchorElement(id);
    if (!e) return false;
    selectedSection = null;
    var section = sections.some(function (item) { return item.id === id; }) ? id : null;
    anchor = { element: e, section: section, fraction: 0, y: Math.min(64, innerHeight / 4), once: true };
    schedule();
    return true;
  };
  api.cancel = function (event) {
    if (event && !event.isTrusted) return;
    cancelAnimationFrame(frame);
    api.restoring = false;
    if (!event) selectedSection = null;
    width = innerWidth; height = innerHeight;
    capture();
    if (event && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.position) {
      window.webkit.messageHandlers.position.postMessage({ kind: 'userScroll' });
    }
    frame = requestAnimationFrame(function () { capture(); reportSnapshot(false); });
  };
  addEventListener('scroll', function () {
    if (api.restoring || width !== innerWidth || height !== innerHeight || scrollY === capturedY) return;
    selectedSection = null;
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
  if (document.body) new MutationObserver(function () { speech = null; capture(); })
    .observe(document.body, { childList: true, characterData: true, subtree: true });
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
