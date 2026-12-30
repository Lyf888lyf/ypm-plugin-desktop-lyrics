// YesPlayMusic macOS arm64 Native Desktop Lyrics Plugin
// Bridges YesPlayMusic 3.2.0 player state & lyrics APIs to the bundled native Swift/AppKit overlay.

const BINARY_PATH = "bin/desktop-lyrics";
const SETTINGS_POLL_MS = 1000;
const DRIFT_SYNC_MS = 5000;
const MAX_RESTART_ATTEMPTS = 3;

let overlayProc = null;
let overlayReady = false;
let permissionHintShown = false;
let controlHintShown = false;
let userClosedOverlay = false;
let restartCount = 0;
let restartTimer = null;
let lastConfigKey = "";
let lastTrackKey = "";
let lastPlaying = false;
let latestState = null;
let latestLyrics = null;
let launchError = null;

function tr(key, fallback) {
  try {
    if (typeof host !== "undefined" && typeof host.t === "function") {
      const translated = host.t(key);
      if (translated && translated !== key) return translated;
    }
  } catch (_) {}
  return fallback;
}

function showToast(text) {
  try {
    if (typeof host !== "undefined" && host.ui && typeof host.ui.toast === "function") {
      host.ui.toast(String(text).slice(0, 120));
    }
  } catch (_) {}
}

function readSetting(key, source) {
  if (source && Object.prototype.hasOwnProperty.call(source, key)) {
    return String(source[key] ?? "");
  }
  try {
    if (typeof host !== "undefined" && typeof host.setting === "function") {
      return String(host.setting(key) ?? "");
    }
  } catch (_) {}
  return "";
}

function parseBoolDefaultFalse(raw) {
  const s = String(raw || "").trim().toLowerCase();
  return s === "true" || s === "1" || s === "on" || s === "yes";
}

function parseOffsetMs(raw) {
  const n = Number.parseInt(String(raw || "0").trim(), 10);
  if (!Number.isFinite(n)) return 0;
  return Math.max(-30000, Math.min(30000, n));
}

function parseFontSize(raw) {
  const n = Number.parseInt(String(raw || "30").trim(), 10);
  if (!Number.isFinite(n)) return 30;
  return Math.max(16, Math.min(72, n));
}

function collectConfig(overrideSettings) {
  const posRaw = readSetting("windowPosition", overrideSettings);
  const windowPosition = ["menubar_left", "menubar_center", "menubar_right", "floating"].includes(posRaw)
    ? posRaw
    : "menubar_left";

  const displayModeRaw = readSetting("displayMode", overrideSettings);
  const displayMode = ["bilingual", "dual_line", "original"].includes(displayModeRaw)
    ? displayModeRaw
    : "bilingual";

  const karaokeRaw = readSetting("karaoke", overrideSettings);
  const karaoke = karaokeRaw !== "off";

  const fontSize = parseFontSize(readSetting("fontSize", overrideSettings));

  const colorThemeRaw = readSetting("colorTheme", overrideSettings);
  const colorTheme = ["aurora", "apple", "amber", "sakura", "emerald"].includes(colorThemeRaw)
    ? colorThemeRaw
    : "aurora";

  const bgRaw = readSetting("backgroundStyle", overrideSettings);
  const backgroundStyle = ["hover", "glass", "none"].includes(bgRaw) ? bgRaw : "hover";

  const showMenuBar = readSetting("showMenuBar", overrideSettings) !== "hide";
  const hideWhenPaused = parseBoolDefaultFalse(readSetting("hideWhenPaused", overrideSettings));
  const clickThrough = parseBoolDefaultFalse(readSetting("clickThrough", overrideSettings));
  const lyricOffsetMs = parseOffsetMs(readSetting("lyricOffsetMs", overrideSettings));

  let language = "zh-CN";
  try {
    if (typeof host !== "undefined" && typeof host.language === "function") {
      language = host.language() || "zh-CN";
    }
  } catch (_) {}

  return {
    windowPosition,
    displayMode,
    karaoke,
    fontSize,
    colorTheme,
    backgroundStyle,
    showMenuBar,
    hideWhenPaused,
    clickThrough,
    lyricOffsetMs,
    language,
  };
}

function trackKeyOf(track) {
  if (!track) return "";
  return `${track.source || ""}:${track.id || ""}:${track.name || ""}`;
}

function sendMessage(msg) {
  if (!overlayProc || typeof overlayProc.write !== "function") return false;
  try {
    overlayProc.write(JSON.stringify(msg) + "\n");
    return true;
  } catch (e) {
    console.warn("[desktop-lyrics] write failed:", e && e.message ? e.message : e);
    return false;
  }
}

function pushConfig(force = false, overrideSettings = null) {
  const cfg = collectConfig(overrideSettings);
  const key = JSON.stringify(cfg);
  if (!force && key === lastConfigKey) return;
  lastConfigKey = key;
  sendMessage({ type: "config", config: cfg });
}

