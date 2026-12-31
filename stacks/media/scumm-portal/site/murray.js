// scumm-portal — Murray AI Workbench 1.3 window (Offline / Pre-Flight / Boot / Chat)
(function () {
  "use strict";

  var MONO = 'ui-monospace, Menlo, Monaco, Consolas, "Liberation Mono", monospace';
  var METRICS_POLL_MS = 10000;
  var SKULL_PENS = { K: "#000000", W: "#FFFFFF", O: "#FF8800", B: "#0055AA" };
  var MINI_SKULLS = {
    idle_0: [
      "................", "....KKKKKKKK....", "...KWWWWWWWWK...", "..KWWWWWWWWWWK..",
      "..KWKKWWWWKKWK..", "..KWKBBWWBBKWK..", "..KWKKWWWWKKWK..", "..KWWWWKKWWWWK..",
      "..KWWWKKKKWWWK..", "..KWWWWWWWWWWK..", "...KWWWWWWWWK...", "...KKWWWWWWKK...",
      "....KKKKKKKK....", "................"
    ],
    idle_1: [
      "................", "....KKKKKKKK....", "...KWWWWWWWWK...", "..KWWWWWWWWWWK..",
      "..KWKKWWWWKKWK..", "..KWKKWWWWKKWK..", "..KWKKWWWWKKWK..", "..KWWWWKKWWWWK..",
      "..KWWWKKKKWWWK..", "..KWWWWWWWWWWK..", "...KWWWWWWWWK...", "...KKWWWWWWKK...",
      "....KKKKKKKK....", "................"
    ],
    think_0: [
      ".......O........", "....KKKKKKKK....", "...KWWWWWWWWK...", "..KWWWWWWWWWWK..",
      "..KKBBWWWWKKWK..", "..KKBBWWWWKKWK..", "..KKKKWWWWKKWK..", "..KWWWWKKWWWWK..",
      "..KWWWKKKKWWWK..", "..KWWWWWWWWWWK..", "...KWWWWWWWWK...", "...KKWWWWWWKK...",
      "....KKKKKKKK....", "................"
    ],
    think_1: [
      "........O.......", "....KKKKKKKK....", "...KWWWWWWWWK...", "..KWWWWWWWWWWK..",
      "..KWKKWWWWBBKK..", "..KWKKWWWWBBKK..", "..KWKKWWWWKKKK..", "..KWWWWKKWWWWK..",
      "..KWWWKKKKWWWK..", "..KWWWWWWWWWWK..", "...KWWWWWWWWK...", "...KKWWWWWWKK...",
      "....KKKKKKKK....", "................"
    ],
    write_0: [
      "................", "....KKKKKKKK....", "...KWWWWWWWWK...", "..KWWWWWWWWWWK..",
      "..KWKKWWWWKKWK..", "..KWKOOWWOOKWK..", "..KWKKWWWWKKWK..", "..KWWWWKKWWWWK..",
      "..KWWKWWWWKWWK..", "..KWWKKKKKKWWK..", "...KWWWWWWWWK...", "...KKWWWWWWKK...",
      "....KKKKKKKK....", "................"
    ],
    write_1: [
      "................", "....KKKKKKKK....", "...KWWWWWWWWK...", "..KWWWWWWWWWWK..",
      "..KWKKWWWWKKWK..", "..KWKOOWWOOKWK..", "..KWKKWWWWKKWK..", "..KWWWWKKWWWWK..",
      "..KWKKKKKKKKWK..", "..KWWKWWWWKWWK..", "...KWKKKKKKWK...", "...KKWWWWWWKK...",
      "....KKKKKKKK....", "................"
    ],
    sleep_0: [
      ".............O..", "....KKKKKKKK..O.", "...KWWWWWWWWK...", "..KWWWWWWWWWWK..",
      "..KWWWWWWWWWWK..", "..KWKKKKKKKKWK..", "..KWWWWWWWWWWK..", "..KWWWWKKWWWWK..",
      "..KWWWKKKKWWWK..", "..KWWWWWWWWWWK..", "...KWWWWWWWWK...", "...KKWWWWWWKK...",
      "....KKKKKKKK....", "................"
    ],
    sleep_1: [
      "............O...", "....KKKKKKKK.O..", "...KWWWWWWWWK.O.", "..KWWWWWWWWWWK..",
      "..KWWWWWWWWWWK..", "..KWKKKKKKKKWK..", "..KWWWWWWWWWWK..", "..KWWWWKKWWWWK..",
      "..KWWWKKKKWWWK..", "..KWWWWWWWWWWK..", "...KWWWWWWWWK...", "...KKWWWWWWKK...",
      "....KKKKKKKK....", "................"
    ]
  };
  var SKULL_MOOD_PREFIX = {
    idle: "idle",
    think: "think",
    thinking: "think",
    write: "write",
    writing: "write",
    sleep: "sleep",
    sleeping: "sleep"
  };
  var rec = null;
  var root = null;
  var uiState = "offline";
  var preflight = null;
  var draft = "";
  var notice = "";
  var sessionId = "";
  var completedTurns = 0;
  var lastQuestion = "";
  var transcript = [];
  var selectedProfile = "normal";
  var selectedScopes = [];
  var contextAll = false;
  var noRag = false;
  var contextsOpen = false;
  var deep = false;
  var freshSnapshot = false;
  var persona = "murray";
  var muteQuips = false;
  var resume = "none";
  var pendingCfg = {
    persona: "murray",
    muteQuips: false,
    deep: false,
    resume: "none",
    noRag: false,
    contextAll: false,
    selectedScopes: []
  };
  var streaming = false;
  var savingHandoff = false;
  var savingHandoffInFlight = false;
  var sleeping = false;
  var handoffDraft = "";
  var lastHandoff = null;
  var wakeSnap = null;
  var liveStatus = "";
  var liveQuip = "";
  var busyNote = "";
  var lastOfflineDetail = "502";
  var abortPreflight = null;
  var abortWake = null;
  var abortPoll = null;
  var abortChat = null;
  var abortSleep = null;
  var abortSave = null;
  var abortMetrics = null;
  var pollTimer = 0;
  var copyTimer = 0;
  var chatTimer = 0;
  var chatStartedAt = 0;
  var metricsTimer = 0;
  var metricsInFlight = false;
  var lastMetricsText = "";
  var allowDiagTools = false;
  var diagPanelOpen = false;
  var diagDomain = "summary";
  var diagBusy = false;
  var diagPayload = null;
  var diagCardOpen = true;
  var demonioeh = {
    available: false,
    enabled: false,
    armed: false,
    mode: "off",
    ttl: 0
  };
  var demonioehArmOpen = false;
  var demonioehArmMode = "supervised";
  var demonioehArmTtl = 1800;
  var demonioehTimer = 0;
  var demonioehFetchedSeq = -1;
  var abortDemonioeh = null;
  var abortDiag = null;
  var openSeq = 0;
  var skullMood = "idle";
  var skullFrame = 0;
  var chatPhase = "";
  var streamTokenCount = 0;
  var firstTokenAt = 0;
  var prefillStartedAt = 0;
  var prefillTokens = 0;
  var prefillChunks = 0;
  var chatProgPct = 0;
  var finalTokenCount = 0;
  var dom = emptyDom();

  function emptyDom() {
    return {
      quip: null,
      status: null,
      transcript: null,
      streamWrap: null,
      streamBody: null,
      streamCites: null,
      stopBtn: null,
      sleepBtn: null,
      applyBtn: null,
      ctxToggle: null,
      ctxHost: null,
      handoffSel: null,
      confirmBtn: null,
      textarea: null,
      statusSkull: null,
      chatProg: null,
      chatProgFill: null,
      metrics: null,
      statusBar: null,
      streamTools: null,
      demonioehBanner: null
    };
  }

  function clearDom() {
    dom = emptyDom();
  }

  function el(tag, cls, text) {
    var node = document.createElement(tag);
    if (cls) node.className = cls;
    if (text != null) node.textContent = String(text);
    return node;
  }

  function clearNode(node) {
    while (node && node.firstChild) node.removeChild(node.firstChild);
  }

  function wipeRoot() {
    clearDom();
    if (root) clearNode(root);
  }

  function asciiSlug(raw) {
    var value = String(raw || "").toLowerCase();
    value = value.replace(/[áàäâ]/g, "a").replace(/[éèëê]/g, "e").replace(/[íìïî]/g, "i")
      .replace(/[óòöô]/g, "o").replace(/[úùüû]/g, "u").replace(/ñ/g, "n");
    value = value.replace(/[^a-z0-9]+/g, "-").replace(/-{2,}/g, "-").replace(/^-|-$/g, "");
    if (value.length > 48) value = value.slice(0, 48).replace(/-$/, "");
    return value || "handoff";
  }

  function mmss(sec) {
    sec = Math.max(0, Math.floor(Number(sec) || 0));
    var m = Math.floor(sec / 60);
    var s = sec % 60;
    return (m < 10 ? "0" : "") + m + ":" + (s < 10 ? "0" : "") + s;
  }

  function shortModelTag(profile, model, label) {
    var src = String(label || "") + " " + String(model || "");
    var hit = src.match(/(\d+B(?:-A\d+B)?)/i);
    if (hit) return hit[1];
    return profile === "solo" ? "30B-A3B" : "4B";
  }

  function profileById(id) {
    var list = (preflight && preflight.profiles) || [];
    for (var i = 0; i < list.length; i++) {
      if (list[i] && list[i].id === id) return list[i];
    }
    return null;
  }

  function profileUsable(p) {
    return !!(p && p.enabled && p.ram_ok);
  }

  function fallbackSelectedProfile() {
    if (profileUsable(profileById(selectedProfile))) return;
    var list = (preflight && preflight.profiles) || [];
    for (var i = 0; i < list.length; i++) {
      if (profileUsable(list[i])) {
        selectedProfile = list[i].id;
        return;
      }
    }
  }

  function stagingReady() {
    return uiState === "ready";
  }

  function cfgPersona() { return stagingReady() ? pendingCfg.persona : persona; }
  function cfgMuteQuips() { return stagingReady() ? pendingCfg.muteQuips : muteQuips; }
  function cfgDeep() { return stagingReady() ? pendingCfg.deep : deep; }
  function cfgResume() { return stagingReady() ? pendingCfg.resume : resume; }
  function cfgNoRag() { return stagingReady() ? pendingCfg.noRag : noRag; }
  function cfgContextAll() { return stagingReady() ? pendingCfg.contextAll : contextAll; }
  function cfgScopes() { return stagingReady() ? pendingCfg.selectedScopes : selectedScopes; }

  function sortedScopes(list) {
    return (list || []).slice().sort().join(",");
  }

  function syncPendingFromActive() {
    pendingCfg = {
      persona: persona,
      muteQuips: !!muteQuips,
      deep: !!deep,
      resume: resume || "none",
      noRag: !!noRag,
      contextAll: !!contextAll,
      selectedScopes: selectedScopes.slice()
    };
  }

  function contextStagingDirty() {
    return pendingCfg.noRag !== noRag ||
      pendingCfg.contextAll !== contextAll ||
      sortedScopes(pendingCfg.selectedScopes) !== sortedScopes(selectedScopes);
  }

  function isConfigDirty() {
    return pendingCfg.persona !== persona ||
      !!pendingCfg.muteQuips !== !!muteQuips ||
      !!pendingCfg.deep !== !!deep ||
      (pendingCfg.resume || "none") !== (resume || "none") ||
      contextStagingDirty();
  }

  function activeConfigSummary() {
    var bits = [];
    bits.push(persona === "concise" ? "Concise" : "Murray");
    if (muteQuips) bits.push("Mute");
    if (deep) bits.push("Deep");
    bits.push(resume && resume !== "none" ? ("handoff " + resume) : "handoff none");
    if (noRag) bits.push("Sin KB");
    else if (contextAll) bits.push("all");
    else if (selectedScopes.length) bits.push(selectedScopes.join(","));
    else bits.push("auto");
    return bits.join(" · ");
  }

  function contextsPayload() {
    if (noRag) return ["none"];
    if (contextAll) return ["all"];
    return selectedScopes.slice();
  }

  function contextSummary() {
    var mark = contextsOpen ? "[-]" : "[+]";
    var star = (stagingReady() && contextStagingDirty()) ? "*" : "";
    var rag = cfgNoRag();
    var all = cfgContextAll();
    var scopes = cfgScopes();
    if (rag) return "Contextos: Sin KB (charla libre)" + star + " " + mark;
    if (all) return "Contextos: all" + star + " " + mark;
    if (!scopes.length) return "Contextos: auto" + star + " " + mark;
    return "Contextos: " + scopes.join(", ") + star + " " + mark;
  }

  function newSessionId() {
    return "wb-" + Date.now().toString(36) + "-" + Math.random().toString(36).slice(2, 8);
  }

  function abortOne(ctrl) {
    if (!ctrl) return;
    try { ctrl.abort(); } catch (err) { /* ignore */ }
  }

  function newAbort() {
    return typeof AbortController === "function" ? new AbortController() : null;
  }

  function stopPollTimer() {
    if (pollTimer) {
      clearInterval(pollTimer);
      pollTimer = 0;
    }
  }

  function stopChatTimer() {
    if (chatTimer) {
      clearInterval(chatTimer);
      chatTimer = 0;
    }
    chatStartedAt = 0;
  }

  function stopMetricsPoll() {
    if (metricsTimer) {
      clearInterval(metricsTimer);
      metricsTimer = 0;
    }
    abortOne(abortMetrics);
    abortMetrics = null;
    metricsInFlight = false;
  }

  function chatElapsedLabel() {
    if (!chatStartedAt) return "00:00";
    return mmss((Date.now() - chatStartedAt) / 1000);
  }

  function statusLineText() {
    if (liveStatus) return liveStatus;
    if (uiState === "ready" && !streaming) return "Listo";
    return "";
  }

  function paintMiniSkull(canvas, mood, frame, unit) {
    if (!canvas) return;
    var moodName = String(mood || "idle");
    var prefix = SKULL_MOOD_PREFIX[moodName] || "idle";
    var frameIdx = Number(frame) ? 1 : 0;
    var key = prefix + "_" + frameIdx;
    var rows = MINI_SKULLS[key] || MINI_SKULLS.idle_0;
    canvas.setAttribute("data-mood", moodName);
    canvas.setAttribute("data-frame", String(frameIdx));
    canvas.setAttribute("data-sprite", key);
    var scale = unit || 1;
    var h = rows.length;
    var w = rows[0] ? rows[0].length : 16;
    canvas.width = w * scale;
    canvas.height = h * scale;
    canvas.style.width = (w * scale) + "px";
    canvas.style.height = (h * scale) + "px";
    if (typeof canvas.getContext !== "function") return;
    var ctx = canvas.getContext("2d");
    if (!ctx) return;
    ctx.imageSmoothingEnabled = false;
    ctx.clearRect(0, 0, canvas.width, canvas.height);
    for (var y = 0; y < h; y++) {
      var row = rows[y] || "";
      for (var x = 0; x < w; x++) {
        var pen = SKULL_PENS[row.charAt(x)];
        if (!pen) continue;
        ctx.fillStyle = pen;
        ctx.fillRect(x * scale, y * scale, scale, scale);
      }
    }
  }

  function paintStatusSkull() {
    if (!dom.statusSkull) return;
    paintMiniSkull(dom.statusSkull, skullMood, skullFrame, 2);
  }

  function paintChatProg() {
    if (!dom.chatProg || !dom.chatProgFill) return;
    if (!streaming) {
      dom.chatProg.hidden = true;
      return;
    }
    dom.chatProg.hidden = false;
    var pct = Math.max(0, Math.min(100, Number(chatProgPct) || 0));
    dom.chatProgFill.style.width = pct + "%";
  }

  function paintStreamBody() {
    if (!dom.streamBody) return;
    var asst = currentAssistant();
    if (!asst) return;
    if (streaming && !asst.text) {
      dom.streamBody.textContent = "Pensando...";
      return;
    }
    if (streaming) {
      dom.streamBody.textContent = asst.text + " █";
      return;
    }
    dom.streamBody.textContent = asst.text || "";
  }

  function refreshPrefillProgress() {
    if (chatPhase !== "prefill" || !prefillStartedAt) return;
    var profile = (preflight && preflight.active_profile) || selectedProfile || "normal";
    var rate = profile === "solo" ? 8.0 : 8.5;
    var estSec = Math.max(2, (Number(prefillTokens) || 0) / rate);
    var prefillElapsed = Math.max(0, (Date.now() - prefillStartedAt) / 1000);
    chatProgPct = Math.min(95, Math.max(15, Math.round((prefillElapsed / estSec) * 100)));
  }

  function refreshLiveStatusText() {
    if (!streaming) return;
    var elapsed = chatElapsedLabel();
    if (chatPhase === "writing") {
      var genSec = Math.max(0.25, firstTokenAt ? (Date.now() - firstTokenAt) / 1000 : 0.25);
      var tokRate = (streamTokenCount / genSec).toFixed(1);
      liveStatus = "Escribiendo · " + streamTokenCount + " tok · " + tokRate + " tok/s · " + elapsed;
      chatProgPct = 100;
      return;
    }
    if (chatPhase === "prefill") {
      refreshPrefillProgress();
      if (noRag || prefillChunks === 0) {
        liveStatus = "Evaluando prompt (~" + prefillTokens + " tok, sin KB)... · " + elapsed;
      } else {
        liveStatus = "Evaluando prompt (~" + prefillTokens + " tok, " + prefillChunks + " chunks)... · " + elapsed;
      }
      return;
    }
    if (chatPhase === "retrieving") {
      liveStatus = "Recuperando KB (FTS5+Vec)... · " + elapsed;
      chatProgPct = 18;
      return;
    }
    liveStatus = (noRag ? "Preparando charla libre (sin KB)..." : "Enviando / recuperando KB...") + " · " + elapsed;
    chatProgPct = 10;
  }

  function paintChatLive() {
    if (streaming) refreshLiveStatusText();
    paintStatus();
    paintStatusSkull();
    paintChatProg();
    paintStreamBody();
  }

  function startChatTimer() {
    stopChatTimer();
    chatStartedAt = Date.now();
    paintChatLive();
    chatTimer = setInterval(function () {
      skullFrame = skullFrame ? 0 : 1;
      paintChatLive();
    }, 500);
  }

  function resetChatLive() {
    stopChatTimer();
    streamTokenCount = 0;
    firstTokenAt = 0;
    prefillStartedAt = 0;
    prefillTokens = 0;
    prefillChunks = 0;
    chatProgPct = 0;
    chatPhase = "";
    skullMood = "idle";
    skullFrame = 0;
  }

  function stopDemonioehTimer() {
    if (demonioehTimer) {
      clearInterval(demonioehTimer);
      demonioehTimer = 0;
    }
  }

  function resetOpsState() {
    allowDiagTools = false;
    diagPanelOpen = false;
    diagDomain = "summary";
    diagBusy = false;
    diagPayload = null;
    diagCardOpen = true;
    demonioeh = {
      available: false,
      enabled: false,
      armed: false,
      mode: "off",
      ttl: 0
    };
    demonioehArmOpen = false;
    demonioehArmMode = "supervised";
    demonioehArmTtl = 1800;
    demonioehFetchedSeq = -1;
    stopDemonioehTimer();
    abortOne(abortDemonioeh);
    abortOne(abortDiag);
    abortDemonioeh = null;
    abortDiag = null;
  }

  function ttlLabel(sec) {
    var n = Math.max(0, Number(sec) || 0);
    var m = Math.floor(n / 60);
    var s = n % 60;
    return (m < 10 ? "0" : "") + m + ":" + (s < 10 ? "0" : "") + s;
  }

  function paintDemonioehBanner() {
    if (!dom.demonioehBanner) return;
    var mode = String(demonioeh.mode || "off").toUpperCase();
    dom.demonioehBanner.textContent = "DEMONIOEH: " + mode + " · TTL " + ttlLabel(demonioeh.ttl);
  }

  function startDemonioehTimer() {
    stopDemonioehTimer();
    if (!demonioeh.armed) return;
    demonioehTimer = setInterval(function () {
      if (!demonioeh.armed) {
        stopDemonioehTimer();
        return;
      }
      demonioeh.ttl = Math.max(0, (Number(demonioeh.ttl) || 0) - 1);
      paintDemonioehBanner();
      if (demonioeh.ttl <= 0) {
        demonioeh.armed = false;
        demonioeh.mode = "off";
        stopDemonioehTimer();
        if (uiState === "ready" && !streaming) renderReady();
      }
    }, 1000);
  }

  function applyDemonioehStatus(payload) {
    payload = payload || {};
    demonioeh.available = payload.available !== false && payload.ok !== false;
    if (payload.available === false) demonioeh.available = false;
    demonioeh.enabled = !!payload.enabled;
    demonioeh.armed = !!payload.armed;
    demonioeh.mode = payload.armed ? String(payload.mode || "off") : "off";
    demonioeh.ttl = Number(payload.ttl_remaining_sec || payload.ttl_sec || 0) || 0;
    if (demonioeh.armed) startDemonioehTimer();
    else stopDemonioehTimer();
  }

  function fetchDemonioehStatus() {
    if (uiState !== "ready") return;
    var seq = openSeq;
    abortOne(abortDemonioeh);
    abortDemonioeh = newAbort();
    var ctrl = abortDemonioeh;
    apiJson("/demonioeh/status", {
      signal: ctrl ? ctrl.signal : undefined,
      _ctrl: ctrl
    }).then(function (payload) {
      if (stale(seq) || uiState !== "ready") return;
      applyDemonioehStatus(payload);
      if (!streaming) renderReady();
      else paintDemonioehBanner();
    }, function (err) {
      if (isAbort(err, ctrl) || stale(seq)) return;
      applyDemonioehStatus({ available: false, enabled: false, armed: false, mode: "off" });
      if (!streaming && uiState === "ready") renderReady();
    });
  }

  function clearTimers() {
    stopPollTimer();
    stopChatTimer();
    stopMetricsPoll();
    stopDemonioehTimer();
    if (copyTimer) {
      clearTimeout(copyTimer);
      copyTimer = 0;
    }
  }

  function abortAll() {
    abortOne(abortPreflight);
    abortOne(abortWake);
    abortOne(abortPoll);
    abortOne(abortChat);
    abortOne(abortSleep);
    abortOne(abortSave);
    abortOne(abortMetrics);
    abortOne(abortDemonioeh);
    abortOne(abortDiag);
    abortPreflight = null;
    abortWake = null;
    abortPoll = null;
    abortChat = null;
    abortSleep = null;
    abortSave = null;
    abortMetrics = null;
    abortDemonioeh = null;
    abortDiag = null;
    streaming = false;
    sleeping = false;
    savingHandoffInFlight = false;
    metricsInFlight = false;
    clearTimers();
  }

  function isAbort(err, ctrl) {
    if (err && (err.name === "AbortError" || err.code === 20)) return true;
    if (ctrl && ctrl.signal && ctrl.signal.aborted) return true;
    return false;
  }

  function stale(seq) {
    return seq !== openSeq;
  }

  function contentType(resp) {
    return String((resp && resp.headers && resp.headers.get("content-type")) || "").toLowerCase();
  }

  function readJsonSafe(resp) {
    var ct = contentType(resp);
    if (ct.indexOf("application/json") === -1) {
      return Promise.resolve(null);
    }
    return resp.json().then(function (body) { return body; }, function () { return null; });
  }

  function classifyFailure(resp, body) {
    var status = resp ? resp.status : 0;
    if (!resp || status === 502 || status === 503 || status === 404 || status === 0) {
      return { kind: "offline", status: status || 502, error: "offline" };
    }
    if (status === 409 && body && body.error === "llm_asleep_requires_wake") {
      return { kind: "asleep", status: 409, error: "llm_asleep_requires_wake", body: body };
    }
    if (status === 409 && body && body.error === "busy") {
      return { kind: "busy", status: 409, error: "busy", body: body };
    }
    return {
      kind: "error",
      status: status,
      error: (body && body.error) || ("http_" + status),
      body: body
    };
  }

  function offlineDetailFromFail(fail) {
    if (!fail) return lastOfflineDetail || "502";
    if (fail.error === "network" || fail.status === 0) return "network";
    return String(fail.status || lastOfflineDetail || "502");
  }

  function apiFetch(path, opts) {
    opts = opts || {};
    var headers = {};
    if (opts.method === "POST") headers["Content-Type"] = "application/json";
    return fetch("/api/ask" + path, {
      method: opts.method || "GET",
      headers: headers,
      body: opts.body != null ? JSON.stringify(opts.body) : undefined,
      signal: opts.signal,
      credentials: "same-origin"
    });
  }

  function apiJson(path, opts) {
    return apiFetch(path, opts).then(function (resp) {
      return readJsonSafe(resp).then(function (body) {
        if (!resp.ok || !body) {
          var fail = classifyFailure(resp, body);
          var err = new Error(fail.error);
          err.fail = fail;
          err.status = resp.status;
          throw err;
        }
        return body;
      });
    }, function (err) {
      if (isAbort(err, opts && opts._ctrl)) throw err;
      var wrap = new Error("network");
      wrap.fail = { kind: "offline", status: 0, error: "network" };
      throw wrap;
    });
  }

  function dashNum(value, digits) {
    if (value == null || value === "" || !isFinite(Number(value))) return "--";
    if (digits == null) return String(value);
    return Number(value).toFixed(digits);
  }

  function gibLabel(mib) {
    if (mib == null || !isFinite(Number(mib))) return "--";
    return (Number(mib) / 1024).toFixed(1);
  }

  function formatMetrics(data) {
    data = data || {};
    var cpu = data.cpu || {};
    var ram = data.ram || {};
    var thermal = data.thermal || {};
    var load = data.load || {};
    var cpuPct = cpu.pct == null ? "--" : String(Math.round(Number(cpu.pct)));
    var coresUsed = dashNum(cpu.cores_used, 1);
    var logical = cpu.logical_cpus == null ? "--" : String(cpu.logical_cpus);
    var physical = cpu.physical_cores == null ? "--" : String(cpu.physical_cores);
    var iow = dashNum(cpu.iowait_pct, 1);
    var ramPct = ram.pct == null ? "--" : String(Math.round(Number(ram.pct)));
    var rss = ram.api_rss_mib == null ? "--" : String(ram.api_rss_mib);
    var temp = thermal.cpu_temp_c == null ? "--" : String(Math.round(Number(thermal.cpu_temp_c)));
    return "CPU " + cpuPct + "% (" + coresUsed + "/" + logical + "T·" + physical + "C) | IOw " +
      iow + "% | RAM " + gibLabel(ram.used_mib) + "/" + gibLabel(ram.total_mib) + "G (" +
      ramPct + "%·API " + rss + "M) | Temp " + temp + "°C | Load " +
      dashNum(load.m1, 2) + "/" + dashNum(load.m5, 2) + "/" + dashNum(load.m15, 2);
  }

  function paintMetrics() {
    if (!dom.metrics) return;
    dom.metrics.textContent = lastMetricsText || formatMetrics(null);
  }

  function appendMetricsBar() {
    var bar = el("div", "murray-metrics", lastMetricsText || formatMetrics(null));
    root.appendChild(bar);
    dom.metrics = bar;
  }

  function handleIdleAsleep() {
    stopMetricsPoll();
    abortOne(abortMetrics);
    abortMetrics = null;
    if (preflight) {
      preflight.llm_state = "asleep";
      preflight.active_profile = "stopped";
      preflight.active_model = "";
    }
    notice = "Murray se durmio por inactividad (0 MB)";
    resetOpsState();
    fallbackSelectedProfile();
    renderPreflight();
  }

  function wakeErrorStopsMetrics() {
    return uiState === "loading" && wakeSnap && wakeSnap.state === "error";
  }

  function fetchMetrics(seq) {
    if (metricsInFlight) return;
    if (stale(seq) || (uiState !== "loading" && uiState !== "ready") || wakeErrorStopsMetrics()) return;
    metricsInFlight = true;
    abortOne(abortMetrics);
    abortMetrics = newAbort();
    var ctrl = abortMetrics;
    apiJson("/metrics", {
      signal: ctrl ? ctrl.signal : undefined,
      _ctrl: ctrl
    }).then(function (data) {
      metricsInFlight = false;
      if (stale(seq) || (uiState !== "loading" && uiState !== "ready") || wakeErrorStopsMetrics()) return;
      lastMetricsText = formatMetrics(data);
      paintMetrics();
      if (data && data.llm_state === "asleep" && uiState === "ready" && !streaming && !sleeping) {
        handleIdleAsleep();
      }
    }, function (err) {
      metricsInFlight = false;
      if (isAbort(err, ctrl) || stale(seq)) return;
      var fail = err.fail || {};
      if (fail.kind === "offline" && uiState === "ready" && !streaming) {
        stopMetricsPoll();
        renderOffline(offlineDetailFromFail(fail));
      }
    });
  }

  function startMetricsPoll() {
    if (uiState !== "loading" && uiState !== "ready") return;
    if (wakeErrorStopsMetrics()) return;
    if (metricsTimer) return;
    var seq = openSeq;
    fetchMetrics(seq);
    metricsTimer = setInterval(function () {
      if (stale(seq) || (uiState !== "loading" && uiState !== "ready") || wakeErrorStopsMetrics()) {
        stopMetricsPoll();
        return;
      }
      fetchMetrics(seq);
    }, METRICS_POLL_MS);
  }

  function createSseParser(onEvent) {
    var buf = "";
    function parseFrame(frame) {
      var event = "message";
      var data = [];
      var lines = String(frame || "").replace(/\r\n/g, "\n").replace(/\r/g, "\n").split("\n");
      for (var i = 0; i < lines.length; i++) {
        var line = lines[i];
        if (!line || line.charAt(0) === ":") continue;
        if (line.indexOf("event:") === 0) event = line.slice(6).trim();
        else if (line.indexOf("data:") === 0) data.push(line.slice(5).replace(/^ /, ""));
      }
      if (!data.length) return;
      var raw = data.join("\n");
      var payload = null;
      try { payload = JSON.parse(raw); } catch (err) { payload = { raw: raw }; }
      onEvent(event, payload);
    }
    return {
      push: function (chunk) {
        buf += String(chunk || "").replace(/\r\n/g, "\n").replace(/\r/g, "\n");
        var idx;
        while ((idx = buf.indexOf("\n\n")) !== -1) {
          parseFrame(buf.slice(0, idx));
          buf = buf.slice(idx + 2);
        }
      },
      flush: function () {
        if (buf.replace(/\s+/g, "")) parseFrame(buf);
        buf = "";
      }
    };
  }

  function readSseStream(resp, parser) {
    if (!resp.body || !resp.body.getReader) {
      return resp.text().then(function (text) {
        parser.push(text);
        parser.flush();
      });
    }
    var reader = resp.body.getReader();
    var dec = new TextDecoder("utf-8");
    function pump() {
      return reader.read().then(function (result) {
        if (result.done) {
          parser.flush();
          return;
        }
        parser.push(dec.decode(result.value, { stream: true }));
        return pump();
      });
    }
    return pump();
  }

  function splitFences(text) {
    var src = String(text || "").replace(/\r\n/g, "\n").replace(/\r/g, "\n");
    var parts = [];
    var re = /```([^\n`]*)\n([\s\S]*?)```/g;
    var last = 0;
    var m;
    while ((m = re.exec(src))) {
      if (m.index > last) parts.push({ type: "text", text: src.slice(last, m.index) });
      parts.push({ type: "code", lang: String(m[1] || "").trim(), text: m[2] });
      last = m.index + m[0].length;
    }
    if (last < src.length) parts.push({ type: "text", text: src.slice(last) });
    if (!parts.length) parts.push({ type: "text", text: src });
    return parts;
  }

  function copyText(value) {
    var text = String(value || "");
    if (navigator.clipboard && navigator.clipboard.writeText) {
      return navigator.clipboard.writeText(text);
    }
    return new Promise(function (resolve, reject) {
      var ta = document.createElement("textarea");
      ta.value = text;
      ta.setAttribute("readonly", "readonly");
      ta.style.position = "fixed";
      ta.style.left = "-9999px";
      document.body.appendChild(ta);
      ta.select();
      try {
        if (document.execCommand("copy")) resolve();
        else reject(new Error("copy_failed"));
      } catch (err) {
        reject(err);
      }
      document.body.removeChild(ta);
    });
  }

  function downloadText(filename, text) {
    var blob = new Blob([String(text || "")], { type: "text/markdown;charset=utf-8" });
    var url = URL.createObjectURL(blob);
    var a = document.createElement("a");
    a.href = url;
    a.download = filename || "handoff.md";
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
    URL.revokeObjectURL(url);
  }

  function btn(label, cls, onClick) {
    var b = el("button", "murray-btn" + (cls ? " " + cls : ""), label);
    b.type = "button";
    if (onClick) b.addEventListener("click", onClick);
    return b;
  }

  function sleepButton() {
    var b = btn("", "", onSleepClick);
    var canvas = document.createElement("canvas");
    canvas.className = "murray-mini-skull";
    paintMiniSkull(canvas, "sleeping", 0, 1);
    b.appendChild(canvas);
    b.appendChild(document.createTextNode("Sleep"));
    return b;
  }

  function checkLabel(text, checked, onChange, disabled) {
    var lab = el("label");
    var inp = document.createElement("input");
    inp.type = "checkbox";
    inp.checked = !!checked;
    inp.disabled = !!disabled;
    inp.addEventListener("change", function () { onChange(inp.checked); });
    lab.appendChild(inp);
    lab.appendChild(document.createTextNode(text));
    return lab;
  }

  function radioLabel(name, value, text, checked, disabled, onChange) {
    var lab = el("label");
    var inp = document.createElement("input");
    inp.type = "radio";
    inp.name = name;
    inp.value = value;
    inp.checked = !!checked;
    inp.disabled = !!disabled;
    inp.addEventListener("change", function () {
      if (inp.checked) onChange(value);
    });
    lab.appendChild(inp);
    lab.appendChild(document.createTextNode(text));
    return lab;
  }

  function mount(nextRec) {
    rec = nextRec || rec;
    if (!rec || !rec.view) return;
    rec.view.style.display = "flex";
    rec.view.style.flexDirection = "column";
    if (rec.layer) rec.layer.hidden = true;
    root = rec.view.querySelector(".murray-root");
    if (!root) {
      root = el("div", "murray-root");
      root.style.fontFamily = MONO;
      rec.view.appendChild(root);
    }
  }

  function setBanner(text) {
    var node = root && root.querySelector(".murray-banner");
    if (node) node.textContent = text;
  }

  function renderOffline(detail) {
    lastOfflineDetail = String(detail || lastOfflineDetail || "502");
    uiState = "offline";
    stopMetricsPoll();
    wipeRoot();
    root.appendChild(el("div", "murray-banner", "MURRAY API OFFLINE (" + lastOfflineDetail + ")"));
    root.appendChild(el("div", "murray-hint", "API socket down or unreachable. Check: systemctl status murray-ask-api.socket"));
    root.appendChild(el("div", "murray-hint", "Redeploy hint: sudo bash modules/07-local-ai.sh"));
    var row = el("div", "murray-actions");
    row.appendChild(btn("Reintentar", "accent", function () { loadPreflight(); }));
    root.appendChild(row);
  }

  function disabledReason(p) {
    if (!p) return "";
    if (!p.enabled) return "disabled: LLM_SOLO_KEEP_PORTAL=0";
    if (!p.ram_ok) return "disabled: RAM insuficiente (need " + p.mem_min_mib + " MiB)";
    return "";
  }

  function fillHandoffSelect(sel) {
    clearNode(sel);
    var current = cfgResume();
    function add(value, label) {
      var opt = document.createElement("option");
      opt.value = value;
      opt.textContent = label;
      if (current === value) opt.selected = true;
      sel.appendChild(opt);
    }
    add("none", "Clean (none)");
    var items = (preflight && preflight.handoffs && preflight.handoffs.items) || [];
    var count = (preflight && preflight.handoffs && preflight.handoffs.count) || items.length || 0;
    if (items.length) {
      add("short", "last-used: Short");
      add("full", "last-used: Full");
      items.forEach(function (item) {
        var ver = item.version || "";
        add(ver + ":short", ver + " Short");
        add(ver + ":full", ver + " Full");
      });
    }
    sel.title = "Handoffs (" + count + ")";
  }

  function renderHandoffSelect(disabled) {
    var wrap = el("label");
    var items = (preflight && preflight.handoffs && preflight.handoffs.items) || [];
    var count = (preflight && preflight.handoffs && preflight.handoffs.count) || items.length || 0;
    wrap.appendChild(document.createTextNode("Handoffs (" + count + ")"));
    var sel = document.createElement("select");
    fillHandoffSelect(sel);
    sel.disabled = !!disabled;
    sel.addEventListener("change", function () {
      if (stagingReady()) {
        pendingCfg.resume = sel.value || "none";
        paintApplyBtn();
      } else {
        resume = sel.value || "none";
      }
    });
    wrap.appendChild(sel);
    if (uiState === "ready" || streaming) dom.handoffSel = sel;
    return wrap;
  }

  function paintApplyBtn() {
    if (!dom.applyBtn) return;
    var dirty = isConfigDirty() && !streaming;
    dom.applyBtn.disabled = !dirty;
    dom.applyBtn.className = dirty ? "murray-btn accent" : "murray-btn";
  }

  function paintContextToggle() {
    if (dom.ctxToggle) dom.ctxToggle.textContent = contextSummary();
  }

  function applyPendingConfig() {
    if (streaming || !isConfigDirty()) return;
    persona = pendingCfg.persona === "concise" ? "concise" : "murray";
    muteQuips = !!pendingCfg.muteQuips;
    deep = !!pendingCfg.deep;
    resume = pendingCfg.resume || "none";
    noRag = !!pendingCfg.noRag;
    contextAll = !!pendingCfg.contextAll;
    selectedScopes = pendingCfg.selectedScopes.slice();
    contextsOpen = false;
    syncPendingFromActive();
    liveStatus = "Config aplicada: " + activeConfigSummary();
    renderReady();
  }

  function renderContextChecks(host, live, locked) {
    clearNode(host);
    host.appendChild(checkLabel("Sin KB (charla libre)", cfgNoRag(), function (on) {
      if (locked) return;
      if (stagingReady()) {
        pendingCfg.noRag = !!on;
        if (pendingCfg.noRag) {
          pendingCfg.contextAll = false;
          pendingCfg.selectedScopes = [];
        }
      } else {
        noRag = !!on;
        if (noRag) {
          contextAll = false;
          selectedScopes = [];
        }
      }
      renderContextChecks(host, live, locked);
      paintContextToggle();
      paintApplyBtn();
    }, !!locked));
    host.appendChild(checkLabel("all", cfgContextAll(), function (on) {
      if (locked) return;
      if (stagingReady()) {
        pendingCfg.contextAll = on;
        if (on) {
          pendingCfg.noRag = false;
          pendingCfg.selectedScopes = [];
        }
      } else {
        contextAll = on;
        if (on) {
          noRag = false;
          selectedScopes = [];
        }
      }
      renderContextChecks(host, live, locked);
      paintContextToggle();
      paintApplyBtn();
    }, !!locked || cfgNoRag()));
    var scopes = (preflight && preflight.scopes) || [];
    scopes.forEach(function (row) {
      var scope = row.scope;
      var checked = !cfgNoRag() && !cfgContextAll() && cfgScopes().indexOf(scope) !== -1;
      var lab = checkLabel(scope + " (" + (row.chunks || 0) + ")", checked, function (on) {
        if (locked) return;
        if (stagingReady()) {
          pendingCfg.noRag = false;
          pendingCfg.contextAll = false;
          var idx = pendingCfg.selectedScopes.indexOf(scope);
          if (on && idx === -1) pendingCfg.selectedScopes.push(scope);
          if (!on && idx !== -1) pendingCfg.selectedScopes.splice(idx, 1);
        } else {
          noRag = false;
          contextAll = false;
          var j = selectedScopes.indexOf(scope);
          if (on && j === -1) selectedScopes.push(scope);
          if (!on && j !== -1) selectedScopes.splice(j, 1);
        }
        renderContextChecks(host, live, locked);
        paintContextToggle();
        paintApplyBtn();
      }, cfgContextAll() || cfgNoRag() || !!locked);
      lab.title = scope + ": " + (row.chunks || 0) + " chunks";
      host.appendChild(lab);
    });
  }

  function insertContextsHost() {
    if (!root || !contextsOpen) return;
    var existing = root.querySelector(".murray-contexts");
    if (existing) {
      dom.ctxHost = existing;
      renderContextChecks(existing, true, streaming);
      return;
    }
    var ctx = el("div", "murray-contexts");
    renderContextChecks(ctx, true, streaming);
    var bar = root.querySelector(".murray-ctxbar");
    if (bar && bar.nextSibling) root.insertBefore(ctx, bar.nextSibling);
    else if (bar) root.appendChild(ctx);
    else root.appendChild(ctx);
    dom.ctxHost = ctx;
  }

  function toggleContextsOpen() {
    contextsOpen = !contextsOpen;
    paintContextToggle();
    if (!root || uiState !== "ready") return;
    if (!streaming) {
      renderReady();
      return;
    }
    var existing = root.querySelector(".murray-contexts");
    if (contextsOpen) insertContextsHost();
    else if (existing && existing.parentNode) {
      existing.parentNode.removeChild(existing);
      dom.ctxHost = null;
    }
  }

  function renderPreflight() {
    uiState = "preflight";
    stopMetricsPoll();
    fallbackSelectedProfile();
    wipeRoot();
    var mem = preflight && typeof preflight.mem_available_mib === "number" ? preflight.mem_available_mib : 0;
    var bannerRow = el("div", "murray-banner-row");
    var sleepSkull = document.createElement("canvas");
    sleepSkull.className = "murray-mini-skull";
    paintMiniSkull(sleepSkull, "sleeping", 0, 1);
    bannerRow.appendChild(sleepSkull);
    bannerRow.appendChild(el("div", "murray-banner", "STATUS: APAGADO (0 MB)"));
    root.appendChild(bannerRow);
    root.appendChild(el("div", "murray-status", "RAM disponible: " + mem + " MiB"));
    if (notice) root.appendChild(el("div", "murray-error", notice));
    if (busyNote) root.appendChild(el("div", "murray-hint", busyNote));

    var scroll = el("div", "murray-scroll");
    var profiles = (preflight && preflight.profiles) || [];
    profiles.forEach(function (p) {
      var box = el("div", "murray-profile" + ((!p.enabled || !p.ram_ok) ? " is-disabled" : ""));
      var disabled = !p.enabled || !p.ram_ok;
      var line = (p.label || p.id) + " — " + (p.model || "") + " — " + (p.mem_limit || "") +
        " — ~" + (p.est_total_sec || 0) + "s";
      if (p.pauses_media) line += " — pausa media";
      box.appendChild(radioLabel("murray-profile", p.id, line, selectedProfile === p.id, disabled, function (id) {
        selectedProfile = id;
      }));
      var reason = disabledReason(p);
      if (reason) box.appendChild(el("div", "murray-hint", reason));
      scroll.appendChild(box);
    });

    scroll.appendChild(el("div", "murray-status", "Contextos"));
    var ctx = el("div", "murray-contexts");
    renderContextChecks(ctx, false, false);
    scroll.appendChild(ctx);

    var opts = el("div", "murray-opts");
    opts.appendChild(checkLabel("Deep (2000 tok)", deep, function (on) { deep = on; }));
    opts.appendChild(checkLabel("Snapshot fresco", freshSnapshot, function (on) { freshSnapshot = on; }));
    opts.appendChild(radioLabel("murray-persona", "murray", "Murray", persona === "murray", false, function () { persona = "murray"; }));
    opts.appendChild(radioLabel("murray-persona", "concise", "Concise", persona === "concise", false, function () { persona = "concise"; }));
    opts.appendChild(checkLabel("Mute Quips", muteQuips, function (on) { muteQuips = on; }));
    opts.appendChild(renderHandoffSelect(false));
    scroll.appendChild(opts);
    root.appendChild(scroll);

    var actions = el("div", "murray-actions");
    actions.appendChild(btn("Levantar Murray", "accent", onWakeClick));
    actions.appendChild(btn("Cancelar", "", function () {
      if (window.SCUMM.wm && window.SCUMM.wm.closeWindow) window.SCUMM.wm.closeWindow("murray");
    }));
    root.appendChild(actions);
  }

  function progressPct(snap) {
    if (!snap) return 0;
    if (snap.state === "ready") return 100;
    var total = Number(snap.total_tasks) || 0;
    var done = Number(snap.completed_tasks) || 0;
    var elapsed = Number(snap.elapsed_sec) || 0;
    var est = Number(snap.est_total_sec) || 0;
    var taskPct = total > 0 ? (done / total) * 100 : 0;
    var timePct = est > 0 ? (elapsed / est) * 100 : 0;
    var pct = Math.max(taskPct, timePct);
    if (pct > 95) pct = 95;
    if (pct < 0) pct = 0;
    return pct;
  }

  function taskMark(status) {
    if (status === "done") return "[OK]";
    if (status === "running") return "[>>]";
    if (status === "error") return "[!!]";
    return "[  ]";
  }

  function renderLoading() {
    uiState = "loading";
    var snap = wakeSnap || {};
    var profile = snap.profile || selectedProfile;
    var model = snap.model || ((profileById(profile) || {}).model) || "";
    var tag = shortModelTag(profile, model, (profileById(profile) || {}).label);
    wipeRoot();
    root.appendChild(el("div", "murray-banner", "LEVANTANDO: " + profile + " (" + tag + ")"));
    if (model) root.appendChild(el("div", "murray-status", model));
    var bar = el("div", "murray-progress");
    var fill = document.createElement("i");
    fill.style.width = progressPct(snap) + "%";
    bar.appendChild(fill);
    root.appendChild(bar);

    var total = Number(snap.total_tasks) || 0;
    var done = Number(snap.completed_tasks) || 0;
    var remain = Number(snap.remaining_tasks);
    if (!isFinite(remain)) remain = Math.max(0, total - done);
    var k = Math.min(total || 0, done + (snap.state === "ready" ? 0 : 1));
    var counters = "Tarea " + k + " de " + total + " · Quedan " + remain + " tareas · Transcurrido " +
      mmss(snap.elapsed_sec);
    if (snap.state === "ready") counters += " · Restante aprox: ~00:00";
    else if (snap.overtime) counters += " · Tardando más de lo estimado (+" + Math.max(0, (Number(snap.elapsed_sec) || 0) - (Number(snap.est_total_sec) || 0)) + "s)...";
    else counters += " · Restante aprox: ~" + mmss(snap.est_remaining_sec);
    root.appendChild(el("div", "murray-status", counters));

    var list = el("ul", "murray-tasks");
    (snap.tasks || []).forEach(function (task) {
      list.appendChild(el("li", "", taskMark(task.status) + " " + (task.label || task.id || "")));
    });
    root.appendChild(list);

    if (snap.quip && !muteQuips && persona !== "concise") {
      root.appendChild(el("div", "murray-quip", snap.quip));
    }
    appendMetricsBar();
    if (snap.state === "error") {
      root.appendChild(el("div", "murray-error", snap.error || "Wake error"));
      root.appendChild(btn("Volver a Pre-Flight", "", function () {
        notice = "";
        loadPreflight();
      }));
      stopMetricsPoll();
      return;
    }
    startMetricsPoll();
  }

  function renderAnswerBody(host, text) {
    clearNode(host);
    splitFences(text).forEach(function (part) {
      if (part.type === "code") {
        var box = el("div", "murray-code");
        var head = el("div", "murray-code-head");
        head.appendChild(el("span", "murray-code-lang", part.lang || "code"));
        var copy = btn("Copy", "", function () {
          copyText(part.text).then(function () {
            copy.textContent = "Copied";
            if (copyTimer) clearTimeout(copyTimer);
            copyTimer = setTimeout(function () { copy.textContent = "Copy"; copyTimer = 0; }, 900);
          }, function () {
            copy.textContent = "Copy failed";
          });
        });
        head.appendChild(copy);
        var pre = document.createElement("pre");
        var code = document.createElement("code");
        code.textContent = part.text;
        pre.appendChild(code);
        box.appendChild(head);
        box.appendChild(pre);
        host.appendChild(box);
      } else if (part.text) {
        var span = el("div", "murray-msg-body", part.text);
        host.appendChild(span);
      }
    });
  }

  function toolResultPayload(card) {
    if (card && card.payload && typeof card.payload === "object") return card.payload;
    return card || {};
  }

  function fillTools(host, msg) {
    if (!host) return;
    clearNode(host);
    var tools = (msg && msg.tools) || [];
    tools.forEach(function (card, idx) {
      var kind = String((card && card.kind) || "");
      var box = el("div", "murray-tool");
      if (kind === "diag") {
        var domain = String((card && card.domain) || "summary");
        var head = btn("DIAG [" + domain + "] " + (card.open === false ? "[+]" : "[-]"), "", function () {
          card.open = card.open === false;
          fillTools(host, msg);
        });
        box.appendChild(head);
        if (card.open !== false) {
          var pre = document.createElement("pre");
          var code = document.createElement("code");
          var payload = card.payload != null ? card.payload : card;
          code.textContent = typeof payload === "string" ? payload : JSON.stringify(payload, null, 2);
          pre.appendChild(code);
          box.appendChild(pre);
        }
      } else if (kind === "python_proposal") {
        box.appendChild(el(
          "div",
          "murray-tool-title",
          "PYTHON PROPOSAL [" + String(card.slug || "script") + "] · risk=" + String(card.risk || "")
        ));
        if (card.summary) box.appendChild(el("div", "murray-status", String(card.summary)));
        if (card.breaker_hits && card.breaker_hits.length) {
          box.appendChild(el("div", "murray-error", "breaker_hits: " + card.breaker_hits.join(", ")));
        }
        var codeWrap = document.createElement("pre");
        var codeNode = document.createElement("code");
        codeNode.textContent = String(card.code || "");
        codeWrap.appendChild(codeNode);
        box.appendChild(codeWrap);
        if (card.status === "pending_approval" && !card.resolved && !card.busy) {
          box.appendChild(btn("Aprobar y Ejecutar", "accent", function () {
            approveProposal(msg, idx);
          }));
          box.appendChild(btn("Rechazar", "", function () {
            rejectProposal(msg, idx);
          }));
        }
        if (card.result) {
          if (card.status === "rejected") {
            box.appendChild(el("div", "murray-tool-title", "RECHAZADO"));
          } else {
            var approvedExit = card.result.exit_code;
            box.appendChild(el(
              "div",
              "murray-tool-title",
              "exit=" + (approvedExit == null ? "?" : String(approvedExit))
            ));
          }
          appendPythonResult(box, card.result, card.backup_targets);
        }
      } else if (kind === "python_exec" || kind === "python_result") {
        var result = toolResultPayload(card);
        var slug = String(card.slug || result.slug || "script");
        var exitCode = result.exit_code;
        box.appendChild(el(
          "div",
          "murray-tool-title",
          "PYTHON RUN [" + slug + "] · exit=" + (exitCode == null ? "?" : String(exitCode))
        ));
        appendPythonResult(box, result, card.backup_targets || result.backup_targets);
      }
      host.appendChild(box);
    });
  }

  function appendPythonResult(box, result, backupTargets) {
    result = result || {};
    if (result.error) box.appendChild(el("div", "murray-error", String(result.error)));
    if (result.detail) box.appendChild(el("div", "murray-hint", String(result.detail)));
    var stdout = result.stdout == null ? "" : String(result.stdout);
    var stderr = result.stderr == null ? "" : String(result.stderr);
    if (stdout) {
      var outPre = document.createElement("pre");
      var outCode = document.createElement("code");
      outCode.textContent = stdout;
      outPre.appendChild(outCode);
      box.appendChild(el("div", "murray-status", "stdout"));
      box.appendChild(outPre);
    }
    if (stderr) {
      var errPre = document.createElement("pre");
      var errCode = document.createElement("code");
      errCode.textContent = stderr;
      errPre.appendChild(errCode);
      box.appendChild(el("div", "murray-status", "stderr"));
      box.appendChild(errPre);
    }
    var targets = backupTargets || result.backup_targets || [];
    if (result.run_id && targets && targets.length) {
      box.appendChild(btn("Rollback", "", function () {
        rollbackRun(String(result.run_id));
      }));
    }
  }

  function paintTools(asst) {
    if (!dom.streamTools || !asst) return;
    fillTools(dom.streamTools, asst);
  }

  function approveProposal(msg, idx) {
    var card = msg && msg.tools && msg.tools[idx];
    if (!card || !card.proposal_id || card.busy || card.resolved) return;
    card.busy = true;
    var seq = openSeq;
    apiJson("/demonioeh/approve", {
      method: "POST",
      body: { proposal_id: card.proposal_id }
    }).then(function (payload) {
      if (stale(seq)) return;
      card.busy = false;
      card.resolved = true;
      card.status = "executed";
      card.result = payload;
      if (uiState === "ready") renderReady();
    }, function (err) {
      if (stale(seq)) return;
      card.busy = false;
      notice = (err.fail && err.fail.error) || "Approve failed";
      if (uiState === "ready") renderReady();
    });
  }

  function rejectProposal(msg, idx) {
    var card = msg && msg.tools && msg.tools[idx];
    if (!card || !card.proposal_id || card.busy || card.resolved) return;
    card.busy = true;
    var seq = openSeq;
    apiJson("/demonioeh/reject", {
      method: "POST",
      body: { proposal_id: card.proposal_id, reason: "ui-rejected" }
    }).then(function (payload) {
      if (stale(seq)) return;
      card.busy = false;
      card.resolved = true;
      card.status = "rejected";
      card.result = payload;
      if (uiState === "ready") renderReady();
    }, function (err) {
      if (stale(seq)) return;
      card.busy = false;
      notice = (err.fail && err.fail.error) || "Reject failed";
      if (uiState === "ready") renderReady();
    });
  }

  function rollbackRun(runId) {
    var seq = openSeq;
    apiJson("/demonioeh/rollback", {
      method: "POST",
      body: { run_id: runId }
    }).then(function () {
      if (stale(seq)) return;
      notice = "";
      busyNote = "Rollback OK";
      if (uiState === "ready") renderReady();
    }, function (err) {
      if (stale(seq)) return;
      notice = (err.fail && err.fail.error) || "Rollback failed";
      if (uiState === "ready") renderReady();
    });
  }

  function renderTranscript(host) {
    clearNode(host);
    transcript.forEach(function (msg) {
      var wrap = el("div", "murray-msg " + msg.role);
      wrap.appendChild(el("div", "murray-msg-role", msg.role === "user" ? "Tu" : "Murray"));
      var toolsHost = el("div", "murray-tools");
      if (msg.role === "assistant") fillTools(toolsHost, msg);
      wrap.appendChild(toolsHost);
      var body = el("div", "murray-msg-body");
      if (msg.role === "assistant" && !msg.streaming) renderAnswerBody(body, msg.text);
      else if (msg.role === "assistant" && msg.streaming && !msg.text) body.textContent = "Pensando...";
      else if (msg.role === "assistant" && msg.streaming) body.textContent = (msg.text || "") + " █";
      else body.textContent = msg.text || "";
      wrap.appendChild(body);
      var cites = el("div", "murray-cites");
      if (msg.role === "assistant") fillCites(cites, msg);
      wrap.appendChild(cites);
      host.appendChild(wrap);
      if (msg.role === "assistant" && msg.streaming) {
        dom.streamWrap = wrap;
        dom.streamBody = body;
        dom.streamCites = cites;
        dom.streamTools = toolsHost;
      }
    });
    host.scrollTop = host.scrollHeight;
  }

  function currentAssistant() {
    for (var i = transcript.length - 1; i >= 0; i--) {
      if (transcript[i].role === "assistant") return transcript[i];
    }
    return null;
  }

  function popEmptyTurn() {
    var asst = currentAssistant();
    var hasTools = !!(asst && asst.tools && asst.tools.length);
    if (asst && !asst.text && !hasTools) transcript.pop();
    if (transcript.length && transcript[transcript.length - 1].role === "user") transcript.pop();
  }

  function nearBottom(log) {
    if (!log) return true;
    var sh = Number(log.scrollHeight);
    var st = Number(log.scrollTop);
    var ch = Number(log.clientHeight);
    if (!isFinite(sh) || !isFinite(st) || !isFinite(ch)) return true;
    return (sh - st - ch) <= 28;
  }

  function pinIfSticky(stick) {
    if (stick && dom.transcript) dom.transcript.scrollTop = dom.transcript.scrollHeight;
  }

  function paintQuip() {
    if (!dom.quip) return;
    var text = liveQuip || "";
    dom.quip.textContent = text;
    if (text) dom.quip.hidden = false;
    else dom.quip.hidden = true;
  }

  function paintStatus() {
    if (!dom.status) return;
    var text = statusLineText();
    dom.status.textContent = text;
    if (text) dom.status.hidden = false;
    else dom.status.hidden = true;
  }

  function citesAreOpen(msg) {
    var n = (msg && msg.citations && msg.citations.length) || 0;
    if (!msg || n <= 0) return false;
    if (msg.citesOpen === true) return true;
    if (msg.citesOpen === false) return false;
    return n <= 3;
  }

  function fillCites(host, msg) {
    if (!host) return;
    clearNode(host);
    var citations = (msg && msg.citations) || [];
    if (!citations.length) return;
    var open = citesAreOpen(msg);
    if (citations.length > 3) {
      host.appendChild(btn("Fuentes (" + citations.length + ") " + (open ? "[-]" : "[+]"), "", function () {
        msg.citesOpen = !citesAreOpen(msg);
        fillCites(host, msg);
      }));
    }
    if (!open) return;
    citations.forEach(function (c) {
      host.appendChild(el("div", "murray-cite", c.citation || ""));
    });
  }

  function paintCites(asst) {
    if (!dom.streamCites || !asst) return;
    fillCites(dom.streamCites, asst);
  }

  function diagSummaryLine(payload, domain) {
    var line = "ok=" + (payload.ok === true) + " · domain=" + domain;
    if (payload.error) return line + " · error=" + String(payload.error);
    return line + " · issues=" + (Array.isArray(payload.issues) ? payload.issues.length : 0);
  }

  function renderReady() {
    uiState = "ready";
    wipeRoot();
    var profile = (preflight && preflight.active_profile) || selectedProfile || "normal";
    var model = (preflight && preflight.active_model) || ((profileById(profile) || {}).model) || "";
    var tag = shortModelTag(profile, model, (profileById(profile) || {}).label);
    var bar = el("div", "murray-toolbar");
    bar.appendChild(el("div", "murray-banner", "READY: " + profile + " (" + tag + ")"));
    var sleepBtn = sleepButton();
    sleepBtn.disabled = !!sleeping;
    bar.appendChild(sleepBtn);
    dom.sleepBtn = sleepBtn;
    bar.appendChild(radioLabel("murray-persona-ready", "murray", "Murray", cfgPersona() === "murray", streaming, function () {
      pendingCfg.persona = "murray";
      paintApplyBtn();
    }));
    bar.appendChild(radioLabel("murray-persona-ready", "concise", "Concise", cfgPersona() === "concise", streaming, function () {
      pendingCfg.persona = "concise";
      paintApplyBtn();
    }));
    bar.appendChild(checkLabel("Mute Quips", cfgMuteQuips(), function (on) {
      pendingCfg.muteQuips = on;
      paintApplyBtn();
    }, streaming));
    bar.appendChild(checkLabel("Deep", cfgDeep(), function (on) {
      pendingCfg.deep = on;
      paintApplyBtn();
    }, streaming));
    bar.appendChild(renderHandoffSelect(streaming));
    var applyBtn = btn("Aplicar", isConfigDirty() && !streaming ? "accent" : "", applyPendingConfig);
    applyBtn.disabled = !isConfigDirty() || streaming;
    bar.appendChild(applyBtn);
    dom.applyBtn = applyBtn;
    var saveBtn = btn("Save Handoff", "", beginSaveHandoff);
    saveBtn.disabled = completedTurns < 1 || streaming || savingHandoff || savingHandoffInFlight;
    bar.appendChild(saveBtn);
    root.appendChild(bar);

    var ops = el("div", "murray-opsbar");
    ops.appendChild(btn("[Diag]", diagPanelOpen ? "accent" : "", function () {
      diagPanelOpen = !diagPanelOpen;
      renderReady();
    }));
    if (!demonioeh.available || !demonioeh.enabled) {
      var offBtn = btn("Demonioeh: OFF (disabled)", "", function () {});
      offBtn.disabled = true;
      ops.appendChild(offBtn);
    } else if (!demonioeh.armed) {
      ops.appendChild(btn("[Demonioeh: OFF]", "", function () {
        demonioehArmOpen = true;
        renderReady();
      }));
    }
    ops.appendChild(checkLabel("Auto-diag en chat", allowDiagTools, function (on) {
      allowDiagTools = !!on;
    }, streaming));
    root.appendChild(ops);

    if (diagPanelOpen) {
      var diagPanel = el("div", "murray-diag-panel");
      var diagHead = el("div", "murray-diag-head");
      diagPanel.appendChild(diagHead);
      var sel = document.createElement("select");
      ["summary", "os", "net", "storage", "docker", "arr", "media", "portal"].forEach(function (domain) {
        var opt = document.createElement("option");
        opt.value = domain;
        opt.textContent = domain;
        if (domain === diagDomain) opt.selected = true;
        sel.appendChild(opt);
      });
      sel.addEventListener("change", function () { diagDomain = sel.value; });
      diagHead.appendChild(sel);
      var runDiag = btn("[Ejecutar Diag]", "accent", function () {
        if (diagBusy) return;
        diagBusy = true;
        var seq = openSeq;
        abortOne(abortDiag);
        abortDiag = newAbort();
        var ctrl = abortDiag;
        var domain = diagDomain;
        apiJson("/diag?domain=" + encodeURIComponent(domain), {
          signal: ctrl ? ctrl.signal : undefined,
          _ctrl: ctrl
        }).then(function (payload) {
          diagBusy = false;
          if (stale(seq)) return;
          diagPayload = payload;
          diagCardOpen = true;
          if (uiState === "ready") renderReady();
        }, function (err) {
          diagBusy = false;
          if (isAbort(err, ctrl) || stale(seq)) return;
          diagPayload = { ok: false, domain: domain, error: (err.fail && err.fail.error) || "diag_unavailable" };
          if (uiState === "ready") renderReady();
        });
      });
      runDiag.disabled = !!diagBusy;
      diagHead.appendChild(runDiag);
      var shownDomain = String((diagPayload && diagPayload.domain) || diagDomain);
      if (diagPayload) {
        diagHead.appendChild(btn("DIAG [" + shownDomain + "] " + (diagCardOpen ? "[-]" : "[+]"), "", function () {
          diagCardOpen = !diagCardOpen;
          renderReady();
        }));
      }
      diagHead.appendChild(btn("[Cerrar]", "", function () {
        diagPanelOpen = false;
        renderReady();
      }));
      if (diagPayload) {
        diagHead.appendChild(el("div", "murray-diag-summary", diagSummaryLine(diagPayload, shownDomain)));
        if (diagCardOpen) {
          var diagPre = document.createElement("pre");
          var diagCode = document.createElement("code");
          diagCode.textContent = JSON.stringify(diagPayload, null, 2);
          diagPre.appendChild(diagCode);
          diagPanel.appendChild(diagPre);
        }
      }
      root.appendChild(diagPanel);
    }

    if (demonioeh.armed) {
      var bannerRow = el("div", "murray-demonioeh-banner");
      var bannerText = el("span", "", "");
      bannerRow.appendChild(bannerText);
      bannerRow.appendChild(btn("[Disarm]", "accent", function () {
        var seq = openSeq;
        apiJson("/demonioeh/disarm", { method: "POST", body: { reason: "ui" } }).then(function (payload) {
          if (stale(seq)) return;
          applyDemonioehStatus({
            available: true,
            enabled: true,
            armed: false,
            mode: "off",
            ttl_remaining_sec: 0
          });
          if (uiState === "ready") renderReady();
        }, function (err) {
          if (stale(seq)) return;
          notice = (err.fail && err.fail.error) || "Disarm failed";
          if (uiState === "ready") renderReady();
        });
      }));
      root.appendChild(bannerRow);
      dom.demonioehBanner = bannerText;
      paintDemonioehBanner();
    }

    if (demonioehArmOpen && demonioeh.enabled && !demonioeh.armed) {
      var armBox = el("div", "murray-demonioeh-arm");
      armBox.appendChild(radioLabel("murray-demonioeh-mode", "supervised", "Supervised", demonioehArmMode === "supervised", false, function () {
        demonioehArmMode = "supervised";
      }));
      armBox.appendChild(radioLabel("murray-demonioeh-mode", "unchained", "Unchained", demonioehArmMode === "unchained", false, function () {
        demonioehArmMode = "unchained";
      }));
      armBox.appendChild(radioLabel("murray-demonioeh-ttl", "900", "15m", demonioehArmTtl === 900, false, function () {
        demonioehArmTtl = 900;
      }));
      armBox.appendChild(radioLabel("murray-demonioeh-ttl", "1800", "30m", demonioehArmTtl === 1800, false, function () {
        demonioehArmTtl = 1800;
      }));
      armBox.appendChild(radioLabel("murray-demonioeh-ttl", "3600", "60m", demonioehArmTtl === 3600, false, function () {
        demonioehArmTtl = 3600;
      }));
      armBox.appendChild(btn("[Confirmar Armado]", "accent", function () {
        var seq = openSeq;
        apiJson("/demonioeh/arm", {
          method: "POST",
          body: { mode: demonioehArmMode, ttl_sec: demonioehArmTtl, armed_by: "ui" }
        }).then(function (payload) {
          if (stale(seq)) return;
          demonioehArmOpen = false;
          applyDemonioehStatus({
            available: true,
            enabled: true,
            armed: true,
            mode: payload.mode || demonioehArmMode,
            ttl_remaining_sec: payload.ttl_sec || demonioehArmTtl
          });
          if (uiState === "ready") renderReady();
        }, function (err) {
          if (stale(seq)) return;
          notice = (err.fail && err.fail.error) || "Arm failed";
          if (uiState === "ready") renderReady();
        });
      }));
      armBox.appendChild(btn("[Cancelar]", "", function () {
        demonioehArmOpen = false;
        renderReady();
      }));
      root.appendChild(armBox);
    }

    var ctxBar = el("div", "murray-ctxbar");
    var ctxToggle = btn(contextSummary(), "", toggleContextsOpen);
    ctxBar.appendChild(ctxToggle);
    root.appendChild(ctxBar);
    dom.ctxToggle = ctxToggle;
    if (contextsOpen) {
      var ctx = el("div", "murray-contexts");
      renderContextChecks(ctx, true, streaming);
      root.appendChild(ctx);
      dom.ctxHost = ctx;
    }

    if (notice) root.appendChild(el("div", "murray-error", notice));
    if (busyNote) root.appendChild(el("div", "murray-hint", busyNote));
    var quip = el("div", "murray-quip", liveQuip || "");
    if (!liveQuip) quip.hidden = true;
    root.appendChild(quip);
    dom.quip = quip;
    var statusBar = el("div", "murray-statusbar");
    var statusSkull = document.createElement("canvas");
    statusSkull.className = "murray-status-skull";
    paintMiniSkull(statusSkull, streaming ? skullMood : "idle", streaming ? skullFrame : 0, 2);
    statusBar.appendChild(statusSkull);
    dom.statusSkull = statusSkull;
    var lines = el("div", "murray-status-lines");
    var statusNode = el("div", "murray-status", statusLineText());
    if (!statusLineText()) statusNode.hidden = true;
    lines.appendChild(statusNode);
    dom.status = statusNode;
    var chatProg = el("div", "murray-chat-prog");
    var chatFill = document.createElement("i");
    chatFill.style.width = (streaming ? chatProgPct : 0) + "%";
    chatProg.appendChild(chatFill);
    chatProg.hidden = !streaming;
    lines.appendChild(chatProg);
    statusBar.appendChild(lines);
    root.appendChild(statusBar);
    dom.statusBar = statusBar;
    dom.chatProg = chatProg;
    dom.chatProgFill = chatFill;

    if (savingHandoff) {
      var saveRow = el("div", "murray-handoff-save");
      var slugInp = document.createElement("input");
      slugInp.type = "text";
      slugInp.value = handoffDraft;
      slugInp.maxLength = 48;
      slugInp.disabled = !!savingHandoffInFlight;
      slugInp.addEventListener("input", function () { handoffDraft = slugInp.value; });
      saveRow.appendChild(slugInp);
      var confirmBtn = btn("Confirmar", "accent", confirmSaveHandoff);
      confirmBtn.disabled = !!savingHandoffInFlight;
      saveRow.appendChild(confirmBtn);
      saveRow.appendChild(btn("Cancelar", "", function () {
        if (savingHandoffInFlight) return;
        savingHandoff = false;
        renderReady();
      }));
      root.appendChild(saveRow);
      dom.confirmBtn = confirmBtn;
    }

    if (lastHandoff) {
      var doneRow = el("div", "murray-handoff-save");
      doneRow.appendChild(el("span", "murray-status", lastHandoff.filename || lastHandoff.version || "handoff"));
      doneRow.appendChild(btn("Copy .md", "", function () { copyText(lastHandoff.markdown || ""); }));
      doneRow.appendChild(btn("Download .md", "", function () {
        downloadText(lastHandoff.filename || "handoff.md", lastHandoff.markdown || "");
      }));
      root.appendChild(doneRow);
    }

    var log = el("div", "murray-transcript");
    renderTranscript(log);
    root.appendChild(log);
    dom.transcript = log;

    var inputbar = el("div", "murray-inputbar");
    var ta = document.createElement("textarea");
    ta.rows = 2;
    ta.value = draft;
    ta.disabled = streaming;
    ta.addEventListener("input", function () { draft = ta.value; });
    ta.addEventListener("keydown", function (e) {
      if (e.key === "Enter" && !e.shiftKey) {
        e.preventDefault();
        sendChat();
      }
    });
    inputbar.appendChild(ta);
    if (streaming) {
      var stopBtn = btn("Stop", "", stopChat);
      inputbar.appendChild(stopBtn);
      dom.stopBtn = stopBtn;
    } else inputbar.appendChild(btn("Send", "accent", sendChat));
    root.appendChild(inputbar);
    appendMetricsBar();
    dom.textarea = ta;
    if (!streaming) ta.focus({ preventScroll: true });
    startMetricsPoll();
    if (demonioehFetchedSeq !== openSeq) {
      demonioehFetchedSeq = openSeq;
      fetchDemonioehStatus();
    }
  }

  function render() {
    if (!root) return;
    if (uiState === "offline") renderOffline(lastOfflineDetail);
    else if (uiState === "loading") renderLoading();
    else if (uiState === "ready") renderReady();
    else renderPreflight();
  }

  function applyPreflight(data) {
    preflight = data || preflight;
    if (!preflight) {
      renderOffline("502");
      return;
    }
    var state = preflight.llm_state;
    if (state === "loading") {
      wakeSnap = preflight.wake_status || wakeSnap;
      renderLoading();
      watchWake();
      return;
    }
    if (state === "ready") {
      if (!sessionId) sessionId = newSessionId();
      selectedProfile = preflight.active_profile === "solo" ? "solo" : (preflight.active_profile || selectedProfile);
      syncPendingFromActive();
      renderReady();
      return;
    }
    fallbackSelectedProfile();
    renderPreflight();
  }

  function loadPreflight() {
    if (!root) return;
    abortOne(abortPreflight);
    abortPreflight = newAbort();
    var preCtrl = abortPreflight;
    var seq = ++openSeq;
    notice = notice || "";
    apiJson("/preflight", { signal: preCtrl ? preCtrl.signal : undefined, _ctrl: preCtrl }).then(function (data) {
      if (stale(seq)) return;
      busyNote = "";
      applyPreflight(data);
    }, function (err) {
      if (isAbort(err, preCtrl) || stale(seq)) return;
      var fail = err.fail || { kind: "offline", status: err.status || 502 };
      renderOffline(offlineDetailFromFail(fail));
    });
  }

  function onWakeClick() {
    var p = profileById(selectedProfile) || profileById("normal");
    if (!p || !p.enabled || !p.ram_ok) {
      busyNote = disabledReason(p) || "Perfil no disponible";
      renderPreflight();
      return;
    }
    if (p.id === "solo" || p.pauses_media) {
      var est = p.est_total_sec || 0;
      if (window.SCUMM.app && window.SCUMM.app.showConfirmReq) {
        window.SCUMM.app.showConfirmReq(
          "Solo Mode (30B-A3B)",
          ["Pausa Jellyfin, qBit, *arr, Samba y Portainer", "Carga aprox: ~" + est + "s. Continuar?"],
          startWake
        );
        return;
      }
    }
    startWake();
  }

  function startWake() {
    var seq = openSeq;
    notice = "";
    busyNote = "";
    stopPollTimer();
    abortOne(abortPoll);
    abortPoll = null;
    abortOne(abortWake);
    abortWake = newAbort();
    var wakeCtrl = abortWake;
    apiJson("/wake", {
      method: "POST",
      signal: wakeCtrl ? wakeCtrl.signal : undefined,
      _ctrl: wakeCtrl,
      body: {
        profile: selectedProfile === "solo" ? "solo" : "normal",
        fresh_snapshot: !!freshSnapshot,
        preload_embedder: !noRag,
        mute_quips: !!muteQuips,
        persona: persona === "concise" ? "concise" : "murray",
        contexts: contextsPayload()
      }
    }).then(function (snap) {
      if (stale(seq)) return;
      if (snap && (snap.state === "ready" || snap.llm_state === "ready")) {
        if (preflight) {
          preflight.llm_state = "ready";
          preflight.active_profile = snap.profile || selectedProfile;
          preflight.active_model = snap.model || preflight.active_model || "";
        }
        sessionId = newSessionId();
        completedTurns = 0;
        transcript = [];
        lastHandoff = null;
        contextsOpen = false;
        syncPendingFromActive();
        renderReady();
        return;
      }
      wakeSnap = snap;
      renderLoading();
      watchWake();
    }, function (err) {
      if (isAbort(err, wakeCtrl) || stale(seq)) return;
      var fail = err.fail || { kind: "offline" };
      if (fail.kind === "offline") {
        renderOffline(offlineDetailFromFail(fail));
        return;
      }
      if (fail.kind === "busy") {
        if (fail.body && fail.body.wake_in_progress) {
          renderLoading();
          watchWake();
          return;
        }
        busyNote = "Murray ocupado (busy). Reintenta en unos segundos.";
        renderPreflight();
        return;
      }
      notice = fail.error || "Wake failed";
      renderPreflight();
    });
  }

  function applyWakeSnap(snap, eventName, seq) {
    if (seq != null && stale(seq)) return;
    wakeSnap = snap || wakeSnap;
    if (!wakeSnap) return;
    if (eventName === "ready" || wakeSnap.state === "ready") {
      abortOne(abortWake);
      abortWake = null;
      abortOne(abortPoll);
      abortPoll = null;
      clearTimers();
      if (preflight) {
        preflight.llm_state = "ready";
        preflight.active_profile = wakeSnap.profile || selectedProfile;
        preflight.active_model = wakeSnap.model || preflight.active_model || "";
      }
      if (!sessionId) sessionId = newSessionId();
      contextsOpen = false;
      syncPendingFromActive();
      renderReady();
      return;
    }
    if (eventName === "error" || wakeSnap.state === "error") {
      abortOne(abortWake);
      abortWake = null;
      abortOne(abortPoll);
      abortPoll = null;
      clearTimers();
      renderLoading();
      return;
    }
    if (uiState === "loading") renderLoading();
  }

  function startWakePoll(seq) {
    seq = seq == null ? openSeq : seq;
    if (stale(seq) || uiState !== "loading") {
      stopPollTimer();
      abortOne(abortPoll);
      abortPoll = null;
      return;
    }
    if (pollTimer) return;
    abortOne(abortPoll);
    abortPoll = newAbort();
    var pollCtrl = abortPoll;
    pollTimer = setInterval(function () {
      if (stale(seq) || uiState !== "loading") {
        stopPollTimer();
        abortOne(pollCtrl);
        abortPoll = null;
        return;
      }
      apiJson("/wake/status", {
        signal: pollCtrl ? pollCtrl.signal : undefined,
        _ctrl: pollCtrl
      }).then(function (snap) {
        if (stale(seq) || uiState !== "loading") return;
        applyWakeSnap(snap, snap.state === "ready" ? "ready" : (snap.state === "error" ? "error" : "progress"), seq);
      }, function (err) {
        if (isAbort(err, pollCtrl) || stale(seq)) return;
        var fail = err.fail || {};
        if (fail.kind === "offline") {
          stopPollTimer();
          abortOne(abortPoll);
          abortPoll = null;
          renderOffline(offlineDetailFromFail(fail));
        }
      });
    }, 1000);
  }

  function watchWake() {
    var seq = openSeq;
    abortOne(abortWake);
    abortWake = newAbort();
    var wakeCtrl = abortWake;
    var parser = createSseParser(function (event, payload) {
      if (stale(seq)) return;
      applyWakeSnap(payload, event, seq);
    });
    apiFetch("/wake/events", { signal: wakeCtrl ? wakeCtrl.signal : undefined }).then(function (resp) {
      if (stale(seq)) return;
      var ct = contentType(resp);
      if (!resp.ok || ct.indexOf("text/event-stream") === -1) {
        return readJsonSafe(resp).then(function (body) {
          if (stale(seq)) return;
          var fail = classifyFailure(resp, body);
          if (fail.kind === "offline") renderOffline(offlineDetailFromFail(fail));
          else startWakePoll(seq);
        });
      }
      return readSseStream(resp, parser).then(function () {
        if (stale(seq)) return;
        if (uiState === "loading" && (!wakeSnap || (wakeSnap.state !== "ready" && wakeSnap.state !== "error"))) {
          startWakePoll(seq);
        }
      });
    }).then(null, function (err) {
      if (stale(seq) || isAbort(err, wakeCtrl)) return;
      startWakePoll(seq);
    });
  }

  function onSleepClick() {
    if (sleeping) return;
    if (streaming) {
      busyNote = "Espera a que termine el turno o pulsa Stop.";
      renderReady();
      return;
    }
    var seq = openSeq;
    sleeping = true;
    busyNote = "";
    notice = "";
    stopMetricsPoll();
    if (dom.sleepBtn) dom.sleepBtn.disabled = true;
    abortOne(abortSleep);
    abortSleep = newAbort();
    var sleepCtrl = abortSleep;
    apiJson("/sleep", {
      method: "POST",
      body: {},
      signal: sleepCtrl ? sleepCtrl.signal : undefined,
      _ctrl: sleepCtrl
    }).then(function () {
      if (stale(seq)) {
        sleeping = false;
        return;
      }
      abortAll();
      sessionId = "";
      completedTurns = 0;
      transcript = [];
      lastHandoff = null;
      savingHandoff = false;
      liveStatus = "";
      liveQuip = "";
      contextsOpen = false;
      resetOpsState();
      resetChatLive();
      syncPendingFromActive();
      if (preflight) {
        preflight.llm_state = "asleep";
        preflight.active_profile = "stopped";
        preflight.active_model = "";
      }
      fallbackSelectedProfile();
      renderPreflight();
    }, function (err) {
      sleeping = false;
      if (dom.sleepBtn) dom.sleepBtn.disabled = false;
      if (isAbort(err, sleepCtrl) || stale(seq)) return;
      var fail = err.fail || { kind: "offline" };
      if (fail.kind === "offline") {
        renderOffline(offlineDetailFromFail(fail));
        return;
      }
      if (fail.kind === "busy") {
        busyNote = "Murray ocupado (busy). No se puede dormir ahora.";
        renderReady();
        return;
      }
      notice = fail.error || "Sleep failed";
      renderReady();
    });
  }

  function stopChat() {
    abortOne(abortChat);
    abortChat = null;
    streaming = false;
    liveQuip = "";
    var msg = currentAssistant();
    if (msg && !msg.text && !(msg.tools && msg.tools.length)) {
      popEmptyTurn();
      draft = lastQuestion;
      liveStatus = "Detenido. El borrador se conservo.";
    } else {
      if (msg) msg.streaming = false;
      liveStatus = "Detenido.";
    }
    resetChatLive();
    renderReady();
  }

  function applyChatEvent(event, payload) {
    var asst = currentAssistant();
    if (!streaming && (event === "quip" || event === "status" || event === "sources" || event === "token" || event === "done")) {
      return;
    }
    var stick = nearBottom(dom.transcript);
    if (event === "quip" && payload && payload.text && !muteQuips && persona !== "concise") {
      liveQuip = payload.text;
      paintQuip();
      return;
    }
    if (event === "status" && payload) {
      if (payload.stage === "retrieving") {
        chatPhase = "retrieving";
        skullMood = "thinking";
        chatProgPct = 18;
      } else if (payload.stage === "prefill") {
        chatPhase = "prefill";
        skullMood = "thinking";
        prefillStartedAt = Date.now();
        prefillTokens = Number(payload.prompt_tokens) || 0;
        prefillChunks = Number(payload.chunks) || 0;
        refreshPrefillProgress();
      }
      paintChatLive();
      return;
    }
    if (event === "sources" && asst) {
      asst.citations = (payload && payload.citations) || [];
      paintCites(asst);
      pinIfSticky(stick);
      return;
    }
    if (event === "tool" && asst) {
      if (!asst.tools) asst.tools = [];
      asst.tools.push(payload || {});
      paintTools(asst);
      pinIfSticky(stick);
      return;
    }
    if (event === "token" && asst) {
      asst.text += (payload && payload.delta) || "";
      streamTokenCount += 1;
      if (!firstTokenAt) firstTokenAt = Date.now();
      chatPhase = "writing";
      skullMood = "writing";
      paintChatLive();
      pinIfSticky(stick);
      return;
    }
    if (event === "done") {
      if (payload && payload.session_id) sessionId = payload.session_id;
      if (asst) asst.streaming = false;
      completedTurns += 1;
      streaming = false;
      finalTokenCount = streamTokenCount;
      var elapsed = chatElapsedLabel();
      liveStatus = "Listo · " + finalTokenCount + " tok · " + elapsed;
      liveQuip = "";
      resetChatLive();
      if (uiState === "ready") renderReady();
      return;
    }
    if (event === "error") {
      if (asst) asst.streaming = false;
      streaming = false;
      liveStatus = "";
      notice = (payload && payload.error) || "Chat error";
      resetChatLive();
      if (uiState === "ready") renderReady();
    }
  }

  function sendChat() {
    if (streaming) return;
    var text = String(draft || "").trim();
    if (!text) return;
    var seq = openSeq;
    lastQuestion = text;
    notice = "";
    busyNote = "";
    liveQuip = "";
    chatPhase = "send";
    skullMood = "thinking";
    skullFrame = 0;
    streamTokenCount = 0;
    firstTokenAt = 0;
    prefillStartedAt = 0;
    chatProgPct = 10;
    liveStatus = (noRag ? "Preparando charla libre (sin KB)..." : "Enviando / recuperando KB...") + " · 00:00";
    transcript.push({ role: "user", text: text });
    transcript.push({ role: "assistant", text: "", citations: [], streaming: true, citesOpen: null, tools: [] });
    draft = "";
    streaming = true;
    startChatTimer();
    renderReady();

    abortOne(abortChat);
    abortChat = newAbort();
    var chatCtrl = abortChat;
    apiFetch("/chat", {
      method: "POST",
      signal: chatCtrl ? chatCtrl.signal : undefined,
      body: {
        message: text,
        contexts: contextsPayload(),
        no_rag: !!noRag,
        persona: persona === "concise" ? "concise" : "murray",
        mute_quips: !!muteQuips,
        deep: !!deep,
        think: false,
        resume: resume || "none",
        session_id: sessionId,
        allow_diag_tools: !!allowDiagTools,
        allow_demonioeh_tools: !!(demonioeh.enabled && demonioeh.armed)
      }
    }).then(function (resp) {
      if (stale(seq)) return;
      var ct = contentType(resp);
      if (resp.status === 409 || !resp.ok || ct.indexOf("text/event-stream") === -1) {
        return readJsonSafe(resp).then(function (body) {
          if (stale(seq)) return;
          var fail = classifyFailure(resp, body);
          streaming = false;
          liveStatus = "";
          popEmptyTurn();
          draft = text;
          resetChatLive();
          if (fail.kind === "asleep") {
            notice = "Murray se durmió por inactividad (0 MB)";
            loadPreflight();
            return;
          }
          if (fail.kind === "busy") {
            busyNote = "Murray sigue cerrando el turno anterior (busy). Reintenta en unos segundos. El borrador se conservo.";
            renderReady();
            return;
          }
          if (fail.kind === "offline") {
            renderOffline(offlineDetailFromFail(fail));
            return;
          }
          notice = fail.error || "Chat failed";
          renderReady();
        });
      }
      var parser = createSseParser(function (event, payload) {
        if (stale(seq)) return;
        applyChatEvent(event, payload);
      });
      return readSseStream(resp, parser).then(function () {
        if (stale(seq)) return;
        if (streaming) {
          streaming = false;
          liveStatus = "";
          var asst = currentAssistant();
          if (asst && !asst.text) {
            popEmptyTurn();
            draft = text;
            notice = "Conexion SSE cerrada antes de recibir respuesta. El borrador se conservo.";
          } else if (asst) {
            asst.streaming = false;
            notice = "Conexion SSE interrumpida antes de completar la respuesta.";
          }
          resetChatLive();
          if (uiState === "ready") renderReady();
        }
      });
    }).then(null, function (err) {
      if (stale(seq)) return;
      if (isAbort(err, chatCtrl)) {
        streaming = false;
        return;
      }
      streaming = false;
      liveStatus = "";
      popEmptyTurn();
      draft = text;
      resetChatLive();
      renderOffline("network");
    });
  }

  function beginSaveHandoff() {
    if (completedTurns < 1 || streaming || savingHandoffInFlight) return;
    savingHandoff = true;
    handoffDraft = asciiSlug(lastQuestion);
    renderReady();
  }

  function confirmSaveHandoff() {
    if (savingHandoffInFlight) return;
    var seq = openSeq;
    var slug = asciiSlug(handoffDraft);
    handoffDraft = slug;
    savingHandoffInFlight = true;
    if (dom.confirmBtn) dom.confirmBtn.disabled = true;
    abortOne(abortSave);
    abortSave = newAbort();
    var saveCtrl = abortSave;
    apiJson("/handoffs/save", {
      method: "POST",
      body: { session_id: sessionId, slug: slug },
      signal: saveCtrl ? saveCtrl.signal : undefined,
      _ctrl: saveCtrl
    }).then(function (body) {
      savingHandoffInFlight = false;
      if (stale(seq)) return;
      savingHandoff = false;
      lastHandoff = body;
      if (preflight) {
        if (!preflight.handoffs) preflight.handoffs = { count: 0, items: [] };
        preflight.handoffs.items = preflight.handoffs.items || [];
        preflight.handoffs.items.unshift({
          version: body.version,
          filename: body.filename,
          slug: slug,
          is_last_used: true,
          short_context: body.short_context
        });
        preflight.handoffs.count = (preflight.handoffs.count || 0) + 1;
      }
      notice = "";
      renderReady();
    }, function (err) {
      savingHandoffInFlight = false;
      if (dom.confirmBtn) dom.confirmBtn.disabled = false;
      if (isAbort(err, saveCtrl) || stale(seq)) return;
      var fail = err.fail || {};
      notice = fail.error || "Save handoff failed";
      renderReady();
    });
  }

  function open(nextRec) {
    mount(nextRec);
    notice = "";
    busyNote = "";
    loadPreflight();
  }

  function close() {
    openSeq += 1;
    abortAll();
    savingHandoff = false;
    sleeping = false;
    savingHandoffInFlight = false;
    contextsOpen = false;
    resetOpsState();
    resetChatLive();
    clearDom();
  }

  function resize() {
    if (uiState === "ready" && root) {
      var log = root.querySelector(".murray-transcript");
      if (log) log.scrollTop = log.scrollHeight;
    }
  }

  window.SCUMM = window.SCUMM || {};
  window.SCUMM.murray = {
    open: open,
    close: close,
    resize: resize,
    _test: {
      asciiSlug: asciiSlug,
      createSseParser: createSseParser,
      splitFences: splitFences,
      classifyFailure: classifyFailure,
      contextsPayload: function (all, scopes) {
        noRag = false;
        contextAll = !!all;
        selectedScopes = (scopes || []).slice();
        return contextsPayload();
      },
      shortModelTag: shortModelTag,
      progressPct: progressPct,
      miniSkulls: MINI_SKULLS,
      paintMiniSkull: paintMiniSkull,
      formatMetrics: formatMetrics,
      isConfigDirty: isConfigDirty,
      snapshot: function () {
        return {
          uiState: uiState,
          draft: draft,
          transcript: transcript.slice(),
          selectedProfile: selectedProfile,
          lastOfflineDetail: lastOfflineDetail,
          streaming: streaming,
          sleeping: sleeping,
          savingHandoffInFlight: savingHandoffInFlight,
          pollTimer: pollTimer,
          chatTimer: chatTimer,
          metricsTimer: metricsTimer,
          openSeq: openSeq,
          contextsOpen: contextsOpen,
          noRag: noRag,
          liveStatus: liveStatus,
          liveQuip: liveQuip,
          notice: notice,
          busyNote: busyNote,
          allowDiagTools: allowDiagTools,
          diagPanelOpen: diagPanelOpen,
          demonioeh: {
            available: demonioeh.available,
            enabled: demonioeh.enabled,
            armed: demonioeh.armed,
            mode: demonioeh.mode,
            ttl: demonioeh.ttl
          },
          configDirty: isConfigDirty(),
          skullMood: skullMood,
          pendingCfg: {
            persona: pendingCfg.persona,
            muteQuips: pendingCfg.muteQuips,
            deep: pendingCfg.deep,
            resume: pendingCfg.resume,
            noRag: pendingCfg.noRag,
            contextAll: pendingCfg.contextAll,
            selectedScopes: pendingCfg.selectedScopes.slice()
          },
          persona: persona,
          deep: deep,
          muteQuips: muteQuips,
          resume: resume
        };
      },
      render: render
    }
  };
})();
