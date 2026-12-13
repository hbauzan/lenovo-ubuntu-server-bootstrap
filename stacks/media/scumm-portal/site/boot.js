// scumm-portal — Workbench 1.3 Restart Sequence (Guru Meditation -> Kickstart 1.3 -> AmigaDOS -> Clean Desk)
(function () {
  "use strict";

  var U = 2;
  var GLYPH_W = 8;
  var GLYPH_H = 16;
  var timers = [];
  var intervals = [];
  var running = false;
  var overlayEl = null;
  var activeClickHandler = null;

  function addTimer(fn, ms) {
    var id = setTimeout(fn, ms);
    timers.push(id);
    return id;
  }

  function addInterval(fn, ms) {
    var id = setInterval(fn, ms);
    intervals.push(id);
    return id;
  }

  function clearAll() {
    timers.forEach(clearTimeout);
    intervals.forEach(clearInterval);
    timers = [];
    intervals = [];
    if (overlayEl && activeClickHandler) {
      overlayEl.removeEventListener("pointerdown", activeClickHandler);
      activeClickHandler = null;
    }
  }

  function makeTopazLine(text, ink) {
    var span = document.createElement("span");
    span.className = "t";
    span.dataset.ink = ink;
    var raw = document.createElement("span");
    raw.className = "raw";
    raw.textContent = text;
    span.appendChild(raw);
    window.SCUMM.app.bake(span);
    return span;
  }

  function drawTopazInto(ctx, str, xPx, yPx, scale, color) {
    var atlas = window.SCUMM.app.getAtlas ? window.SCUMM.app.getAtlas() : null;
    if (!atlas || !atlas.complete || !atlas.naturalWidth) return;
    var tmp = document.createElement("canvas");
    var gw = GLYPH_W * scale;
    var gh = GLYPH_H * scale;
    tmp.width = Math.max(1, str.length * gw);
    tmp.height = gh;
    var tctx = tmp.getContext("2d", { willReadFrequently: true });
    tctx.imageSmoothingEnabled = false;
    for (var i = 0; i < str.length; i++) {
      var code = str.charCodeAt(i);
      var idx = (code < 32 || code > 126) ? 0 : code - 32;
      tctx.drawImage(atlas, idx * GLYPH_W, 0, GLYPH_W, GLYPH_H, i * gw, 0, gw, gh);
    }
    tctx.globalCompositeOperation = "source-in";
    tctx.fillStyle = color;
    tctx.fillRect(0, 0, tmp.width, tmp.height);
    ctx.imageSmoothingEnabled = false;
    ctx.drawImage(tmp, Math.round(xPx), Math.round(yPx));
  }

  function clearOverlayRole() {
    if (!overlayEl) return;
    overlayEl.removeAttribute("role");
    overlayEl.removeAttribute("tabindex");
    overlayEl.removeAttribute("aria-label");
  }

  function showGuruStep() {
    clearAll();
    overlayEl.className = "boot-guru";
    overlayEl.innerHTML = "";
    overlayEl.setAttribute("role", "button");
    overlayEl.setAttribute("tabindex", "0");
    overlayEl.setAttribute("aria-label", "Press left mouse button to continue");

    var box = document.createElement("div");
    box.className = "guru-box";
    box.appendChild(makeTopazLine("Software Failure.   Press left mouse button to continue.", "#FF0000"));
    box.appendChild(makeTopazLine("Guru Meditation #00000004.00001988", "#FF0000"));
    overlayEl.appendChild(box);

    var blinkOn = true;
    addInterval(function () {
      blinkOn = !blinkOn;
      box.classList.toggle("blink-off", !blinkOn);
    }, 650);

    function advance() {
      if (!running) return;
      showKickstartStep();
    }

    activeClickHandler = function (e) {
      if (e.button !== 0) return;
      e.preventDefault();
      e.stopPropagation();
      advance();
    };
    overlayEl.addEventListener("pointerdown", activeClickHandler);
    addTimer(advance, 5000);
  }

  function drawKickstartFrame(canvas, insertStep) {
    var ratio = window.SCUMM.app.dpr();
    var lw = 148;
    var lh = 152;
    canvas.width = lw * U * ratio;
    canvas.height = lh * U * ratio;
    canvas.style.width = (lw * U) + "px";
    canvas.style.height = (lh * U) + "px";

    var ctx = canvas.getContext("2d", { willReadFrequently: true });
    ctx.imageSmoothingEnabled = false;
    var s = U * ratio;

    function fill(x, y, w, h, color) {
      ctx.fillStyle = color;
      ctx.fillRect(Math.round(x) * s, Math.round(y) * s, Math.round(w) * s, Math.round(h) * s);
    }

    function box(x, y, w, h, fillCol, borderCol) {
      fill(x, y, w, h, borderCol);
      if (w > 4 && h > 4) fill(x + 2, y + 2, w - 4, h - 4, fillCol);
    }

    // Background #FFFFFF
    fill(0, 0, lw, lh, "#FFFFFF");

    // Floppy drive slot bezel at top
    box(26, 6, 96, 16, "#FFFFFF", "#000000");
    fill(32, 12, 74, 4, "#000000");
    fill(110, 12, 6, 4, insertStep >= 4 ? "#FF8800" : "#0055AA");

    // Floppy disk glides upward into slot during final stretch
    var dy = -insertStep * 3;
    var dx = 38;
    var topY = 30 + dy;

    // 3.5" Floppy shell (#0055AA body, #000000 border, beveled top-right)
    box(dx, topY, 64, 68, "#0055AA", "#000000");
    fill(dx + 60, topY, 4, 4, "#FFFFFF");
    fill(dx + 58, topY + 2, 4, 4, "#000000");

    // Metal shutter at top of disk
    box(dx + 14, topY, 34, 22, "#FFFFFF", "#000000");
    fill(dx + 34, topY + 4, 8, 14, "#000000");

    // Label on disk bottom (cleanly above thumb)
    box(dx + 6, topY + 26, 52, 34, "#FFFFFF", "#000000");
    fill(dx + 8, topY + 28, 48, 4, "#FF8800");
    var tScale = Math.max(1, Math.floor(s / 2));
    drawTopazInto(ctx, "Workbench", (dx + 14) * s, (topY + 34) * s, tScale, "#0055AA");
    drawTopazInto(ctx, "v1.3", (dx + 24) * s, (topY + 46) * s, tScale, "#000000");

    // Classic Amiga Kickstart hand gripping bottom-right corner cleanly
    var hx = dx + 26;
    var hy = topY + 58;
    // Fingers wrapping right edge of floppy
    box(hx + 32, hy - 14, 16, 10, "#FFFFFF", "#000000");
    box(hx + 34, hy - 5, 16, 10, "#FFFFFF", "#000000");
    // Thumb gripping lower-right rim (below label text)
    box(hx + 2, hy + 1, 22, 11, "#FFFFFF", "#000000");
    // Palm & wrist
    box(hx + 14, hy + 8, 34, 24, "#FFFFFF", "#000000");
    // Blue Amiga sleeve cuff
    box(hx + 28, hy + 26, 38, 28, "#0055AA", "#000000");
    fill(hx + 30, hy + 26, 34, 4, "#FF8800");

    // Redraw drive bezel over disk top as disk slides into slot
    if (insertStep > 0) {
      box(26, 6, 96, 16, "#FFFFFF", "#000000");
      fill(32, 12, 74, 4, "#000000");
      fill(110, 12, 6, 4, insertStep >= 4 ? "#FF8800" : "#0055AA");
      fill(0, 0, lw, 6, "#FFFFFF");
    }
  }

  function showKickstartStep() {
    clearAll();
    clearOverlayRole();
    overlayEl.className = "boot-kickstart";
    overlayEl.innerHTML = "";

    var canvas = document.createElement("canvas");
    canvas.className = "kickstart-canvas";
    overlayEl.appendChild(canvas);
    drawKickstartFrame(canvas, 0);

    // Subtle idle hold then micro-animation inserting disk into drive (~2800ms total)
    var steps = [1, 2, 3, 4, 5, 6];
    steps.forEach(function (step, idx) {
      addTimer(function () {
        if (running) drawKickstartFrame(canvas, step);
      }, 1750 + idx * 155);
    });

    addTimer(function () {
      if (running) showAmigaDosStep();
    }, 2800);
  }

  function showAmigaDosStep() {
    clearAll();
    overlayEl.className = "boot-amigados";
    overlayEl.innerHTML = "";

    var win = document.createElement("section");
    win.className = "win active boot-cli";

    var bar = document.createElement("div");
    bar.className = "titlebar";
    var closeBtn = document.createElement("button");
    closeBtn.type = "button";
    closeBtn.className = "gadget close";
    closeBtn.disabled = true;
    closeBtn.appendChild(document.createElement("i"));
    var titleWrap = document.createElement("div");
    titleWrap.className = "title-label";
    titleWrap.appendChild(makeTopazLine("AmigaDOS", "#0055AA"));
    var backBtn = document.createElement("button");
    backBtn.type = "button";
    backBtn.className = "gadget to-back";
    backBtn.disabled = true;
    backBtn.innerHTML = '<i class="back"></i><i class="front"></i>';
    var frontBtn = document.createElement("button");
    frontBtn.type = "button";
    frontBtn.className = "gadget to-front";
    frontBtn.disabled = true;
    frontBtn.innerHTML = '<i class="back"></i><i class="front"></i>';
    bar.appendChild(closeBtn);
    bar.appendChild(titleWrap);
    bar.appendChild(backBtn);
    bar.appendChild(frontBtn);
    win.appendChild(bar);

    var frame = document.createElement("div");
    frame.className = "frame";
    var view = document.createElement("div");
    view.className = "view boot-cli-view";
    frame.appendChild(view);
    win.appendChild(frame);
    overlayEl.appendChild(win);

    var lines = [
      { delay: 0, text: "AmigaDOS (C) Copyright 1985-1988 Commodore-Amiga, Inc." },
      { delay: 480, text: "1> SetPatch" },
      { delay: 1050, text: "1> LoadWB" },
      { delay: 1620, text: "1> EndCLI >NIL:" }
    ];

    lines.forEach(function (entry) {
      addTimer(function () {
        if (!running) return;
        var row = document.createElement("div");
        row.className = "cli-line";
        row.appendChild(makeTopazLine(entry.text, "#FFFFFF"));
        view.appendChild(row);
      }, entry.delay);
    });

    addTimer(function () {
      if (running) finishRestart();
    }, 2200);
  }

  function finishRestart() {
    clearAll();
    clearOverlayRole();
    running = false;
    if (overlayEl) {
      overlayEl.hidden = true;
      overlayEl.className = "";
      overlayEl.innerHTML = "";
    }
    if (window.SCUMM.app.redraw) window.SCUMM.app.redraw();
  }

  function restart() {
    overlayEl = document.getElementById("boot-overlay");
    if (!overlayEl) return;

    clearAll();
    running = true;

    // Step 0: immediate state & storage wipe before animation starts
    if (window.SCUMM.app.hideReq) window.SCUMM.app.hideReq();
    if (window.SCUMM.clock && window.SCUMM.clock.stop) window.SCUMM.clock.stop();
    if (window.SCUMM.app.resetToClean) window.SCUMM.app.resetToClean();

    overlayEl.hidden = false;
    showGuruStep();
  }

  window.SCUMM = window.SCUMM || {};
  window.SCUMM.boot = {
    restart: restart,
    isRunning: function () { return running; }
  };
})();