async function fetchAndPushState(fallbackEvent = null) {
  let snapshot = null;
  try {
    if (typeof host !== "undefined" && host.player && typeof host.player.current === "function") {
      snapshot = await host.player.current();
    }
  } catch (e) {
    console.warn("[desktop-lyrics] host.player.current() failed:", e && e.message ? e.message : e);
  }

  if (!snapshot && fallbackEvent) {
    snapshot = {
      track: fallbackEvent.track ?? null,
      playing: Boolean(fallbackEvent.playing),
      position: Number.isFinite(fallbackEvent.position) ? Math.max(0, Math.round(fallbackEvent.position)) : 0,
      duration: fallbackEvent.track && Number.isFinite(fallbackEvent.track.duration)
        ? fallbackEvent.track.duration
        : undefined,
      updatedAt: Date.now(),
    };
  }

  if (!snapshot) return;
  latestState = snapshot;
  lastPlaying = Boolean(snapshot.playing);
  const newKey = trackKeyOf(snapshot.track);
  const trackChanged = newKey !== lastTrackKey;
  lastTrackKey = newKey;

  sendMessage({ type: "state", state: snapshot });

  if (trackChanged) {
    await fetchAndPushLyrics();
  }
}

async function fetchAndPushLyrics(explicitSnapshot = null) {
  let snapshot = explicitSnapshot;
  if (!snapshot) {
    try {
      if (typeof host !== "undefined" && host.player && typeof host.player.lyrics === "function") {
        snapshot = await host.player.lyrics();
      }
    } catch (e) {
      console.warn("[desktop-lyrics] host.player.lyrics() failed:", e && e.message ? e.message : e);
      return;
    }
  }
  if (!snapshot) return;
  latestLyrics = snapshot;
  sendMessage({ type: "lyrics", lyrics: snapshot });
}

async function handleControlCommand(command) {
  try {
    if (!host || !host.player) return;
    if (command === "play" && typeof host.player.play === "function") {
      await host.player.play();
    } else if (command === "pause" && typeof host.player.pause === "function") {
      await host.player.pause();
    }
    setTimeout(() => {
      fetchAndPushState().catch(() => {});
    }, 120);
  } catch (e) {
    const msg = e && e.message ? e.message : String(e);
    console.warn("[desktop-lyrics] playback control failed:", msg);
    if (!controlHintShown) {
      controlHintShown = true;
      showToast(tr("toast.needControlPermission", "请在插件设置中勾选「允许播放与暂停」并保存"));
    }
  }
}

async function readStdoutLoop(proc) {
  if (!proc || typeof proc.readLine !== "function") return;
  while (overlayProc === proc) {
    let line;
    try {
      line = await proc.readLine();
    } catch (_) {
      break;
    }
    if (line === null || line === undefined) break;
    const trimmed = String(line).trim();
    if (!trimmed) continue;

    let msg;
    try {
      msg = JSON.parse(trimmed);
    } catch (_) {
      console.debug("[desktop-lyrics] native stdout:", trimmed);
      continue;
    }

    if (msg.type === "ready") {
      overlayReady = true;
      restartCount = 0;
      pushConfig(true);
      if (latestState) {
        sendMessage({ type: "state", state: latestState });
      }
      if (latestLyrics) {
        sendMessage({ type: "lyrics", lyrics: latestLyrics });
      }
      fetchAndPushState().catch(() => {});
      fetchAndPushLyrics().catch(() => {});
    } else if (msg.type === "control") {
      handleControlCommand(msg.command).catch(() => {});
    } else if (msg.type === "sync") {
      pushConfig(true);
      fetchAndPushState().catch(() => {});
      fetchAndPushLyrics().catch(() => {});
    } else if (msg.type === "log" && msg.message) {
      console.info("[desktop-lyrics]", msg.message);
    }
  }
}

function scheduleRestart() {
  if (userClosedOverlay || restartTimer || restartCount >= MAX_RESTART_ATTEMPTS) return;
  restartCount += 1;
  const delayMs = restartCount * 2000;
  console.warn(`[desktop-lyrics] native overlay exited unexpectedly, restarting in ${delayMs}ms (${restartCount}/${MAX_RESTART_ATTEMPTS})`);
  restartTimer = setTimeout(() => {
    restartTimer = null;
    ensureOverlayRunning({ notify: false });
  }, delayMs);
}

function watchProcessExit(proc) {
  if (!proc || typeof proc.wait !== "function") return;
  Promise.resolve(proc.wait()).then(
    (code) => {
      if (overlayProc !== proc) return;
      const errOut = typeof proc.errorOutput === "function" ? proc.errorOutput().trim() : "";
      if (errOut) {
        console.warn("[desktop-lyrics] stderr:", errOut);
      }
      overlayProc = null;
      overlayReady = false;
      if (code === 0) {
        userClosedOverlay = true;
        console.info("[desktop-lyrics] native overlay closed cleanly (exit 0)");
      } else {
        scheduleRestart();
      }
    },
    (err) => {
      if (overlayProc !== proc) return;
      console.warn("[desktop-lyrics] wait() rejected:", err && err.message ? err.message : err);
      overlayProc = null;
      overlayReady = false;
      scheduleRestart();
    }
  );
}

