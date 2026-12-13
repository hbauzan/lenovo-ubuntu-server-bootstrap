// scumm-portal — Multi-Window Manager Workbench 1.3 (strict focus vs Z-order)
(function () {
  "use strict";

  var U = 2;
  var windows = {};
  var order = [];
  var activeWinId = null;
  var screenBehind = false;
  var deskEl = null;
  var hooks = {
    onFocusChange: null,
    onMutate: null,
    onClearSel: null,
    getContentSize: null,
    paintText: null
  };

  function px(n) { return (n * U) + "px"; }

  function createEl(tag, cls) {
    var el = document.createElement(tag);
    if (cls) el.className = cls;
    return el;
  }

  function makeGadget(cls, label, hasTwoBoxes) {
    var btn = createEl("button", "gadget " + cls);
    btn.type = "button";
    btn.setAttribute("aria-label", label);
    if (hasTwoBoxes) {
      btn.appendChild(createEl("i", "back"));
      btn.appendChild(createEl("i", "front"));
    } else {
      btn.appendChild(createEl("i"));
    }
    return btn;
  }

  function makeTextSpan(text, ink) {
    var span = createEl("span", "t");
    span.dataset.ink = ink;
    var raw = createEl("span", "raw");
    raw.textContent = text;
    span.appendChild(raw);
    return span;
  }

  function applyGeom(rec) {
    rec.el.style.left = px(rec.x);
    rec.el.style.top = px(rec.y);
    rec.el.style.width = px(rec.w);
    rec.el.style.height = px(rec.h);
  }

  function normalizeZ() {
    order.forEach(function (id, idx) {
      var rec = windows[id];
      if (!rec) return;
      rec.z = 2 + idx;
      rec.el.style.zIndex = String(rec.z);
    });
  }

  function openWindowsInOrder() {
    var list = [];
    order.forEach(function (id) {
      var rec = windows[id];
      if (rec && rec.open) list.push(rec);
    });
    return list;
  }

  function topOpenWindow() {
    var list = openWindowsInOrder();
    return list.length ? list[list.length - 1] : null;
  }

  function focusWindow(id) {
    var next = id && windows[id] && windows[id].open ? id : null;
    if (activeWinId === next) return;
    activeWinId = next;
    order.forEach(function (wid) {
      var rec = windows[wid];
      if (rec) rec.el.classList.toggle("active", wid === activeWinId);
    });
    if (hooks.onFocusChange) hooks.onFocusChange(activeWinId);
  }

  function layoutPot(pot, trough, content, view, scroll, vertical) {
    var span = vertical ? trough.clientHeight : trough.clientWidth;
    var maxScroll = Math.max(0, content - view);
    var knob = maxScroll <= 0 || view <= 0 ? span : Math.max(12 * U, Math.round(span * (view / content)));
    if (knob > span) knob = span;
    var travel = Math.max(0, span - knob);
    var pos = maxScroll ? Math.round((scroll / maxScroll) * travel) : 0;
    if (vertical) {
      pot.style.top = pos + "px";
      pot.style.height = knob + "px";
    } else {
      pot.style.left = pos + "px";
      pot.style.width = knob + "px";
    }
    pot.dataset.travel = String(travel);
    pot.dataset.max = String(maxScroll);
    pot.dataset.knob = String(knob);
  }

  function updateScroll(rec) {
    if (!rec || !rec.open || rec.el.hidden) return;
    if (!rec.scrollable) return;
    var content = hooks.getContentSize ? hooks.getContentSize(rec.id) : { w: 0, h: 0 };
    var viewW = rec.view.clientWidth / U;
    var viewH = rec.view.clientHeight / U;
    var maxX = Math.max(0, content.w - viewW);
    var maxY = Math.max(0, content.h - viewH);
    if (rec.scrollX > maxX) rec.scrollX = maxX;
    if (rec.scrollY > maxY) rec.scrollY = maxY;
    if (rec.scrollX < 0) rec.scrollX = 0;
    if (rec.scrollY < 0) rec.scrollY = 0;
    rec.layer.style.transform = "translate(" + px(-rec.scrollX) + "," + px(-rec.scrollY) + ")";
    layoutPot(rec.vpot, rec.vscroll, content.h, viewH, rec.scrollY, true);
    layoutPot(rec.hpot, rec.hscroll, content.w, viewW, rec.scrollX, false);
  }

  function updateAllScrolls() {
    order.forEach(function (id) {
      var rec = windows[id];
      if (!rec || !rec.open) return;
      updateScroll(rec);
      if (rec.onResize) rec.onResize(rec);
    });
  }

  function moveInOrder(id, toTop) {
    var idx = order.indexOf(id);
    if (idx === -1) return;
    order.splice(idx, 1);
    if (toTop) order.push(id);
    else order.unshift(id);
    normalizeZ();
  }

  function setScreenBehind(flag) {
    screenBehind = !!flag;
    if (deskEl) deskEl.classList.toggle("peek", screenBehind);
    if (screenBehind) focusWindow(null);
  }

  function toFront(id, quiet) {
    var rec = windows[id];
    if (!rec || !rec.open) return;
    setScreenBehind(false);
    moveInOrder(id, true);
    focusWindow(id);
    if (!quiet && hooks.onMutate) hooks.onMutate();
  }

  function toBack(id, quiet) {
    var rec = windows[id];
    if (!rec || !rec.open) return;
    moveInOrder(id, false);
    var top = topOpenWindow();
    focusWindow(top ? top.id : null);
    if (!quiet && hooks.onMutate) hooks.onMutate();
  }

  function openWindow(id, quiet) {
    var rec = windows[id];
    if (!rec) return null;
    setScreenBehind(false);
    var wasOpen = rec.open;
    rec.open = true;
    rec.el.hidden = false;
    applyGeom(rec);
    moveInOrder(id, true);
    focusWindow(id);
    if (!wasOpen && rec.onOpen) rec.onOpen(rec);
    requestAnimationFrame(function () {
      updateScroll(rec);
      if (rec.onResize) rec.onResize(rec);
    });
    if (!quiet && hooks.onMutate) hooks.onMutate();
    return rec;
  }

  function closeWindow(id, quiet) {
    var rec = windows[id];
    if (!rec || !rec.open) return;
    rec.open = false;
    rec.el.hidden = true;
    rec.el.classList.remove("active");
    if (hooks.onClearSel) hooks.onClearSel(id);
    if (rec.onClose) rec.onClose(rec);
    if (activeWinId === id) {
      var top = topOpenWindow();
      activeWinId = null;
      focusWindow(top ? top.id : null);
    }
    if (!quiet && hooks.onMutate) hooks.onMutate();
  }

  function closeAll(quiet) {
    setScreenBehind(false);
    order.forEach(function (id) {
      var rec = windows[id];
      if (!rec) return;
      rec.open = false;
      rec.el.hidden = true;
      rec.el.classList.remove("active");
      if (rec.onClose) rec.onClose(rec);
    });
    activeWinId = null;
    if (hooks.onFocusChange) hooks.onFocusChange(null);
    if (!quiet && hooks.onMutate) hooks.onMutate();
  }

  function resetGeoms() {
    order.forEach(function (id) {
      var rec = windows[id];
      if (!rec) return;
      rec.x = rec.defaultGeom.x;
      rec.y = rec.defaultGeom.y;
      rec.w = rec.defaultGeom.w;
      rec.h = rec.defaultGeom.h;
      rec.scrollX = 0;
      rec.scrollY = 0;
      applyGeom(rec);
    });
  }

  function toggleScreenDepth() {
    var open = openWindowsInOrder();
    if (!open.length) return;
    if (screenBehind) {
      setScreenBehind(false);
      var top = topOpenWindow();
      focusWindow(top ? top.id : null);
    } else {
      setScreenBehind(true);
    }
  }

  function setTitle(id, text) {
    var rec = windows[id];
    if (!rec || !rec.titleSpan) return;
    var raw = rec.titleSpan.querySelector(".raw");
    if (raw) raw.textContent = text;
    var tc = rec.titleSpan.querySelector("canvas.tx");
    if (tc) {
      tc.dataset.text = text;
      if (hooks.paintText) hooks.paintText(tc);
    }
  }

  // Single unified drag/resize/scroll handlers (shared by all windows)
  function startDragWindow(e, rec) {
    var sx = e.clientX;
    var sy = e.clientY;
    var ox = rec.x;
    var oy = rec.y;
    var moved = false;
    function move(ev) {
      var dx = Math.round((ev.clientX - sx) / U);
      var dy = Math.round((ev.clientY - sy) / U);
      if (dx || dy) moved = true;
      var maxX = Math.max(0, Math.floor(deskEl.clientWidth / U) - 48);
      var maxY = Math.max(0, Math.floor(deskEl.clientHeight / U) - 20);
      rec.x = Math.max(0, Math.min(maxX, ox + dx));
      rec.y = Math.max(0, Math.min(maxY, oy + dy));
      rec.el.style.left = px(rec.x);
      rec.el.style.top = px(rec.y);
    }
    function up() {
      window.removeEventListener("pointermove", move);
      window.removeEventListener("pointerup", up);
      if (moved && hooks.onMutate) hooks.onMutate();
    }
    window.addEventListener("pointermove", move);
    window.addEventListener("pointerup", up);
  }

  function startResizeWindow(e, rec) {
    var sx = e.clientX;
    var sy = e.clientY;
    var ow = rec.w;
    var oh = rec.h;
    var changed = false;
    function move(ev) {
      var nw = Math.max(rec.minW, ow + Math.round((ev.clientX - sx) / U));
      var nh = Math.max(rec.minH, oh + Math.round((ev.clientY - sy) / U));
      if (nw !== rec.w || nh !== rec.h) changed = true;
      rec.w = nw;
      rec.h = nh;
      rec.el.style.width = px(rec.w);
      rec.el.style.height = px(rec.h);
      updateScroll(rec);
      if (rec.onResize) rec.onResize(rec);
    }
    function up() {
      window.removeEventListener("pointermove", move);
      window.removeEventListener("pointerup", up);
      if (changed && hooks.onMutate) hooks.onMutate();
    }
    window.addEventListener("pointermove", move);
    window.addEventListener("pointerup", up);
  }

  function startDragPot(e, rec, pot, vertical) {
    var travel = parseFloat(pot.dataset.travel || "0");
    var maxScroll = parseFloat(pot.dataset.max || "0");
    if (travel <= 0 || maxScroll <= 0) return;
    var start = vertical ? e.clientY : e.clientX;
    var origin = vertical ? rec.scrollY : rec.scrollX;
    function move(ev) {
      var delta = (vertical ? ev.clientY : ev.clientX) - start;
      var next = Math.max(0, Math.min(maxScroll, origin + (delta / travel) * maxScroll));
      if (vertical) rec.scrollY = next;
      else rec.scrollX = next;
      updateScroll(rec);
    }
    function up() {
      window.removeEventListener("pointermove", move);
      window.removeEventListener("pointerup", up);
    }
    window.addEventListener("pointermove", move);
    window.addEventListener("pointerup", up);
  }

  function pageTrough(e, rec, vertical) {
    var page = (vertical ? rec.view.clientHeight : rec.view.clientWidth) / U;
    var pot = vertical ? rec.vpot : rec.hpot;
    var rect = pot.getBoundingClientRect();
    var before = vertical ? e.clientY < rect.top : e.clientX < rect.left;
    if (vertical) rec.scrollY += before ? -page : page;
    else rec.scrollX += before ? -page : page;
    updateScroll(rec);
  }

  function bindDelegatedEvents() {
    deskEl.addEventListener("pointerdown", function (e) {
      if (e.button !== 0) return;
      var winEl = e.target.closest(".win");
      if (!winEl) {
        if (!e.target.closest(".icon")) {
          focusWindow(null);
          if (hooks.onClearSel) hooks.onClearSel("desk");
        }
        return;
      }
      var rec = windows[winEl.dataset.winId];
      if (!rec) return;

      // Gadget buttons handle click without breaking focus rules
      if (e.target.closest(".gadget")) return;

      // Focus window on ANY interior click WITHOUT changing Z-index (strict WB 1.3)
      focusWindow(rec.id);

      if (e.target.closest(".titlebar")) {
        e.preventDefault();
        startDragWindow(e, rec);
        return;
      }
      if (e.target.closest(".size")) {
        e.preventDefault();
        e.stopPropagation();
        startResizeWindow(e, rec);
        return;
      }
      var pot = e.target.closest(".pot");
      if (pot) {
        e.preventDefault();
        e.stopPropagation();
        startDragPot(e, rec, pot, !!pot.closest(".vscroller"));
        return;
      }
      var trough = e.target.closest(".vscroller, .hscroller");
      if (trough) {
        e.preventDefault();
        pageTrough(e, rec, trough.classList.contains("vscroller"));
        return;
      }
      if (!e.target.closest(".icon") && hooks.onClearSel) {
        hooks.onClearSel(rec.id);
      }
    });

    deskEl.addEventListener("click", function (e) {
      var gadget = e.target.closest(".win .gadget");
      if (!gadget) return;
      var winEl = gadget.closest(".win");
      var rec = winEl && windows[winEl.dataset.winId];
      if (!rec) return;
      e.stopPropagation();
      if (gadget.classList.contains("close")) closeWindow(rec.id);
      else if (gadget.classList.contains("to-back")) toBack(rec.id);
      else if (gadget.classList.contains("to-front")) toFront(rec.id);
    });

    window.addEventListener("resize", updateAllScrolls);
  }

  function init(desk, cfgHooks) {
    deskEl = desk;
    if (cfgHooks) {
      Object.keys(cfgHooks).forEach(function (k) { hooks[k] = cfgHooks[k]; });
    }
    bindDelegatedEvents();
  }

  function registerWindow(cfg) {
    var el = createEl("section", "win");
    el.dataset.winId = cfg.id;
    el.hidden = true;

    var titlebar = createEl("div", "titlebar");
    titlebar.appendChild(makeGadget("close", "Close", false));
    var titleLabel = createEl("div", "title-label");
    var titleSpan = makeTextSpan(cfg.title, "#0055AA");
    titleLabel.appendChild(titleSpan);
    titlebar.appendChild(titleLabel);
    titlebar.appendChild(makeGadget("to-back", "To Back", true));
    titlebar.appendChild(makeGadget("to-front", "To Front", true));
    el.appendChild(titlebar);

    var frame = createEl("div", "frame");
    var view = createEl("div", "view");
    var layer = createEl("div", "layer");
    view.appendChild(layer);
    frame.appendChild(view);

    var vscroll = createEl("div", "vscroller");
    var vpot = createEl("div", "pot");
    vscroll.appendChild(vpot);
    frame.appendChild(vscroll);
    el.appendChild(frame);

    var bottom = createEl("div", "bottom");
    var hscroll = createEl("div", "hscroller");
    var hpot = createEl("div", "pot");
    hscroll.appendChild(hpot);
    bottom.appendChild(hscroll);
    var sizer = createEl("button", "size");
    sizer.type = "button";
    sizer.setAttribute("aria-label", "Size");
    bottom.appendChild(sizer);
    el.appendChild(bottom);

    deskEl.appendChild(el);

    var g = cfg.defaultGeom;
    var rec = {
      id: cfg.id,
      title: cfg.title,
      defaultGeom: { x: g.x, y: g.y, w: g.w, h: g.h },
      minW: cfg.minW || 160,
      minH: cfg.minH || 100,
      scrollable: cfg.scrollable !== false,
      open: false,
      x: g.x,
      y: g.y,
      w: g.w,
      h: g.h,
      z: 2 + order.length,
      scrollX: 0,
      scrollY: 0,
      el: el,
      view: view,
      layer: layer,
      vscroll: vscroll,
      vpot: vpot,
      hscroll: hscroll,
      hpot: hpot,
      titleSpan: titleSpan,
      onOpen: cfg.onOpen || null,
      onClose: cfg.onClose || null,
      onResize: cfg.onResize || null
    };
    windows[cfg.id] = rec;
    order.push(cfg.id);
    applyGeom(rec);
    normalizeZ();
    return rec;
  }

  function exportState() {
    var out = {};
    order.forEach(function (id, idx) {
      var rec = windows[id];
      out[id] = {
        open: !!rec.open,
        x: rec.x,
        y: rec.y,
        w: rec.w,
        h: rec.h,
        z: idx
      };
    });
    return { activeWinId: activeWinId, windows: out };
  }

  function restoreState(snap) {
    if (!snap || !snap.windows) return;
    var ranked = order.slice().sort(function (a, b) {
      var za = snap.windows[a] && typeof snap.windows[a].z === "number" ? snap.windows[a].z : 0;
      var zb = snap.windows[b] && typeof snap.windows[b].z === "number" ? snap.windows[b].z : 0;
      return za - zb;
    });
    order = ranked;
    order.forEach(function (id) {
      var rec = windows[id];
      var s = snap.windows[id];
      if (!rec || !s) return;
      if (typeof s.x === "number" && isFinite(s.x) && s.x >= 0) rec.x = Math.round(s.x);
      if (typeof s.y === "number" && isFinite(s.y) && s.y >= 0) rec.y = Math.round(s.y);
      if (typeof s.w === "number" && isFinite(s.w)) rec.w = Math.max(rec.minW, Math.round(s.w));
      if (typeof s.h === "number" && isFinite(s.h)) rec.h = Math.max(rec.minH, Math.round(s.h));
      rec.open = !!s.open;
      rec.el.hidden = !rec.open;
      applyGeom(rec);
      if (rec.open && rec.onOpen) rec.onOpen(rec);
    });
    normalizeZ();
    var targetActive = snap.activeWinId && windows[snap.activeWinId] && windows[snap.activeWinId].open
      ? snap.activeWinId
      : (topOpenWindow() ? topOpenWindow().id : null);
    activeWinId = null;
    focusWindow(targetActive);
    requestAnimationFrame(updateAllScrolls);
  }

  window.SCUMM = window.SCUMM || {};
  window.SCUMM.wm = {
    init: init,
    registerWindow: registerWindow,
    getWindow: function (id) { return windows[id] || null; },
    getActiveId: function () { return activeWinId; },
    getAll: function () { return order.map(function (id) { return windows[id]; }); },
    openWindow: openWindow,
    closeWindow: closeWindow,
    closeAll: closeAll,
    resetGeoms: resetGeoms,
    focusWindow: focusWindow,
    toFront: toFront,
    toBack: toBack,
    toggleScreenDepth: toggleScreenDepth,
    updateScroll: updateScroll,
    updateAllScrolls: updateAllScrolls,
    setTitle: setTitle,
    exportState: exportState,
    restoreState: restoreState
  };
})();

