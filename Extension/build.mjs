#!/usr/bin/env node
// Builds the Cascade browser extension for each browser from one source folder.
//
//   node build.mjs            -> dist/chromium, dist/firefox, dist/safari
//   node build.mjs safari     -> dist/safari only (used by the Xcode build)
//
// No npm packages needed.

import { cpSync, mkdirSync, readFileSync, rmSync, writeFileSync, readdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = dirname(fileURLToPath(import.meta.url));
const src = join(root, "src");
const base = JSON.parse(readFileSync(join(root, "manifest.base.json"), "utf8"));

// Public key that fixes the Chromium extension ID to bjolkeadalgkbmbcoihcllpgcndfklel,
// which the native messaging host manifest allows. Not a secret.
const CHROMIUM_KEY =
  "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEApehu0S49CyNj0iBUNIge6WDhyQ1+0YWBlK4nNFxDuNbgwEcenO9aSq4iH0iLs1ZKS4LCjgtgYEu4PZA65CLoE0irML63J0oaHprMvTa59pw8ajicKvsiflKKbW6PrwHHM0dYFzXHrmnF53q+d/Q4+hYbd2fwdx6ip/fiqJGrbCD3jW8+h3QXsHPAnJ0Q42FyW1LH/RIfjV7uD+aFYuYe32JugN8iBX+8djb69+BgWgUvv8jWs74HwXGpdAzU0OgccSWQ5/GFgEuUkLVALYdSIKiSG0vBeQFRtOdobTg7jQFpNQhrUmC2nnZu1IUQgFJvmKpaAOjyjXeUXP1WR3QbGwIDAQAB";

const targets = {
  chromium(manifest) {
    manifest.key = CHROMIUM_KEY;
    manifest.background = { service_worker: "background.js" };
    manifest.permissions = ["downloads", "nativeMessaging", "contextMenus", "cookies", "storage", "webRequest", "tabs"];
    manifest.minimum_chrome_version = "116";
    return manifest;
  },
  firefox(manifest) {
    manifest.background = { scripts: ["background.js"] };
    manifest.permissions = ["downloads", "nativeMessaging", "contextMenus", "cookies", "storage", "webRequest", "tabs"];
    manifest.browser_specific_settings = {
      gecko: { id: "cascade@parthiv2412.github.io", strict_min_version: "115.0" },
    };
    return manifest;
  },
  safari(manifest) {
    // Safari has no downloads API; it offers the context menu and the video grabber.
    manifest.background = { scripts: ["background.js"], persistent: false };
    manifest.permissions = ["nativeMessaging", "contextMenus", "storage", "webRequest", "tabs"];
    return manifest;
  },
};

function build(target) {
  const out = join(root, "dist", target);
  rmSync(out, { recursive: true, force: true });
  mkdirSync(out, { recursive: true });
  cpSync(src, out, { recursive: true });

  // Bake the target into the scripts so they don't have to sniff the browser.
  for (const file of readdirSync(out)) {
    if (!file.endsWith(".js")) continue;
    const path = join(out, file);
    const text = readFileSync(path, "utf8").replaceAll("__CASCADE_TARGET__", target);
    writeFileSync(path, text);
  }

  const manifest = targets[target](structuredClone(base));
  writeFileSync(join(out, "manifest.json"), JSON.stringify(manifest, null, 2) + "\n");
  console.log(`Built ${target} -> ${out}`);
}

const requested = process.argv.slice(2);
const list = requested.length ? requested : Object.keys(targets);
for (const target of list) {
  if (!targets[target]) {
    console.error(`Unknown target "${target}". Use: ${Object.keys(targets).join(", ")}`);
    process.exit(1);
  }
  build(target);
}
