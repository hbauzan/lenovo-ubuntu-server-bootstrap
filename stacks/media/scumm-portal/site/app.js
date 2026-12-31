// scumm-portal — App Orchestrator (Topaz Atlas, WB 1.3 Hierarchy, Menus & Auto-Snapshot)
(function () {
  "use strict";

  var U = 2;
  var GLYPH_W = 8;
  var GLYPH_H = 16;
  var COL = 104;
  var ROW = 54;
  var KEY_V2 = "scumm-portal-wb13-v2";
  var KEY_V1 = "scumm-portal-wb13";

  var atlas = new Image();
  var icons = [];
  var busyTimer = 0;
  var clockState = { mode: "analog", seconds: true };
  var suppressSave = false;
  var pendingConfirm = null;
  var pendingCancel = null;
  var confirmMode = false;

  function dpr() {
    return (window.devicePixelRatio || 1) >= 1.5 ? 2 : 1;
  }

  function host() {
    return location.hostname || "fandango3.local";
  }

  function px(n) { return (n * U) + "px"; }

  function flashBusy() {
    document.documentElement.classList.add("busy");
    if (busyTimer) clearTimeout(busyTimer);
    busyTimer = setTimeout(function () {
      document.documentElement.classList.remove("busy");
      busyTimer = 0;
    }, 350);
  }

  function glyphIndex(ch) {
    var c = ch.charCodeAt(0);
    return (c < 32 || c > 126) ? 0 : c - 32;
  }

  function ghost(canvas) {
    var ctx = canvas.getContext("2d", { willReadFrequently: true });
    var img = ctx.getImageData(0, 0, canvas.width, canvas.height);
    var d = img.data;
    for (var y = 0; y < canvas.height; y++) {
      for (var x = 0; x < canvas.width; x++) {
        if (((x + y) & 1) === 0) d[(y * canvas.width + x) * 4 + 3] = 0;
      }
    }
    ctx.putImageData(img, 0, 0);
  }

  function paintText(canvas) {
    if (!atlas.complete || !atlas.naturalWidth) return;
    var text = canvas.dataset.text || "";
    var btn = canvas.closest(".drop button");
    var menu = canvas.closest(".menu");
    var color = canvas.dataset.ink || "#0055AA";
    if (btn && !btn.disabled && btn.matches(":hover")) color = "#FFFFFF";
    else if (!btn && menu && (menu.matches(":hover") || menu.classList.contains("open"))) color = "#FFFFFF";
    var ratio = dpr();
    var w = Math.max(1, text.length) * GLYPH_W * U;
    var h = GLYPH_H * U;
    canvas.width = w * ratio;
    canvas.height = h * ratio;
    canvas.style.width = w + "px";
    canvas.style.height = h + "px";
    var ctx = canvas.getContext("2d", { willReadFrequently: true });
    ctx.imageSmoothingEnabled = false;
    ctx.clearRect(0, 0, canvas.width, canvas.height);
    ctx.globalCompositeOperation = "source-over";
    for (var i = 0; i < text.length; i++) {
      var idx = glyphIndex(text.charAt(i));
      ctx.drawImage(
        atlas,
        idx * GLYPH_W, 0, GLYPH_W, GLYPH_H,
        i * GLYPH_W * U * ratio, 0, GLYPH_W * U * ratio, GLYPH_H * U * ratio
      );
    }
    ctx.globalCompositeOperation = "source-in";
    ctx.fillStyle = color;
    ctx.fillRect(0, 0, canvas.width, canvas.height);
    ctx.globalCompositeOperation = "source-over";
    if (btn && btn.disabled) ghost(canvas);
  }

  function bake(el) {
    var raw = el.querySelector(".raw");
    if (!raw || el.querySelector("canvas.tx")) return;
    var canvas = document.createElement("canvas");
    canvas.className = "tx";
    canvas.dataset.text = raw.textContent;
    canvas.dataset.ink = el.dataset.ink || "#0055AA";
    canvas.setAttribute("aria-hidden", "true");
    el.appendChild(canvas);
    paintText(canvas);
  }

  function paintGlyph(ic) {
    window.SCUMM.icons.paintIcon(ic.glyph, ic.icon, ic.selected, U, dpr());
  }

  function syncLabel(ic) {
    var canvas = ic.text.querySelector("canvas.tx");
    var ink = "#FFFFFF";
    var bg = "transparent";
    if (ic.selected) {
      bg = ic.parent === "desk" ? "#FF8800" : "#FFFFFF";
      ink = ic.parent === "desk" ? "#FFFFFF" : "#000000";
    }
    ic.text.dataset.ink = ink;
    if (canvas) {
      canvas.dataset.ink = ink;
      paintText(canvas);
    }
    ic.el.querySelector(".label").style.background = bg;
  }

  function placeOne(ic) {
    ic.el.style.left = px(ic.x);
    ic.el.style.top = px(ic.y);
    ic.el.style.width = px(ic.w);
  }

  function contentSize(winId) {
    var w = 0;
    var h = 0;
    icons.forEach(function (ic) {
      if (ic.parent !== winId) return;
      if (ic.x + ic.w > w) w = ic.x + ic.w;
      if (ic.y + ic.h > h) h = ic.y + ic.h;
    });
    return { w: w + 8, h: h + 8 };
  }

  function selected() {
    return icons.filter(function (ic) { return ic.selected; });
  }

  function clearSel(parent) {
    icons.forEach(function (ic) {
      if (parent && ic.parent !== parent) return;
      if (!ic.selected) return;
      ic.selected = false;
      syncLabel(ic);
      paintGlyph(ic);
    });
  }

  function selectOnly(target) {
    icons.forEach(function (ic) {
      var want = ic === target;
      if (ic.selected === want) return;
      ic.selected = want;
      syncLabel(ic);
      paintGlyph(ic);
    });
  }

  function serviceUrl(ic) {
    return ic.scheme + "://" + host() + ":" + ic.port + "/";
  }

  function smbUrl() {
    return "smb://" + host() + "/media";
  }

  function setActionLabel(btn, text) {
    if (!btn) return;
    var raw = btn.querySelector(".raw");
    if (raw) raw.textContent = text;
    var host = btn.querySelector(".t");
    if (host && !host.querySelector("canvas.tx")) bake(host);
    var tc = btn.querySelector("canvas.tx");
    if (tc) {
      tc.dataset.text = text;
      paintText(tc);
    }
  }

  function clearPendingReq() {
    pendingConfirm = null;
    pendingCancel = null;
    confirmMode = false;
  }

  function fillReq(title, lines) {
    var titleEl = document.getElementById("req-title");
    titleEl.querySelector(".raw").textContent = title;
    var tc = titleEl.querySelector("canvas.tx");
    if (tc) {
      tc.dataset.text = title;
      paintText(tc);
    }
    var body = document.getElementById("req-body");
    body.innerHTML = "";
    lines.forEach(function (line) {
      var s = document.createElement("span");
      s.className = "t";
      s.dataset.ink = "#000000";
      var raw = document.createElement("span");
      raw.className = "raw";
      raw.textContent = line;
      s.appendChild(raw);
      body.appendChild(s);
      bake(s);
    });
    document.getElementById("shade").hidden = false;
    document.getElementById("req").hidden = false;
    requestAnimationFrame(placeReq);
  }

  function showReq(title, lines) {
    clearPendingReq();
    setActionLabel(document.getElementById("req-ok"), "OK");
    var cancelBtn = document.getElementById("req-cancel");
    if (cancelBtn) cancelBtn.hidden = true;
    fillReq(title, lines);
  }

  function showConfirmReq(title, lines, onConfirm, onCancel) {
    pendingConfirm = typeof onConfirm === "function" ? onConfirm : null;
    pendingCancel = typeof onCancel === "function" ? onCancel : null;
    confirmMode = true;
    setActionLabel(document.getElementById("req-ok"), "Confirmar");
    var cancelBtn = document.getElementById("req-cancel");
    if (cancelBtn) {
      setActionLabel(cancelBtn, "Cancelar");
      cancelBtn.hidden = false;
    }
    fillReq(title, lines);
  }

  function placeReq() {
    var req = document.getElementById("req");
    var screen = document.getElementById("screen");
    var x = Math.round(((screen.clientWidth - req.offsetWidth) / 2) / U) * U;
    var y = Math.round(((screen.clientHeight - req.offsetHeight) / 2) / U) * U;
    req.style.left = Math.max(U, x) + "px";
    req.style.top = Math.max(U, y) + "px";
  }

  function hideReq() {
    clearPendingReq();
    document.getElementById("req").hidden = true;
    document.getElementById("shade").hidden = true;
    setActionLabel(document.getElementById("req-ok"), "OK");
    var cancelBtn = document.getElementById("req-cancel");
    if (cancelBtn) cancelBtn.hidden = true;
  }

  function runReqConfirm() {
    var cb = pendingConfirm;
    hideReq();
    if (cb) cb();
  }

  function runReqCancel() {
    var cb = pendingCancel;
    var wasConfirm = confirmMode;
    hideReq();
    if (wasConfirm && cb) cb();
  }

  function saveSnapshot(showError) {
    if (suppressSave) return;
    var wmState = window.SCUMM.wm.exportState();
    var iconPos = {};
    icons.forEach(function (ic) {
      iconPos[ic.id] = { x: ic.x, y: ic.y };
    });
    var payload = {
      v: 2,
      activeWinId: wmState.activeWinId,
      windows: wmState.windows,
      icons: iconPos,
      clock: clockState
    };
    try {
      localStorage.setItem(KEY_V2, JSON.stringify(payload));
    } catch (err) {
      if (showError) showReq("Snapshot", ["Snapshot failed"]);
    }
  }

  function loadSnapshot() {
    var wm = window.SCUMM.wm;
    try {
      var rawV2 = localStorage.getItem(KEY_V2);
      if (rawV2) {
        var d2 = JSON.parse(rawV2);
        if (d2 && d2.v === 2) {
          icons.forEach(function (ic) {
            var p = d2.icons && d2.icons[ic.id];
            if (!p) return;
            if (typeof p.x === "number" && isFinite(p.x) && p.x >= 0) ic.x = Math.round(p.x);
            if (typeof p.y === "number" && isFinite(p.y) && p.y >= 0) ic.y = Math.round(p.y);
            placeOne(ic);
          });
          if (d2.clock) {
            if (d2.clock.mode === "analog" || d2.clock.mode === "digital") clockState.mode = d2.clock.mode;
            if (typeof d2.clock.seconds === "boolean") clockState.seconds = d2.clock.seconds;
          }
          wm.restoreState(d2);
          return true;
        }
      }
      // Safe migration from legacy scumm-portal-wb13
      var rawV1 = localStorage.getItem(KEY_V1);
      if (rawV1) {
        var d1 = JSON.parse(rawV1);
        var fp = d1 && d1.icons && d1.icons.fandango;
        var fandango = icons.find(function (ic) { return ic.id === "fandango"; });
        if (fandango && fp && typeof fp.x === "number" && isFinite(fp.x) && fp.x >= 0 && typeof fp.y === "number" && isFinite(fp.y) && fp.y >= 0) {
          fandango.x = Math.round(fp.x);
          fandango.y = Math.round(fp.y);
          placeOne(fandango);
        }
        if (d1 && d1.geom) {
          var g = d1.geom;
          var wrec = wm.getWindow("fandango3");
          if (wrec && typeof g.l === "number" && isFinite(g.l) && typeof g.t === "number" && isFinite(g.t) &&
              typeof g.w === "number" && isFinite(g.w) && typeof g.h === "number" && isFinite(g.h)) {
            wrec.x = Math.max(0, Math.round(g.l));
            wrec.y = Math.max(0, Math.round(g.t));
            wrec.w = Math.max(wrec.minW, Math.round(g.w));
            wrec.h = Math.max(wrec.minH, Math.round(g.h));
          }
        }
      }
    } catch (err) { /* ignore broken snapshot */ }
    return false;
  }

  function activate(ic) {
    if (ic.kind === "window") {
      window.SCUMM.wm.openWindow(ic.target);
      return;
    }
    if (ic.samba) {
      var url = smbUrl();
      flashBusy();
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(url).then(function () {
          showReq("Samba", [url, "copied"]);
        }, function () {
          showReq("Samba", [url, "on screen"]);
        });
      } else {
        showReq("Samba", [url, "on screen"]);
      }
      return;
    }
    flashBusy();
    // Synchronous inside user gesture to avoid browser popup blockers
    window.open(serviceUrl(ic), "_blank", "noopener,noreferrer");
  }

  function cleanup() {
    var activeId = window.SCUMM.wm.getActiveId();
    var targetParent = activeId || "desk";
    icons.forEach(function (ic) {
      if (ic.parent !== targetParent) return;
      ic.x = ic.homeX;
      ic.y = ic.homeY;
      placeOne(ic);
    });
    if (activeId) {
      var rec = window.SCUMM.wm.getWindow(activeId);
      if (rec) {
        rec.scrollX = 0;
        rec.scrollY = 0;
        window.SCUMM.wm.updateScroll(rec);
      }
    }
    saveSnapshot();
  }

  function setMenuLabel(act, text) {
    var btn = document.querySelector('[data-act="' + act + '"]');
    if (!btn) return;
    var raw = btn.querySelector(".raw");
    if (raw) raw.textContent = text;
    var tx = btn.querySelector("canvas.tx");
    if (tx) tx.dataset.text = text;
  }

  function redraw() {
    icons.forEach(function (ic) {
      paintGlyph(ic);
      syncLabel(ic);
    });
    document.querySelectorAll("canvas.tx").forEach(paintText);
    window.SCUMM.wm.updateAllScrolls();
    if (window.SCUMM.clock && window.SCUMM.clock.render) window.SCUMM.clock.render();
  }

  function refreshMenu() {
    var sel = selected();
    var activeId = window.SCUMM.wm.getActiveId();
    var trashSelected = sel.some(function (ic) { return ic.id === "trashcan"; }) || activeId === "trashcan";
    document.querySelector('[data-act="open"]').disabled = sel.length === 0;
    document.querySelector('[data-act="close"]').disabled = activeId === null;
    document.querySelector('[data-act="empty-trash"]').disabled = !trashSelected;
    var clockMenu = document.getElementById("menu-clock");
    if (clockMenu) clockMenu.hidden = activeId !== "clock";
    setMenuLabel("clock-analog", (clockState.mode === "analog" ? "* " : "  ") + "Analog");
    setMenuLabel("clock-digital", (clockState.mode === "digital" ? "* " : "  ") + "Digital");
    setMenuLabel("clock-seconds", (clockState.seconds ? "* " : "  ") + "Seconds");
    document.querySelectorAll("#menus canvas.tx").forEach(paintText);
  }

  function openMenus() {
    closeDrops();
    document.getElementById("bar-title").hidden = true;
    document.getElementById("bar-mem").hidden = true;
    document.getElementById("menus").hidden = false;
    refreshMenu();
  }

  function closeMenus() {
    closeDrops();
    document.getElementById("menus").hidden = true;
    document.getElementById("bar-title").hidden = false;
    document.getElementById("bar-mem").hidden = false;
  }

  function closeDrops() {
    document.querySelectorAll(".menu").forEach(function (menu) {
      menu.classList.remove("open");
      var drop = menu.querySelector(".drop");
      if (drop) drop.hidden = true;
    });
  }

  function showDrop(menu) {
    document.querySelectorAll(".menu").forEach(function (other) {
      var on = other === menu;
      other.classList.toggle("open", on);
      var drop = other.querySelector(".drop");
      if (drop) drop.hidden = !on;
    });
    document.querySelectorAll("#menus canvas.tx").forEach(paintText);
  }

  function runAct(act) {
    closeMenus();
    if (act === "open") {
      selected().forEach(activate);
    } else if (act === "close") {
      var activeId = window.SCUMM.wm.getActiveId();
      if (activeId) window.SCUMM.wm.closeWindow(activeId);
    } else if (act === "empty-trash") {
      showReq("Trashcan", ["Trashcan is already empty"]);
    } else if (act === "cleanup") {
      cleanup();
    } else if (act === "redraw") {
      redraw();
    } else if (act === "snapshot") {
      flashBusy();
      saveSnapshot(true);
    } else if (act === "lasterr") {
      showReq("Last Error", ["No error"]);
    } else if (act === "version") {
      showReq("Version", ["scumm-portal", "Workbench release 1.3", "fandango3.local", "murray.local"]);
    } else if (act === "clock-analog") {
      clockState.mode = "analog";
      saveSnapshot();
      if (window.SCUMM.clock && window.SCUMM.clock.render) window.SCUMM.clock.render();
    } else if (act === "clock-digital") {
      clockState.mode = "digital";
      saveSnapshot();
      if (window.SCUMM.clock && window.SCUMM.clock.render) window.SCUMM.clock.render();
    } else if (act === "clock-seconds") {
      clockState.seconds = !clockState.seconds;
      saveSnapshot();
      if (window.SCUMM.clock && window.SCUMM.clock.render) window.SCUMM.clock.render();
    } else if (act === "restart") {
      if (window.SCUMM.boot && window.SCUMM.boot.restart) window.SCUMM.boot.restart();
    }
  }

  function onIconDown(e, ic) {
    if (e.button !== 0) return;
    e.preventDefault();
    e.stopPropagation();
    if (ic.parent === "desk") window.SCUMM.wm.focusWindow(null);
    else window.SCUMM.wm.focusWindow(ic.parent);

    if (e.shiftKey) {
      ic.selected = !ic.selected;
      syncLabel(ic);
      paintGlyph(ic);
    } else if (!ic.selected) {
      selectOnly(ic);
    }

    var sx = e.clientX;
    var sy = e.clientY;
    var moved = false;
    var starts = selected().map(function (item) {
      return { ic: item, x: item.x, y: item.y };
    });

    function move(ev) {
      var dx = Math.round((ev.clientX - sx) / U);
      var dy = Math.round((ev.clientY - sy) / U);
      if (Math.abs(ev.clientX - sx) > 3 || Math.abs(ev.clientY - sy) > 3) moved = true;
      if (!moved) return;
      starts.forEach(function (s) {
        s.ic.x = Math.max(0, s.x + dx);
        s.ic.y = Math.max(0, s.y + dy);
        placeOne(s.ic);
      });
      if (ic.parent !== "desk") {
        window.SCUMM.wm.updateScroll(window.SCUMM.wm.getWindow(ic.parent));
      }
    }

    function up() {
      window.removeEventListener("pointermove", move);
      window.removeEventListener("pointerup", up);
      if (moved) {
        saveSnapshot();
        return;
      }
      var now = Date.now();
      if (ic.lastClick && now - ic.lastClick < 450) {
        ic.lastClick = 0;
        activate(ic);
      } else {
        ic.lastClick = now;
      }
    }

    window.addEventListener("pointermove", move);
    window.addEventListener("pointerup", up);
  }

  function makeIcon(spec) {
    var el = document.createElement("div");
    el.className = "icon";
    el.setAttribute("role", "button");
    el.setAttribute("tabindex", "0");
    el.setAttribute("aria-label", spec.label);
    var glyph = document.createElement("canvas");
    glyph.className = "glyph";
    el.appendChild(glyph);
    var label = document.createElement("div");
    label.className = "label";
    var text = document.createElement("span");
    text.className = "t";
    text.dataset.ink = "#FFFFFF";
    var raw = document.createElement("span");
    raw.className = "raw";
    raw.textContent = spec.label;
    text.appendChild(raw);
    label.appendChild(text);
    el.appendChild(label);

    spec.el = el;
    spec.glyph = glyph;
    spec.text = text;
    spec.selected = false;
    spec.lastClick = 0;

    var container = spec.parent === "desk"
      ? document.getElementById("desk-icons")
      : window.SCUMM.wm.getWindow(spec.parent).layer;
    container.appendChild(el);
    bake(text);
    paintGlyph(spec);
    placeOne(spec);
    el.addEventListener("pointerdown", function (e) { onIconDown(e, spec); });
    icons.push(spec);
  }

  function registerHierarchy() {
    var wm = window.SCUMM.wm;
    wm.registerWindow({
      id: "fandango3",
      title: "fandango3",
      defaultGeom: { x: 108, y: 8, w: 336, h: 184 }
    });
    wm.registerWindow({
      id: "system",
      title: "System",
      defaultGeom: { x: 128, y: 36, w: 232, h: 120 }
    });
    wm.registerWindow({
      id: "utilities",
      title: "Utilities",
      defaultGeom: { x: 148, y: 60, w: 172, h: 120 }
    });
    wm.registerWindow({
      id: "media",
      title: "Media",
      defaultGeom: { x: 164, y: 84, w: 232, h: 168 }
    });
    wm.registerWindow({
      id: "pirate",
      title: "Pirate",
      defaultGeom: { x: 196, y: 110, w: 332, h: 168 }
    });
    wm.registerWindow({
      id: "trashcan",
      title: "Trashcan",
      defaultGeom: { x: 212, y: 136, w: 200, h: 112 }
    });
    var clockRec = wm.registerWindow({
      id: "clock",
      title: "Clock",
      scrollable: false,
      minW: 110,
      minH: 110,
      defaultGeom: { x: 400, y: 24, w: 192, h: 176 },
      onOpen: function (rec) {
        if (window.SCUMM.clock && window.SCUMM.clock.start) window.SCUMM.clock.start(rec);
      },
      onClose: function () {
        if (window.SCUMM.clock && window.SCUMM.clock.stop) window.SCUMM.clock.stop();
      },
      onResize: function (rec) {
        if (window.SCUMM.clock && window.SCUMM.clock.render) window.SCUMM.clock.render(rec);
      }
    });
    clockRec.el.classList.add("clock-win");

    var murrayRec = wm.registerWindow({
      id: "murray",
      title: "Murray AI",
      scrollable: false,
      minW: 260,
      minH: 200,
      defaultGeom: { x: 140, y: 24, w: 360, h: 240 },
      onOpen: function (rec) {
        if (window.SCUMM.murray && window.SCUMM.murray.open) window.SCUMM.murray.open(rec);
      },
      onClose: function () {
        if (window.SCUMM.murray && window.SCUMM.murray.close) window.SCUMM.murray.close();
      },
      onResize: function (rec) {
        if (window.SCUMM.murray && window.SCUMM.murray.resize) window.SCUMM.murray.resize(rec);
      }
    });
    murrayRec.el.classList.add("murray-win");

    // Desktop icon
    makeIcon({
      id: "fandango",
      label: "fandango3",
      icon: "disk",
      kind: "window",
      target: "fandango3",
      parent: "desk",
      x: 8, y: 8, w: 88, h: 46,
      homeX: 8, homeY: 8
    });

    // fandango3 root contents
    var rootItems = [
      ["system", "System", "drawer", "window", "system", 8, 8],
      ["utilities", "Utilities", "drawer", "window", "utilities", 8 + COL, 8],
      ["media", "Media", "drawer_skull", "window", "media", 8 + COL * 2, 8],
      ["pirate", "Pirate", "drawer_skull", "window", "pirate", 8, 8 + ROW],
      ["murray", "Murray", "murray", "window", "murray", 8 + COL, 8 + ROW],
      ["trashcan", "Trashcan", "trashcan", "window", "trashcan", 8 + COL * 2, 16 + ROW]
    ];
    rootItems.forEach(function (r) {
      makeIcon({
        id: r[0], label: r[1], icon: r[2], kind: r[3], target: r[4],
        parent: "fandango3",
        x: r[5], y: r[6], w: COL - 8, h: 46,
        homeX: r[5], homeY: r[6]
      });
    });

    // System drawer
    [
      ["cockpit", "Cockpit", "cockpit", "https", 9090],
      ["portainer", "Portainer", "portainer", "https", 9443]
    ].forEach(function (r, i) {
      makeIcon({
        id: r[0], label: r[1], icon: r[2], kind: "service",
        parent: "system", scheme: r[3], port: r[4],
        x: 8 + i * COL, y: 8, w: COL - 8, h: 46,
        homeX: 8 + i * COL, homeY: 8
      });
    });

    // Utilities drawer
    makeIcon({
      id: "clock-icon", label: "Clock", icon: "clock", kind: "window", target: "clock",
      parent: "utilities",
      x: 8, y: 8, w: COL - 8, h: 46,
      homeX: 8, homeY: 8
    });

    // Media drawer (with skull tag)
    [
      ["jellyfin", "Jellyfin", "jellyfin", "http", 8096],
      ["plex", "Plex", "plex", "http", 32400],
      ["bazarr", "Bazarr", "bazarr", "http", 6767],
      ["samba", "Samba", "samba", "", 0]
    ].forEach(function (r, i) {
      makeIcon({
        id: r[0], label: r[1], icon: r[2], kind: "service",
        parent: "media", scheme: r[3], port: r[4], samba: r[0] === "samba",
        x: 8 + (i % 2) * COL, y: 8 + Math.floor(i / 2) * ROW, w: COL - 8, h: 46,
        homeX: 8 + (i % 2) * COL, homeY: 8 + Math.floor(i / 2) * ROW
      });
    });

    // Pirate drawer (with skull tag)
    [
      ["qbit", "qBittorrent", "qbit", "http", 8080],
      ["prowlarr", "Prowlarr", "prowlarr", "http", 9696],
      ["sonarr", "Sonarr", "sonarr", "http", 8989],
      ["radarr", "Radarr", "radarr", "http", 7878],
      ["lidarr", "Lidarr", "lidarr", "http", 8686]
    ].forEach(function (r, i) {
      makeIcon({
        id: r[0], label: r[1], icon: r[2], kind: "service",
        parent: "pirate", scheme: r[3], port: r[4],
        x: 8 + (i % 3) * COL, y: 8 + Math.floor(i / 3) * ROW, w: COL - 8, h: 46,
        homeX: 8 + (i % 3) * COL, homeY: 8 + Math.floor(i / 3) * ROW
      });
    });
  }

  function resetToClean() {
    suppressSave = true;
    try {
      localStorage.removeItem(KEY_V2);
      localStorage.removeItem(KEY_V1);
    } catch (err) { /* ignore */ }
    window.SCUMM.wm.closeAll(true);
    window.SCUMM.wm.resetGeoms();
    icons.forEach(function (ic) {
      ic.selected = false;
      ic.x = ic.homeX;
      ic.y = ic.homeY;
      placeOne(ic);
      syncLabel(ic);
      paintGlyph(ic);
    });
    clockState.mode = "analog";
    clockState.seconds = true;
    suppressSave = false;
  }

  function boot() {
    window.SCUMM.icons.validateIcons();
    window.SCUMM.wm.init(document.getElementById("desk"), {
      onMutate: function () { saveSnapshot(); },
      onClearSel: clearSel,
      getContentSize: contentSize,
      paintText: paintText,
      onFocusChange: function () {
        if (!document.getElementById("menus").hidden) refreshMenu();
      }
    });

    registerHierarchy();
    document.querySelectorAll(".t").forEach(bake);

    var hadV2 = loadSnapshot();
    if (!hadV2 && location.search.indexOf("open=1") !== -1) {
      window.SCUMM.wm.openWindow("fandango3", true);
    }

    document.getElementById("screen-depth").addEventListener("click", function (e) {
      e.stopPropagation();
      window.SCUMM.wm.toggleScreenDepth();
    });

    document.getElementById("screen").addEventListener("contextmenu", function (e) {
      e.preventDefault();
      if (window.SCUMM.boot && window.SCUMM.boot.isRunning()) return;
      if (document.getElementById("menus").hidden) openMenus();
      else closeMenus();
    });

    var menusEl = document.getElementById("menus");
    menusEl.addEventListener("mouseover", function (e) {
      var menu = e.target.closest(".menu");
      if (menu) showDrop(menu);
    });
    menusEl.addEventListener("mouseout", function () {
      document.querySelectorAll("#menus canvas.tx").forEach(paintText);
    });
    menusEl.addEventListener("click", function (e) {
      var btn = e.target.closest("button[data-act]");
      if (!btn || btn.disabled) return;
      runAct(btn.dataset.act);
    });

    document.addEventListener("mousedown", function (e) {
      if (e.button !== 0) return;
      if (!menusEl.hidden && !e.target.closest("#menus")) closeMenus();
    });
    document.addEventListener("keydown", function (e) {
      if (e.key !== "Escape") return;
      closeMenus();
      if (confirmMode) runReqCancel();
      else hideReq();
    });
    document.getElementById("req-ok").addEventListener("click", function () {
      if (confirmMode) runReqConfirm();
      else hideReq();
    });
    var reqCancel = document.getElementById("req-cancel");
    if (reqCancel) reqCancel.addEventListener("click", runReqCancel);
  }

  window.SCUMM = window.SCUMM || {};
  window.SCUMM.app = {
    dpr: dpr,
    getAtlas: function () { return atlas; },
    bake: bake,
    paintText: paintText,
    showReq: showReq,
    showConfirmReq: showConfirmReq,
    hideReq: hideReq,
    flashBusy: flashBusy,
    saveSnapshot: saveSnapshot,
    resetToClean: resetToClean,
    getClockState: function () { return clockState; },
    setClockState: function (patch) {
      if (patch.mode) clockState.mode = patch.mode;
      if (typeof patch.seconds === "boolean") clockState.seconds = patch.seconds;
      saveSnapshot();
    }
  };

  atlas.onload = boot;
  atlas.onerror = function () { document.title = "ATLAS-FAIL"; };
  atlas.src = "topaz-atlas.png";
})();

