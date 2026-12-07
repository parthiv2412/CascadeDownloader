// Cascade Downloader — background script (shared by Chromium, Firefox and Safari builds).
//
// * Takes over browser downloads and hands them to the Cascade app (Chromium/Firefox).
// * Adds "Download with Cascade" context menu items (all browsers).
// * Watches network requests and page reports for video/audio and HLS/DASH streams,
//   so the content script can show a "Download video" button.

const api = globalThis.browser ?? globalThis.chrome;
const TARGET = "__CASCADE_TARGET__"; // replaced by build.mjs: chromium | firefox | safari
const HOST = "io.github.parthiv2412.cascade";
// "off" in the Mac App Store build, which has no video grabber (build.mjs).
const MEDIA = "__CASCADE_MEDIA__" !== "off";

const DEFAULTS = {
  takeover: true,
  showGrabber: true,
  minSizeKB: 0,
  extensions:
    "zip rar 7z tar gz bz2 xz tgz dmg pkg iso img exe msi apk deb rpm " +
    "mp4 mkv mov avi webm m4v wmv flv mp3 m4a aac wav flac ogg opus " +
    "pdf epub doc docx xls xlsx ppt pptx bin torrent",
  // Page labels whose values are saved into downloaded videos' metadata.
  metadataLabels: "Release date, Actress, Actor, Maker, Genre, Code",
};

const TAKEOVER_MIME_PREFIXES = [
  "application/zip", "application/x-zip", "application/x-rar", "application/x-7z",
  "application/x-apple-diskimage", "application/x-iso9660", "application/octet-stream",
  "application/x-msdownload", "application/vnd.android.package-archive", "application/pdf",
  "video/", "audio/",
];

async function getSettings() {
  try {
    return { ...DEFAULTS, ...(await api.storage.local.get(DEFAULTS)) };
  } catch {
    return { ...DEFAULTS };
  }
}

// ---------------------------------------------------------------------------
// Talking to the app

async function nativeMessage(message) {
  try {
    const reply = await api.runtime.sendNativeMessage(HOST, message);
    return reply ?? { ok: false, error: "No reply" };
  } catch (error) {
    return { ok: false, error: String(error?.message ?? error) };
  }
}

async function cookieHeader(url) {
  if (!api.cookies?.getAll) return undefined;
  try {
    const cookies = await api.cookies.getAll({ url });
    const header = cookies.map((c) => `${c.name}=${c.value}`).join("; ");
    return header || undefined;
  } catch {
    return undefined;
  }
}

function clean(object) {
  return Object.fromEntries(Object.entries(object).filter(([, v]) => v !== undefined && v !== null && v !== ""));
}

async function sendToApp(url, extra = {}) {
  const request = clean({
    kind: extra.kind ?? "file",
    url,
    urls: extra.urls,
    filename: extra.filename,
    referrer: extra.referrer,
    userAgent: navigator.userAgent,
    cookies: await cookieHeader(url),
    pageTitle: extra.pageTitle,
    pageURL: extra.pageURL,
    mediaType: extra.mediaType,
    isLive: extra.isLive === true ? true : undefined,
    audioOnly: extra.audioOnly === true ? true : undefined,
    posterURL: extra.posterURL,
    details: extra.details && Object.keys(extra.details).length ? extra.details : undefined,
  });
  return nativeMessage({ type: "add", request });
}

/** Asks the page's top frame for its title, poster and labelled details. */
async function pageInfoFor(tabId, fromFrame = {}) {
  const settings = await getSettings();
  let info = {};
  if (tabId != null) {
    const message = { type: "collect-page-info", labels: settings.metadataLabels };
    try {
      info = (await api.tabs.sendMessage(tabId, message, { frameId: 0 })) || {};
    } catch {
      // Safari may not support targeting a frame; ask the tab instead.
      try { info = (await api.tabs.sendMessage(tabId, message)) || {}; } catch {}
    }
  }
  return {
    title: info.title,
    // A poster found next to the player (possibly in an embedded frame) beats og:image.
    posterURL: fromFrame.posterURL || info.posterURL,
    details: info.details,
  };
}

// ---------------------------------------------------------------------------
// Download takeover (Chromium and Firefox; Safari has no downloads API)

function basename(path) {
  if (!path) return "";
  return path.split(/[\\/]/).pop();
}

