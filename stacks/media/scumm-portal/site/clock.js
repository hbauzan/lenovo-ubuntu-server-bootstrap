// scumm-portal — Workbench 1.3 Clock Utility (Analog pixel-perfect + Digital Topaz)
(function () {
  "use strict";

  var U = 2;
  var GLYPH_W = 8;
  var GLYPH_H = 16;
  var MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
  var timer = 0;
  var canvas = null;
  var currentRec = null;
  var lastTitle = "";

  function pad2(n) {
    return n < 10 ? "0" + n : String(n);
  }

  function amigaDate(d) {
    return pad2(d.getDate()) + "-" + MONTHS[d.getMonth()] + "-" + pad2(d.getFullYear() % 100);
  }

  function plot(ctx, x, y, size, color) {
    ctx.fillStyle = color;
    ctx.fillRect(Math.round(x) * size, Math.round(y) * size, size, size);
  }

  function drawLinePx(ctx, x0, y0, x1, y1, thickness, size, color) {
    x0 = Math.round(x0);
    y0 = Math.round(y0);
    x1 = Math.round(x1);
    y1 = Math.round(y1);
    var dx = Math.abs(x1 - x0);
    var dy = -Math.abs(y1 - y0);
    var sx = x0 < x1 ? 1 : -1;
    var sy = y0 < y1 ? 1 : -1;
    var err = dx + dy;
    var half = Math.floor(thickness / 2);
    ctx.fillStyle = color;
    while (true) {
      ctx.fillRect((x0 - half) * size, (y0 - half) * size, thickness * size, thickness * size);
      if (x0 === x1 && y0 === y1) break;
      var e2 = 2 * err;
      if (e2 >= dy) { err += dy; x0 += sx; }
      if (e2 <= dx) { err += dx; y0 += sy; }
    }
  }

  function drawCirclePx(ctx, cx, cy, r, thickness, size, color) {
    var steps = Math.max(48, Math.round(r * 6.5));
    for (var i = 0; i < steps; i++) {
      var a = (i / steps) * Math.PI * 2;
      var x = Math.round(cx + Math.cos(a) * r);
      var y = Math.round(cy + Math.sin(a) * r);
      if (thickness <= 1) {
        plot(ctx, x, y, size, color);
      } else {
        var half = Math.floor(thickness / 2);
        ctx.fillStyle = color;
        ctx.fillRect((x - half) * size, (y - half) * size, thickness * size, thickness * size);
      }
    }
  }

  function updateClockTitle(rec, now) {
    var nextTitle = rec.w >= 184 ? "Clock " + amigaDate(now) : "Clock";
    if (nextTitle !== lastTitle) {
      lastTitle = nextTitle;
      window.SCUMM.wm.setTitle(rec.id, nextTitle);
    }
  }

  function drawAnalog(ctx, cw, ch, pxSize, now, showSeconds) {
    var cx = Math.floor(cw / 2);
    var cy = Math.floor(ch / 2);
    var r = Math.max(16, Math.floor(Math.min(cw, ch) / 2) - 5);

    // Classic WB 1.3 clock bezel: black outer ring + crisp white dial ring on #0055AA
    drawCirclePx(ctx, cx, cy, r + 1, 2, pxSize, "#000000");
    drawCirclePx(ctx, cx, cy, r, 2, pxSize, "#FFFFFF");

    // 12 hour marks
    for (var h = 0; h < 12; h++) {
      var ang = (h / 12) * Math.PI * 2 - Math.PI / 2;
      var inner = (h % 3 === 0) ? r - 5 : r - 3;
      var outer = r - 2;
      var x0 = cx + Math.cos(ang) * inner;
      var y0 = cy + Math.sin(ang) * inner;
      var x1 = cx + Math.cos(ang) * outer;
      var y1 = cy + Math.sin(ang) * outer;
      drawLinePx(ctx, x0, y0, x1, y1, (h % 3 === 0) ? 2 : 1, pxSize, "#FFFFFF");
    }

    var sec = now.getSeconds();
    var min = now.getMinutes() + sec / 60;
    var hr = (now.getHours() % 12) + min / 60;

    var hrAng = (hr / 12) * Math.PI * 2 - Math.PI / 2;
    var minAng = (min / 60) * Math.PI * 2 - Math.PI / 2;
    var secAng = (sec / 60) * Math.PI * 2 - Math.PI / 2;

    var hrLen = Math.max(8, Math.round(r * 0.54));
    var minLen = Math.max(12, Math.round(r * 0.78));
    var secLen = Math.max(12, Math.round(r * 0.84));

    // Drop shadow (#000000) + thick white (#FFFFFF) hour & minute hands
    drawLinePx(ctx, cx + 1, cy + 1, cx + 1 + Math.cos(hrAng) * hrLen, cy + 1 + Math.sin(hrAng) * hrLen, 3, pxSize, "#000000");
    drawLinePx(ctx, cx, cy, cx + Math.cos(hrAng) * hrLen, cy + Math.sin(hrAng) * hrLen, 3, pxSize, "#FFFFFF");

    drawLinePx(ctx, cx + 1, cy + 1, cx + 1 + Math.cos(minAng) * minLen, cy + 1 + Math.sin(minAng) * minLen, 2, pxSize, "#000000");
    drawLinePx(ctx, cx, cy, cx + Math.cos(minAng) * minLen, cy + Math.sin(minAng) * minLen, 2, pxSize, "#FFFFFF");

    // Orange (#FF8800) second hand ticking live
    if (showSeconds) {
      drawLinePx(ctx, cx, cy, cx + Math.cos(secAng) * secLen, cy + Math.sin(secAng) * secLen, 1, pxSize, "#FF8800");
    }

    // Center hub
    ctx.fillStyle = "#000000";
    ctx.fillRect((cx - 2) * pxSize, (cy - 2) * pxSize, 4 * pxSize, 4 * pxSize);
    ctx.fillStyle = "#FF8800";
    ctx.fillRect((cx - 1) * pxSize, (cy - 1) * pxSize, 2 * pxSize, 2 * pxSize);
  }

  function blitTopazString(ctx, atlas, str, xPx, yPx, scale, color) {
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

  function drawDigital(ctx, cw, ch, ratio, now, showSeconds) {
    var app = window.SCUMM.app;
    var atlas = app.getAtlas ? app.getAtlas() : null;
    var timeStr = pad2(now.getHours()) + ":" + pad2(now.getMinutes()) + (showSeconds ? ":" + pad2(now.getSeconds()) : "");
    var dateStr = amigaDate(now);

    var wDev = cw * U * ratio;
    var hDev = ch * U * ratio;
    // Choose crisp integer multiplier of Topaz (8x16) that fits comfortably
    var mult = Math.floor((wDev * 0.86) / (timeStr.length * GLYPH_W));
    mult = Math.max(1, Math.min(6, mult));
    if (mult * GLYPH_H > hDev * 0.55) {
      mult = Math.max(1, Math.floor((hDev * 0.55) / GLYPH_H));
    }
    var tw = timeStr.length * GLYPH_W * mult;
    var th = GLYPH_H * mult;

    var boxPadX = 6 * U * ratio;
    var boxPadY = 5 * U * ratio;
    var boxW = Math.min(wDev - 4 * U * ratio, tw + boxPadX * 2);
    var boxH = Math.min(hDev - 4 * U * ratio, th + boxPadY * 2);
    var bx = Math.round((wDev - boxW) / 2);
    var by = Math.round((hDev - boxH) / 2) - Math.round(6 * U * ratio);
    if (by < 2 * U * ratio) by = Math.round((hDev - boxH) / 2);

    // Classic WB 1.3 digital clock panel
    var border = U * ratio;
    ctx.fillStyle = "#000000";
    ctx.fillRect(bx - border, by - border, boxW + border * 2, boxH + border * 2);
    ctx.fillStyle = "#FFFFFF";
    ctx.fillRect(bx, by, boxW, boxH);
    ctx.fillStyle = "#0055AA";
    ctx.fillRect(bx + border, by + border, Math.max(0, boxW - border * 2), Math.max(0, boxH - border * 2));

    var tx = Math.round((wDev - tw) / 2);
    var ty = Math.round(by + (boxH - th) / 2);
    if (showSeconds) {
      var hm = timeStr.slice(0, 6);
      var ss = timeStr.slice(6);
      blitTopazString(ctx, atlas, hm, tx, ty, mult, "#FFFFFF");
      blitTopazString(ctx, atlas, ss, tx + hm.length * GLYPH_W * mult, ty, mult, "#FF8800");
    } else {
      blitTopazString(ctx, atlas, timeStr, tx, ty, mult, "#FFFFFF");
    }

    var dMult = U * ratio;
    var dw = dateStr.length * GLYPH_W * dMult;
    var dh = GLYPH_H * dMult;
    var dy = by + boxH + 4 * U * ratio;
    if (dy + dh <= hDev - 2 * U * ratio && dw <= wDev - 4 * U * ratio) {
      blitTopazString(ctx, atlas, dateStr, Math.round((wDev - dw) / 2), dy, dMult, "#FFFFFF");
    }
  }

  function render(rec) {
    if (rec) currentRec = rec;
    if (!currentRec || !currentRec.open) return;
    if (!canvas) {
      canvas = document.createElement("canvas");
      canvas.className = "clock-canvas";
      currentRec.view.innerHTML = "";
      currentRec.view.appendChild(canvas);
    }
    var view = currentRec.view;
    var cw = Math.max(40, Math.floor(view.clientWidth / U));
    var ch = Math.max(40, Math.floor(view.clientHeight / U));
    var ratio = window.SCUMM.app.dpr();
    var cssW = cw * U;
    var cssH = ch * U;
    if (canvas.width !== cssW * ratio || canvas.height !== cssH * ratio) {
      canvas.width = cssW * ratio;
      canvas.height = cssH * ratio;
      canvas.style.width = cssW + "px";
      canvas.style.height = cssH + "px";
    }
    var ctx = canvas.getContext("2d", { willReadFrequently: true });
    ctx.imageSmoothingEnabled = false;
    ctx.fillStyle = "#0055AA";
    ctx.fillRect(0, 0, canvas.width, canvas.height);

    var now = new Date();
    var state = window.SCUMM.app.getClockState();
    updateClockTitle(currentRec, now);
    if (state.mode === "digital") {
      drawDigital(ctx, cw, ch, ratio, now, state.seconds);
    } else {
      drawAnalog(ctx, cw, ch, U * ratio, now, state.seconds);
    }
  }

  function start(rec) {
    currentRec = rec;
    lastTitle = "";
    render(rec);
    if (!timer) {
      timer = setInterval(function () {
        if (currentRec && currentRec.open) render(currentRec);
        else stop();
      }, 1000);
    }
  }

  function stop() {
    if (timer) {
      clearInterval(timer);
      timer = 0;
    }
  }

  window.SCUMM = window.SCUMM || {};
  window.SCUMM.clock = {
    start: start,
    stop: stop,
    render: render
  };
})();