function ensureOverlayRunning(options = {}) {
  const notify = options.notify !== false;
  const force = Boolean(options.force);

  if (overlayProc) return { ok: true, pid: overlayProc.pid || 0 };
  if (userClosedOverlay && !force) return { ok: false, reason: "closed_by_user" };

  if (typeof host === "undefined" || host.platform !== "darwin") {
    const msg = tr("toast.unsupportedPlatform", "此桌面歌词插件仅支持 macOS Apple Silicon (arm64)");
    launchError = msg;
    console.warn("[desktop-lyrics]", msg);
    if (notify) showToast(msg);
    return { ok: false, error: msg };
  }

  if (typeof host.spawn !== "function") {
    const msg = tr("toast.needProcessPermission", "请点击插件卡片「⋯」开启「允许运行本机程序」后重新加载");
    launchError = msg;
    if (notify && !permissionHintShown) {
      permissionHintShown = true;
      showToast(msg);
    }
    return { ok: false, error: msg };
  }

  const args = [];
  if (host.pid) args.push("--parent", String(host.pid));
  if (host.dataDir) args.push("--data-dir", String(host.dataDir));

  try {
    const proc = host.spawn(BINARY_PATH, args);
    overlayProc = proc;
    overlayReady = false;
    userClosedOverlay = false;
    launchError = null;
    console.info(`[desktop-lyrics] launched native overlay (PID ${proc.pid || "?"})`);
    readStdoutLoop(proc).catch(() => {});
    watchProcessExit(proc);
    pushConfig(true);
    return { ok: true, pid: proc.pid || 0 };
  } catch (e) {
    const rawMsg = e && e.message ? e.message : String(e);
    console.warn("[desktop-lyrics] host.spawn failed:", rawMsg);
    const lower = rawMsg.toLowerCase();
    let friendly;
    if (lower.includes("not found") || lower.includes("no such file") || lower.includes("cannot find")) {
      friendly = tr("toast.binaryMissing", "未找到本机桌面歌词程序 bin/desktop-lyrics，请先执行构建脚本");
    } else {
      friendly = tr("toast.needProcessPermission", "请点击插件卡片「⋯」开启「允许运行本机程序」后重新加载");
    }
    launchError = `${friendly} (${rawMsg})`;
    if (notify && !permissionHintShown) {
      permissionHintShown = true;
      showToast(friendly);
    }
    return { ok: false, error: launchError };
  }
}

// ── Exported YesPlayMusic Plugin Callbacks ──

export async function playback(event) {
  if (!overlayProc && !userClosedOverlay) {
    ensureOverlayRunning({ notify: false });
  }
  pushConfig(false);
  await fetchAndPushState(event);
}

export async function lyricsChanged(snapshot) {
  if (!overlayProc && !userClosedOverlay) {
    ensureOverlayRunning({ notify: false });
  }
  pushConfig(false);
  await fetchAndPushLyrics(snapshot);
}

export async function nowPlaying({ track }) {
  if (!overlayProc && !userClosedOverlay) {
    ensureOverlayRunning({ notify: false });
  }
  pushConfig(false);
  if (track) {
    lastTrackKey = trackKeyOf(track);
  }
  await fetchAndPushState();
  await fetchAndPushLyrics();
}

export async function playEnded() {
  if (overlayProc) {
    await fetchAndPushState();
  }
}

export async function testConnection({ settings } = {}) {
  userClosedOverlay = false;
  restartCount = 0;
  const res = ensureOverlayRunning({ notify: false, force: true });
  if (!res.ok) {
    throw new Error(res.error || launchError || "Failed to launch desktop lyrics");
  }
  pushConfig(true, settings || null);
  await fetchAndPushState();
  await fetchAndPushLyrics();
  const tpl = tr("test.running", "桌面歌词运行正常 (PID {pid})");
  return { message: tpl.replace("{pid}", String(res.pid || 0)) };
}

// ── Startup & Background Timers ──

setTimeout(() => {
  const res = ensureOverlayRunning({ notify: true });
  if (res.ok) {
    pushConfig(true);
    fetchAndPushState().catch(() => {});
    fetchAndPushLyrics().catch(() => {});
  }
}, 50);

// Poll settings lightly so changes in Settings -> Plugins take effect immediately without reloading.
setInterval(() => {
  if (overlayProc) {
    pushConfig(false);
  }
}, SETTINGS_POLL_MS);

// Low-frequency drift correction while playing (e.g. after sleep/wake or buffering stalls).
setInterval(() => {
  if (overlayProc && lastPlaying) {
    fetchAndPushState().catch(() => {});
  }
}, DRIFT_SYNC_MS);