function extensionOf(name) {
  const clean = (name || "").split(/[?#]/)[0];
  const dot = clean.lastIndexOf(".");
  return dot > 0 ? clean.slice(dot + 1).toLowerCase() : "";
}

const handledDownloads = new Set();

if (api.downloads?.onCreated) {
  api.downloads.onCreated.addListener(async (item) => {
    const settings = await getSettings();
    if (!settings.takeover) return;

    const url = item.finalUrl || item.url;
    if (!/^https?:/i.test(url) || handledDownloads.has(item.id)) return;
    // Chromium sets byExtensionId for downloads started by extensions; don't loop.
    if (item.byExtensionId) return;

    const name = basename(item.filename) || basename(new URL(url).pathname);
    const ext = extensionOf(name) || extensionOf(url);
    const wanted = settings.extensions.split(/[\s,]+/).filter(Boolean).map((e) => e.toLowerCase());
    const mime = (item.mime || "").toLowerCase();
    const byExt = ext && wanted.includes(ext);
    const byMime = !ext && TAKEOVER_MIME_PREFIXES.some((p) => mime.startsWith(p));
    if (!byExt && !byMime) return;
    if (settings.minSizeKB > 0 && item.totalBytes > 0 && item.totalBytes < settings.minSizeKB * 1024) return;

    handledDownloads.add(item.id);
    try { await api.downloads.pause(item.id); } catch { /* may already be done */ }

    const reply = await sendToApp(url, {
      filename: basename(item.filename) || undefined,
      referrer: item.referrer || undefined,
    });

    if (reply.ok) {
      try { await api.downloads.cancel(item.id); } catch {}
      try { await api.downloads.erase({ id: item.id }); } catch {}
    } else {
      // App not installed or not reachable: let the browser finish the download.
      console.warn("Cascade: app not reachable, leaving download to the browser.", reply.error);
      try { await api.downloads.resume(item.id); } catch {}
    }
  });
}

// ---------------------------------------------------------------------------
// Context menus

function createMenus() {
  if (!api.contextMenus) return;
  Promise.resolve(api.contextMenus.removeAll())
    .catch(() => {})
    .then(() => {
      api.contextMenus.create({ id: "cascade-link", title: "Download with Cascade", contexts: ["link"] });
      if (MEDIA) api.contextMenus.create({ id: "cascade-media", title: "Download with Cascade", contexts: ["video", "audio"] });
      api.contextMenus.create({ id: "cascade-all", title: "Download All Links with Cascade", contexts: ["page", "selection"] });
    });
}

api.runtime.onInstalled?.addListener(createMenus);
api.runtime.onStartup?.addListener(createMenus);
if (TARGET === "safari") createMenus();

api.contextMenus?.onClicked.addListener(async (info, tab) => {
  const page = { pageTitle: tab?.title, pageURL: tab?.url, referrer: tab?.url };
  if (info.menuItemId === "cascade-link" && info.linkUrl) {
    await sendToApp(info.linkUrl, page);
  } else if (info.menuItemId === "cascade-media") {
    const src = info.srcUrl || "";
    if (/^https?:/i.test(src)) {
      const type = classify(src, "");
      const info = await pageInfoFor(tab?.id);
      await sendToApp(src, {
        ...page, kind: "media", mediaType: type === "file" ? "file" : type,
        pageTitle: info.title || tab?.title, posterURL: info.posterURL, details: info.details,
      });
    } else if (tab?.id != null) {
      // blob: sources come from MediaSource; offer what the grabber found instead.
      sendToTab(tab.id, { type: "open-panel" });
    }
  } else if (info.menuItemId === "cascade-all" && tab?.id != null) {
    let links = [];
    try {
      links = await api.tabs.sendMessage(tab.id, { type: "collect-links", selectionOnly: !!info.selectionText });
    } catch {}
    const settings = await getSettings();
    const wanted = settings.extensions.split(/[\s,]+/).filter(Boolean);
    const urls = [...new Set((links || []).filter((u) => wanted.includes(extensionOf(u))))];
    if (urls.length) await sendToApp(urls[0], { ...page, urls: urls.slice(1) });
  }
});

// ---------------------------------------------------------------------------
// Media detection

/** tabId -> Map(url -> media entry) */
const tabMedia = new Map();

// Chromium stops idle service workers after ~30 s; keep findings in session storage
// so they survive until the browser closes.
const ready = (async () => {
  try {
    const saved = (await api.storage.session?.get("tabMedia"))?.tabMedia ?? {};
    for (const [tabId, entries] of Object.entries(saved)) {
      tabMedia.set(Number(tabId), new Map(entries.map((e) => [e.url, e])));
    }
  } catch {}
})();

function persistMedia() {
  try {
    const plain = Object.fromEntries([...tabMedia].map(([tabId, map]) => [tabId, [...map.values()]]));
    api.storage.session?.set({ tabMedia: plain })?.catch?.(() => {});
  } catch {}
}

function classify(url, contentType) {
  const path = url.toLowerCase().split(/[?#]/)[0];
  const ct = (contentType || "").toLowerCase();
  if (ct.includes("mpegurl") || path.endsWith(".m3u8")) return "hls";
  if (ct.includes("dash+xml") || path.endsWith(".mpd")) return "dash";
  // Stream segments, subtitles and init chunks aren't useful on their own.
  if (/\.(ts|m4s|m4f|cmfv|cmfa|aac|vtt|webvtt|key)$/.test(path) || ct.includes("mp2t") || ct.includes("iso.segment")) return null;
  if (ct.startsWith("video/") || ct.startsWith("audio/")) return "file";
  if (/\.(mp4|webm|mov|m4v|mkv|flv|mp3|m4a|ogg|oga|opus|wav|flac)$/.test(path)) return "file";
  return null;
}

function header(headers, name) {
  const h = (headers || []).find((x) => x.name.toLowerCase() === name);
  return h?.value;
}

function totalSize(headers) {
  const range = header(headers, "content-range");
  if (range && range.includes("/")) {
    const total = Number(range.split("/").pop());
    if (Number.isFinite(total)) return total;
  }
  const length = Number(header(headers, "content-length"));
  return Number.isFinite(length) ? length : undefined;
}

const DRM_MARKERS = [
  "sample-aes", "com.apple.streamingkeydelivery", "com.apple.fps", "edef8ba9-79d6-4ace-a3c8-27dcd51d21ed",
  "com.widevine", "9a04f079-9840-4286-ab92-e65be0885f95", "com.microsoft.playready",
];

/** Fetches a manifest to learn: master or variant, live or VOD, DRM or not, and its title. */
async function analyzeManifest(entry) {
  try {
    const response = await fetch(entry.url, { credentials: "include" });
    if (!response.ok) return;
    const text = (await response.text()).slice(0, 2_000_000);
    const lower = text.toLowerCase();
    if (entry.type === "hls") {
      const keyLines = text.split(/\r?\n/).filter((l) => /^#EXT-X-(SESSION-)?KEY/.test(l)).join("\n").toLowerCase();
      entry.drm = DRM_MARKERS.some((m) => keyLines.includes(m));
      entry.isMaster = text.includes("#EXT-X-STREAM-INF");
      if (entry.isMaster) {
        const lines = text.split(/\r?\n/);
        entry.variants = [];
        let best = 0;
        lines.forEach((line, i) => {
          if (!line.startsWith("#EXT-X-STREAM-INF")) return;
          const uri = lines.slice(i + 1).find((l) => l && !l.startsWith("#"));
          if (uri) entry.variants.push(new URL(uri.trim(), entry.url).href);
          const res = /RESOLUTION=(\d+)x(\d+)/.exec(line);
          if (res) best = Math.max(best, Number(res[2]));
        });
        if (best) entry.quality = `${best}p`;
      } else {
        entry.isLive = !text.includes("#EXT-X-ENDLIST") && !text.includes("#EXT-X-PLAYLIST-TYPE:VOD");
      }
    } else if (entry.type === "dash") {
      entry.drm = lower.includes("<contentprotection");
      entry.isLive = /type\s*=\s*"dynamic"/i.test(text);
    }
    entry.analyzed = true;
  } catch {
    entry.analyzed = true;
  }
}

/** Hide variant playlists that belong to a master we already have; live-ness comes from the variant. */
function visibleMedia(tabId) {
  const map = tabMedia.get(tabId);
  if (!map) return [];
  const all = [...map.values()];
  const variantURLs = new Set(all.filter((e) => e.isMaster).flatMap((e) => e.variants || []));
  for (const master of all.filter((e) => e.isMaster)) {
    const variant = all.find((e) => master.variants?.includes(e.url) && e.isLive !== undefined);
    if (variant) master.isLive = variant.isLive;
  }
  return all
    .filter((e) => !variantURLs.has(e.url))
    .sort((a, b) => (b.type !== "file") - (a.type !== "file") || (b.size || 0) - (a.size || 0));
}

function sendToTab(tabId, message) {
  try {
    const p = api.tabs.sendMessage(tabId, message);
    p?.catch?.(() => {});
  } catch {}
}

const notifyTimers = new Map();
function notifyTab(tabId) {
  clearTimeout(notifyTimers.get(tabId));
  notifyTimers.set(tabId, setTimeout(() => {
    const items = visibleMedia(tabId);
    const count = items.length;
    try {
      api.action.setBadgeText({ tabId, text: count ? String(count) : "" });
      api.action.setBadgeBackgroundColor?.({ tabId, color: "#1F4FD8" });
    } catch {}
    sendToTab(tabId, { type: "media", items });
    persistMedia();
  }, 300));
}

async function addMedia(tabId, url, info = {}) {
  if (tabId == null || tabId < 0 || !/^https?:/i.test(url)) return;
  await ready;
  const type = info.type ?? classify(url, info.contentType);
  if (!type) return;
  // Ignore tiny files (UI sounds, preview clips) unless the response was a byte range.
  if (type === "file" && info.size !== undefined && info.size < 300 * 1024 && !info.ranged) return;

  if (!tabMedia.has(tabId)) tabMedia.set(tabId, new Map());
  const map = tabMedia.get(tabId);
  let entry = map.get(url);
  if (!entry) {
    if (map.size > 60) return; // pages that load hundreds of clips
    entry = { url, type, size: info.size, mime: info.contentType, found: Date.now() };
    map.set(url, entry);
    if (type === "hls" || type === "dash") await analyzeManifest(entry);
  } else if (info.size && !entry.size) {
    entry.size = info.size;
  }
  notifyTab(tabId);
}

if (MEDIA && api.webRequest?.onHeadersReceived) {
  try {
    api.webRequest.onHeadersReceived.addListener(
      (details) => {
        if (details.tabId < 0 || details.statusCode >= 400) return;
        const contentType = header(details.responseHeaders, "content-type");
        const type = classify(details.url, contentType);
        if (!type) return;
        addMedia(details.tabId, details.url, {
          type,
          contentType,
          size: totalSize(details.responseHeaders),
          ranged: details.statusCode === 206,
        });
      },
      { urls: ["http://*/*", "https://*/*"], types: ["media", "xmlhttprequest", "other", "object", "sub_frame"] },
      ["responseHeaders"]
    );
  } catch (error) {
    console.warn("Cascade: webRequest unavailable; relying on page detection.", error);
  }
}

api.tabs.onRemoved.addListener((tabId) => {
  tabMedia.delete(tabId);
  persistMedia();
});
api.tabs.onUpdated.addListener((tabId, change) => {
  // A new page (not just a hash change): forget what the old page played.
  if (change.status === "loading" && change.url) {
    tabMedia.delete(tabId);
    notifyTab(tabId);
  }
});

// ---------------------------------------------------------------------------
// Messages from content scripts and the popup

api.runtime.onMessage.addListener((message, sender, sendResponse) => {
  const tabId = message.tabId ?? sender.tab?.id;

  switch (message.type) {
    case "page-media":
      if (!MEDIA) return false;
      for (const found of message.items || []) addMedia(tabId, found.url, { type: classify(found.url, found.mime) ?? found.type });
      return false;

    case "get-media":
      if (!MEDIA) { sendResponse({ items: [] }); return false; }
      ready.then(() => sendResponse({ items: visibleMedia(tabId) }));
      return true;

    case "download-media": {
      if (!MEDIA) { sendResponse({ ok: false, error: "Not available" }); return false; }
      const item = message.item;
      (async () => {
        let tab = sender.tab;
        if (!tab && tabId != null) {
          try { tab = await api.tabs.get(tabId); } catch {}
        }
        const info = await pageInfoFor(tab?.id ?? tabId, message.pageInfo || {});
        const reply = await sendToApp(item.url, {
          kind: "media",
          mediaType: item.type,
          isLive: item.isLive === true,
          audioOnly: message.audioOnly === true,
          pageTitle: info.title || tab?.title,
          pageURL: tab?.url,
          referrer: tab?.url,
          posterURL: info.posterURL,
          details: info.details,
        });
        sendResponse(reply);
      })();
      return true; // async response
    }

    case "ping-app":
      nativeMessage({ type: "ping" }).then(sendResponse);
      return true;

    case "get-settings":
      getSettings().then((settings) => sendResponse({
        ...settings, showGrabber: MEDIA && settings.showGrabber, media: MEDIA, target: TARGET,
      }));
      return true;

    default:
      return false;
  }
});
