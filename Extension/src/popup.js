const api = globalThis.browser ?? globalThis.chrome;
const TARGET = "__CASCADE_TARGET__";
const MEDIA = "__CASCADE_MEDIA__" !== "off";

const $ = (id) => document.getElementById(id);

function formatSize(bytes) {
  if (!bytes) return "";
  const units = ["B", "KB", "MB", "GB"];
  let i = 0, n = bytes;
  while (n >= 1024 && i < units.length - 1) { n /= 1024; i++; }
  return `${n.toFixed(n >= 100 || i === 0 ? 0 : 1)} ${units[i]}`;
}

function label(item) {
  if (item.type === "hls" || item.type === "dash") {
    const kind = item.type === "hls" ? "HLS stream" : "DASH stream";
    return item.quality ? `${kind} · up to ${item.quality}` : kind;
  }
  try {
    return decodeURIComponent(new URL(item.url).pathname.split("/").pop()) || "Media file";
  } catch {
    return "Media file";
  }
}

async function activeTab() {
  const [tab] = await api.tabs.query({ active: true, currentWindow: true });
  return tab;
}

async function checkApp() {
  const status = $("status");
  const reply = await api.runtime.sendMessage({ type: "ping-app" }).catch(() => null);
  if (reply?.ok) {
    status.textContent = "App connected";
    status.className = "status ok";
  } else {
    status.textContent = "App not found";
    status.className = "status bad";
    status.title = reply?.error || "Install Cascade Downloader and open it once.";
  }
}

async function showMedia() {
  const tab = await activeTab();
  const box = $("media");
  const reply = await api.runtime.sendMessage({ type: "get-media", tabId: tab?.id }).catch(() => null);
  const items = reply?.items || [];
  box.replaceChildren();
  if (!items.length) {
    const p = document.createElement("p");
    p.className = "muted";
    p.textContent = "No video or audio found yet. Play the video, then open this again.";
    box.appendChild(p);
    return;
  }
  for (const item of items) {
    const row = document.createElement("div");
    row.className = "item";
    const info = document.createElement("div");
    info.className = "info";
    const name = document.createElement("div");
    name.className = "name";
    name.textContent = label(item);
    name.title = item.url;
    const meta = document.createElement("div");
    meta.className = "meta";
    if (item.isLive) {
      const live = document.createElement("span");
      live.className = "live";
      live.textContent = "LIVE";
      meta.appendChild(live);
    }
    meta.append([item.type.toUpperCase(), formatSize(item.size), item.drm ? "DRM-protected" : ""].filter(Boolean).join(" · "));
    info.append(name, meta);

    const video = document.createElement("button");
    video.className = "primary";
    video.textContent = item.isLive ? "Record" : "Video";
    const audio = document.createElement("button");
    audio.textContent = "Audio";
    video.disabled = audio.disabled = !!item.drm;
    const go = async (audioOnly) => {
      const result = await api.runtime.sendMessage({ type: "download-media", tabId: tab.id, item, audioOnly }).catch(() => null);
      (audioOnly ? audio : video).textContent = result?.ok ? "Sent ✓" : "Failed";
    };
    video.addEventListener("click", () => go(false));
    audio.addEventListener("click", () => go(true));
    row.append(info, video, audio);
    box.appendChild(row);
  }
}

async function loadSettings() {
  const s = await api.runtime.sendMessage({ type: "get-settings" }).catch(() => null);
  if (!s) return;
  $("takeover").checked = s.takeover;
  $("showGrabber").checked = s.showGrabber;
  $("extensions").value = s.extensions;
  $("minSizeKB").value = s.minSizeKB;
  $("metadataLabels").value = s.metadataLabels;
  if (TARGET === "safari") $("takeoverRow").hidden = true; // Safari has no downloads API

  const save = (key, value) => api.storage.local.set({ [key]: value });
  $("takeover").addEventListener("change", (e) => save("takeover", e.target.checked));
  $("showGrabber").addEventListener("change", (e) => save("showGrabber", e.target.checked));
  $("extensions").addEventListener("change", (e) => save("extensions", e.target.value.trim()));
  $("minSizeKB").addEventListener("change", (e) => save("minSizeKB", Math.max(0, Number(e.target.value) || 0)));
  $("metadataLabels").addEventListener("change", (e) => save("metadataLabels", e.target.value.trim()));
}

async function checkFirefoxAccess() {
  if (TARGET !== "firefox" || !api.permissions) return;
  const origins = ["<all_urls>"];
  const granted = await api.permissions.contains({ origins });
  if (granted) return;
  $("access").hidden = false;
  $("grant").addEventListener("click", async () => {
    if (await api.permissions.request({ origins })) $("access").hidden = true;
  });
}

if (!MEDIA) {
  for (const id of ["mediaSection", "grabberRow", "detailsRow"]) $(id).hidden = true;
}
checkApp();
if (MEDIA) showMedia();
loadSettings();
checkFirefoxAccess();
