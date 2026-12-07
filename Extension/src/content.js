// Cascade Downloader — content script.
//
// * Reports video/audio sources the page uses (DOM + fetch/XHR hook) to the background.
// * Shows a "Download video" button over playing videos (the video grabber), with a
//   panel listing every stream found on the page.
(() => {
  const api = globalThis.browser ?? globalThis.chrome;
  if (window.__cascadeContent) return;
  window.__cascadeContent = true;

  const isTop = window === window.top;
  // "off" in the Mac App Store build, which has no video grabber (build.mjs).
  const MEDIA = "__CASCADE_MEDIA__" !== "off";
  let settings = { showGrabber: "__CASCADE_MEDIA__" !== "off" };
  let mediaItems = [];

  function send(message) {
    try {
      const result = api.runtime.sendMessage(message);
      if (result?.catch) return result.catch(() => undefined);
      return Promise.resolve(result);
    } catch {
      return Promise.resolve(undefined);
    }
  }

  // -------------------------------------------------------------------------
  // Finding media

  const pending = new Map();
  let reportTimer;
  function queueReport(url) {
    if (!url || !/^https?:/i.test(url)) return;
    pending.set(url, { url });
    clearTimeout(reportTimer);
    reportTimer = setTimeout(() => {
      const items = [...pending.values()];
      pending.clear();
      send({ type: "page-media", items });
    }, 400);
  }

  function injectHook() {
    try {
      const script = document.createElement("script");
      script.src = api.runtime.getURL("inject.js");
      script.async = false;
      script.onload = () => script.remove();
      (document.head || document.documentElement).appendChild(script);
    } catch {}
  }
  if (MEDIA) injectHook();

  window.addEventListener("message", (event) => {
    if (event.source !== window || event.data?.__cascade !== "media-url") return;
    queueReport(event.data.url);
  });

  function directSources(el) {
    const list = [el.currentSrc, el.src, ...[...el.querySelectorAll("source")].map((s) => s.src)];
    return [...new Set(list.filter((s) => s && /^https?:/i.test(s)))];
  }

  function scanMedia() {
    for (const el of document.querySelectorAll("video, audio")) {
      for (const src of directSources(el)) queueReport(src);
    }
  }

  let scanTimer;
  const observer = new MutationObserver(() => {
    clearTimeout(scanTimer);
    scanTimer = setTimeout(scanMedia, 800);
  });
  function startObserving() {
    scanMedia();
    observer.observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ["src"] });
  }
  if (!MEDIA) {
    // Links only.
  } else if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", startObserving, { once: true });
  } else {
    startObserving();
  }

  // -------------------------------------------------------------------------
  // Page details for the downloaded file's metadata (title, poster, labelled facts)

  const DEFAULT_LABELS = "Release date, Actress, Actor, Maker, Genre, Code";

  function textOf(el) {
    return (el?.textContent || "").replace(/\s+/g, " ").trim();
  }

  function absolute(url) {
    try { return new URL(url, location.href).href; } catch { return undefined; }
  }

  function cssURL(el) {
    const bg = getComputedStyle(el).backgroundImage || "";
    const m = /url\(["']?(.*?)["']?\)/.exec(bg);
    return m ? absolute(m[1]) : undefined;
  }

  // Players keep the poster in different attributes: the standard one, or data-* ones
  // that their script reads (Plyr, Video.js, lazy loaders…).
  const POSTER_ATTRIBUTES = ["poster", "data-poster", "data-poster-url", "data-thumbnail", "data-thumb", "data-cover", "data-image"];

  function posterAttribute(el) {
    for (const name of POSTER_ATTRIBUTES) {
      const value = el?.getAttribute?.(name)?.trim();
      if (value && !value.startsWith("data:")) {
        const url = absolute(value);
        if (url && /^https?:/i.test(url)) return url;
      }
    }
    return undefined;
  }

  /** The video's poster: a poster attribute on the video or its player wrapper, a player
   *  overlay's background image, or the page's preview image. */
  function findPoster(video) {
    // The given video first, then any other video on the page (it may be scrolled out of view).
    const videos = [...new Set([video, ...document.querySelectorAll("video")].filter(Boolean))];
    for (const v of videos) {
      let node = v;
      for (let depth = 0; node && depth < 4; depth++, node = node.parentElement) {
        const url = posterAttribute(node);
        if (url) return url;
      }
    }
    let node = video?.parentElement ?? videos[0]?.parentElement;
    for (let depth = 0; node && depth < 4; depth++, node = node.parentElement) {
      for (const el of node.querySelectorAll('[class*="poster" i], [class*="thumbnail" i], [class*="cover" i]')) {
        const url = el.tagName === "IMG" ? absolute(el.currentSrc || el.src) : cssURL(el);
        if (url && /^https?:/i.test(url)) return url;
      }
    }
    const meta = document.querySelector('meta[property="og:image"], meta[name="og:image"], meta[name="twitter:image"]');
    if (meta?.content) return absolute(meta.content);
    for (const script of document.querySelectorAll('script[type="application/ld+json"]')) {
      try {
        const data = JSON.parse(script.textContent);
        const items = Array.isArray(data) ? data : [data, ...(data["@graph"] || [])];
        for (const item of items) {
          const thumb = item?.thumbnailUrl;
          const url = Array.isArray(thumb) ? thumb[0] : thumb;
          if (url) return absolute(url);
        }
      } catch {}
    }
    return undefined;
  }

  const normLabel = (s) => s.toLowerCase().replace(/[:：]\s*$/, "").trim();

  function valueFrom(el, exclude) {
    if (!el) return "";
    const links = [...el.querySelectorAll("a")]
      .filter((a) => !exclude || !exclude.contains(a))
      .map(textOf)
      .filter(Boolean);
    if (links.length) return [...new Set(links)].join(", ");
    let text = textOf(el);
    if (exclude) text = text.replace(textOf(exclude), "");
    return text.replace(/^[:：\s,-]+/, "").trim();
  }

  /** Finds "Label: value" pairs on the page for the labels the user listed. */
  function collectDetails(labelList) {
    const wanted = labelList.split(/[,\n]/).map((l) => l.trim()).filter(Boolean);
    const byNorm = new Map(wanted.map((l) => [normLabel(l), l]));
    const details = {};
    if (!document.body || !wanted.length) return details;

    for (const el of document.body.querySelectorAll("span, strong, b, em, dt, th, td, label, div, p, li, h3, h4, h5")) {
      if (Object.keys(details).length === wanted.length) break;
      if (el.closest("cascade-grabber, script, style, nav, footer")) continue;
      const own = textOf(el);
      if (!own || own.length > 200) continue;

      // "Label: value" inside one element without child elements.
      if (el.children.length === 0) {
        const m = /^([^:：]{1,40})[:：]\s*(.+)$/.exec(own);
        const key = m && byNorm.get(normLabel(m[1]));
        if (key && !details[key]) { details[key] = m[2].trim(); continue; }
      }

      if (own.length > 40) continue;
      const key = byNorm.get(normLabel(own));
      if (!key || details[key]) continue;

      let value = "";
      // <dt>Label</dt><dd>value</dd>, <th>Label</th><td>value</td>
      if (/^(DT|TH)$/.test(el.tagName)) value = valueFrom(el.nextElementSibling);
      // <div><span>Label:</span> <a>value</a></div>
      if (!value && el.parentElement && textOf(el.parentElement).length < 500) {
        value = valueFrom(el.parentElement, el);
      }
      // <div>Label</div><div>value</div>
      if (!value) value = valueFrom(el.nextElementSibling);
      if (value && value.length < 300) details[key] = value;
    }
    return details;
  }

  function collectPageInfo(labels, video) {
    return {
      title: document.title?.trim() || undefined,
      posterURL: findPoster(video || bestVideo()),
      details: collectDetails(labels || DEFAULT_LABELS),
    };
  }

  // -------------------------------------------------------------------------
  // The grabber button and panel

  let host, root, button, panel, list, note, activeVideo, hideTimer;
  let panelOpen = false;

  const CSS = `
    :host { all: initial; }
    .btn, .panel { font: 13px -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; color: #fff; }
    .btn {
      position: fixed; display: none; align-items: center; gap: 6px;
      padding: 6px 11px 6px 9px; border-radius: 8px; border: 0; cursor: pointer;
      background: linear-gradient(180deg, #2EC4E6, #1F4FD8); box-shadow: 0 4px 14px rgba(0,0,0,.35);
      font-weight: 600; z-index: 2147483647; opacity: .96;
    }
    .btn:hover { opacity: 1; filter: brightness(1.07); }
    .btn svg { width: 16px; height: 16px; }
    .panel {
      position: fixed; display: none; width: 340px; max-height: 360px; overflow: auto;
      background: rgba(28,30,36,.97); border-radius: 12px; box-shadow: 0 12px 40px rgba(0,0,0,.5);
      padding: 8px; z-index: 2147483647; backdrop-filter: blur(12px);
    }
    .title { font-weight: 600; padding: 6px 8px 8px; display: flex; justify-content: space-between; }
    .close { cursor: pointer; opacity: .6; border: 0; background: none; color: #fff; font-size: 15px; }
    .note { padding: 6px 8px; margin: 0 0 6px; border-radius: 8px; background: rgba(255,170,0,.15); color: #ffcf70; font-size: 12px; display: none; }
    .row { display: flex; align-items: center; gap: 8px; padding: 8px; border-radius: 8px; }
    .row:hover { background: rgba(255,255,255,.06); }
    .info { flex: 1; min-width: 0; }
    .name { white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
    .meta { font-size: 11px; opacity: .65; margin-top: 2px; display: flex; gap: 6px; align-items: center; }
    .live { background: #e5383b; color: #fff; border-radius: 3px; padding: 0 4px; font-weight: 700; font-size: 10px; opacity: 1; }
    .act { border: 0; border-radius: 6px; padding: 5px 9px; cursor: pointer; font: 600 12px -apple-system, sans-serif; }
    .act.primary { background: #2F6BFF; color: #fff; }
    .act.secondary { background: rgba(255,255,255,.12); color: #fff; }
    .act:disabled { opacity: .4; cursor: default; }
    .empty { padding: 12px 8px; opacity: .7; }
    .status { padding: 6px 8px 2px; font-size: 12px; opacity: .85; }
  `;

  const ICON = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"><polyline points="7 5 12 9 17 5" opacity=".5"/><polyline points="7 10 12 14 17 10" opacity=".75"/><polyline points="7 15 12 19 17 15"/></svg>`;

  function ensureUI() {
    if (host) return;
    host = document.createElement("cascade-grabber");
    root = host.attachShadow({ mode: "closed" });
    const style = document.createElement("style");
    style.textContent = CSS;
    root.appendChild(style);

    button = document.createElement("button");
    button.className = "btn";
    button.innerHTML = ICON; // static markup, no page data
    const label = document.createElement("span");
    label.textContent = "Download video";
    button.appendChild(label);
    button.addEventListener("click", (e) => {
      e.preventDefault();
      e.stopPropagation();
      panelOpen ? closePanel() : openPanel();
    });
    button.addEventListener("mouseenter", () => clearTimeout(hideTimer));
    root.appendChild(button);

    panel = document.createElement("div");
    panel.className = "panel";
    const title = document.createElement("div");
    title.className = "title";
    const t = document.createElement("span");
    t.textContent = "Cascade Downloader";
    const close = document.createElement("button");
    close.className = "close";
    close.textContent = "✕";
    close.addEventListener("click", closePanel);
    title.append(t, close);
    note = document.createElement("div");
    note.className = "note";
    list = document.createElement("div");
    panel.append(title, note, list);
    root.appendChild(panel);

    (document.body || document.documentElement).appendChild(host);
    document.addEventListener("keydown", (e) => { if (e.key === "Escape") closePanel(); }, true);
  }

  function videoArea(v) {
    const r = v.getBoundingClientRect();
    return r.width >= 200 && r.height >= 112 && r.bottom > 0 && r.top < innerHeight ? r.width * r.height : 0;
  }

  function bestVideo() {
    let best = null, area = 0;
    for (const v of document.querySelectorAll("video")) {
      const a = videoArea(v);
      if (a > area) { best = v; area = a; }
    }
    return best;
  }

  function hasSomethingToOffer(video) {
    return mediaItems.length > 0 || (video && directSources(video).length > 0);
  }

  function placeButton(video) {
    const r = video.getBoundingClientRect();
    const width = button.offsetWidth || 150;
    button.style.top = `${Math.max(6, r.top + 10)}px`;
    button.style.left = `${Math.min(innerWidth - width - 6, Math.max(6, r.right - width - 10))}px`;
  }

  function showButton(video, duration = 2500) {
    if (!settings.showGrabber || !video || !hasSomethingToOffer(video)) return;
    ensureUI();
    activeVideo = video;
    button.style.display = "flex";
    placeButton(video);
    clearTimeout(hideTimer);
    if (!panelOpen) hideTimer = setTimeout(() => { if (!panelOpen) button.style.display = "none"; }, duration);
  }

  function itemLabel(item) {
    if (item.type === "hls" || item.type === "dash") {
      const kind = item.type === "hls" ? "HLS stream" : "DASH stream";
      return item.quality ? `${kind} · up to ${item.quality}` : kind;
    }
    try {
      const name = decodeURIComponent(new URL(item.url).pathname.split("/").pop() || "");
      return name || "Video file";
    } catch {
      return "Video file";
    }
  }

  function formatSize(bytes) {
    if (!bytes) return "";
    const units = ["B", "KB", "MB", "GB"];
    let i = 0, n = bytes;
    while (n >= 1024 && i < units.length - 1) { n /= 1024; i++; }
    return `${n.toFixed(n >= 100 || i === 0 ? 0 : 1)} ${units[i]}`;
  }

  function allItems() {
    const items = [...mediaItems];
    if (activeVideo) {
      for (const src of directSources(activeVideo)) {
        if (!items.some((i) => i.url === src)) {
          const lower = src.toLowerCase();
          const type = lower.includes(".m3u8") ? "hls" : lower.includes(".mpd") ? "dash" : "file";
          items.unshift({ url: src, type });
        }
      }
    }
    return items;
  }

  function renderPanel() {
    list.replaceChildren();
    const protectedVideo = activeVideo?.mediaKeys;
    note.style.display = protectedVideo ? "block" : "none";
    note.textContent = protectedVideo ? "This video player uses DRM. Protected videos can't be downloaded." : "";

    const items = allItems();
    if (!items.length) {
      const empty = document.createElement("div");
      empty.className = "empty";
      empty.textContent = "No downloadable video found yet. Start playing the video and try again.";
      list.appendChild(empty);
      return;
    }
    for (const item of items) {
      const row = document.createElement("div");
      row.className = "row";
      const info = document.createElement("div");
      info.className = "info";
      const name = document.createElement("div");
      name.className = "name";
      name.textContent = itemLabel(item);
      name.title = item.url;
      const meta = document.createElement("div");
      meta.className = "meta";
      if (item.isLive) {
        const live = document.createElement("span");
        live.className = "live";
        live.textContent = "LIVE";
        meta.appendChild(live);
      }
      const details = document.createElement("span");
      details.textContent = [item.type.toUpperCase(), formatSize(item.size), item.drm ? "DRM-protected" : ""]
        .filter(Boolean).join(" · ");
      meta.appendChild(details);
      info.append(name, meta);

      const video = document.createElement("button");
      video.className = "act primary";
      video.textContent = item.isLive ? "Record" : "Video";
      const audio = document.createElement("button");
      audio.className = "act secondary";
      audio.textContent = "Audio";
      if (item.drm) { video.disabled = true; audio.disabled = true; }
      video.addEventListener("click", () => download(item, false, row));
      audio.addEventListener("click", () => download(item, true, row));
      row.append(info, video, audio);
      list.appendChild(row);
    }
  }

  async function download(item, audioOnly, row) {
    const pageInfo = { posterURL: findPoster(activeVideo || bestVideo()) };
    const reply = await send({ type: "download-media", item, audioOnly, pageInfo });
    const status = document.createElement("div");
    status.className = "status";
    status.textContent = reply?.ok
      ? "✓ Sent to Cascade"
      : `Couldn't reach the Cascade app${reply?.error ? ` (${reply.error})` : ""}. Is it installed and opened once?`;
    row.after(status);
    setTimeout(() => status.remove(), 5000);
  }

  function openPanel() {
    ensureUI();
    activeVideo = activeVideo || bestVideo();
    panelOpen = true;
    clearTimeout(hideTimer);
    renderPanel();
    panel.style.display = "block";
    const r = button.style.display === "flex" ? button.getBoundingClientRect() : { bottom: 60, right: innerWidth - 20 };
    panel.style.top = `${Math.min(innerHeight - 200, r.bottom + 6)}px`;
    panel.style.left = `${Math.max(6, Math.min(innerWidth - 346, r.right - 340))}px`;
  }

  function closePanel() {
    panelOpen = false;
    if (panel) panel.style.display = "none";
    if (button) hideTimer = setTimeout(() => { button.style.display = "none"; }, 1200);
  }

  // Show the button while the pointer is over a video, and briefly when one starts playing.
  let moveScheduled = false;
  document.addEventListener("pointermove", (e) => {
    if (moveScheduled || !settings.showGrabber) return;
    moveScheduled = true;
    requestAnimationFrame(() => {
      moveScheduled = false;
      for (const v of document.querySelectorAll("video")) {
        const r = v.getBoundingClientRect();
        if (videoArea(v) && e.clientX >= r.left && e.clientX <= r.right && e.clientY >= r.top && e.clientY <= r.bottom) {
          showButton(v);
          return;
        }
      }
    });
  }, { passive: true, capture: true });

  document.addEventListener("play", (e) => {
    if (e.target instanceof HTMLVideoElement) {
      scanMedia();
      setTimeout(() => showButton(e.target, 4000), 600);
    }
  }, true);

  addEventListener("scroll", () => { if (activeVideo && button?.style.display === "flex") placeButton(activeVideo); }, { passive: true, capture: true });
  addEventListener("resize", () => { if (activeVideo && button?.style.display === "flex") placeButton(activeVideo); });

  // -------------------------------------------------------------------------
  // Messages from the background

  api.runtime.onMessage.addListener((message, _sender, sendResponse) => {
    switch (message.type) {
      case "media":
        mediaItems = message.items || [];
        if (panelOpen) renderPanel();
        return false;
      case "open-panel":
        if (bestVideo() || isTop) openPanel();
        return false;
      case "collect-page-info":
        sendResponse(collectPageInfo(message.labels));
        return false;
      case "collect-links": {
        if (!isTop) return false;
        let anchors = [...document.querySelectorAll("a[href]")];
        if (message.selectionOnly) {
          const selection = getSelection();
          anchors = anchors.filter((a) => selection && selection.containsNode(a, true));
        }
        sendResponse(anchors.map((a) => a.href).filter((h) => /^https?:/i.test(h)));
        return false;
      }
      default:
        return false;
    }
  });

  send({ type: "get-settings" }).then((s) => { if (s) settings = s; });
  send({ type: "get-media" }).then((r) => { if (r?.items) mediaItems = r.items; });
  api.storage?.onChanged?.addListener((changes) => {
    if (changes.showGrabber) settings.showGrabber = MEDIA && changes.showGrabber.newValue;
  });
})();
