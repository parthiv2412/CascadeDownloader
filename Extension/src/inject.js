// Runs in the page's own JavaScript world (injected by content.js).
// Players often fetch .m3u8 / .mpd manifests with fetch() or XMLHttpRequest; we note
// those URLs and pass them to the content script. Nothing is changed or blocked.
(() => {
  if (window.__cascadeHooked) return;
  window.__cascadeHooked = true;

  const pattern = /\.(m3u8|mpd)(\?|#|$)|\.(mp4|webm|m4a|mp3|mov)(\?|#|$)/i;
  const seen = new Set();

  function report(url) {
    try {
      const absolute = new URL(String(url), location.href).href;
      if (!/^https?:/i.test(absolute) || seen.has(absolute)) return;
      if (!pattern.test(absolute.split(/[?#]/)[0] + "")) {
        // Query strings sometimes carry the extension (…/play?file=a.m3u8)
        if (!/m3u8|\.mpd/i.test(absolute)) return;
      }
      seen.add(absolute);
      window.postMessage({ __cascade: "media-url", url: absolute }, "*");
    } catch {}
  }

  const originalFetch = window.fetch;
  if (typeof originalFetch === "function") {
    window.fetch = function (input, init) {
      try {
        report(typeof input === "string" || input instanceof URL ? input : input?.url);
      } catch {}
      return originalFetch.apply(this, arguments);
    };
  }

  const originalOpen = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (method, url) {
    try { report(url); } catch {}
    return originalOpen.apply(this, arguments);
  };
})();
