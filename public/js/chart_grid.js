(() => {
  "use strict";

  const mounted = new WeakMap();
  const phone = matchMedia("(max-width: 767.98px)");
  const clamp = (n, min, max) => Math.max(min, Math.min(max, n));
  const order = (a, b) => a.y - b.y || a.x - b.x;
  const overlaps = (a, b) => a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h;
  const stack = rows => {
    let y = 0;
    return rows.map(r => {
      const tile = { ...r, x: 0, w: 12, y };
      y += r.h;
      return tile;
    });
  };

  function load(key) {
    try {
      const saved = JSON.parse(localStorage.getItem(key));
      if (Array.isArray(saved)) return saved;
    } catch {}
    return [];
  }

  function arrange(tiles, saved, mobile) {
    const rows = [];
    const pending = new Map(tiles);
    for (const r of saved) {
      if (!pending.has(r?.id) || ![r.x, r.y, r.w, r.h].every(Number.isInteger)) continue;
      if (r.x < 0 || r.y < 0 || r.y > 10000 || r.w < 3 || r.x + r.w > 12 || r.h < 4 || r.h > 16) continue;
      if (rows.some(other => overlaps(other, r))) continue;
      rows.push(r);
      pending.delete(r.id);
    }
    const bottom = Array(12).fill(0);
    for (const r of rows.sort(order)) bottom.fill(r.y + r.h, r.x, r.x + r.w);
    for (const [id, tile] of pending) {
      const w = mobile || tile.hasAttribute("data-wide") ? 12 : 6;
      const left = Math.max(...bottom.slice(0, w));
      const right = Math.max(...bottom.slice(12 - w));
      const x = left <= right ? 0 : 12 - w;
      const y = Math.min(left, right);
      const h = tile.querySelector("[data-chart-totals]") ? 7 : 6;
      rows.push({ id, x, y, w, h });
      bottom.fill(y + h, x, x + w);
    }
    rows.sort(order);
    return mobile ? stack(rows) : rows;
  }

  function adjust(rows, id, resize, dx, dy, mobile, keyboard = false) {
    const r = rows.find(t => t.id === id);
    const next = { ...r };
    if (resize) {
      next.h = clamp(r.h + dy, 4, 16);
      if (!mobile) next.w = clamp(r.w + dx, 3, 12 - r.x);
    } else if (mobile) {
      const rest = rows.filter(t => t !== r);
      const edge = r.y + dy + (dy > 0 ? r.h : 0);
      const index = keyboard ? rows.indexOf(r) + dy : rest.filter(t => t.y + t.h / 2 < edge).length;
      rest.splice(Math.max(0, index), 0, r);
      return rest.indexOf(r) === rows.indexOf(r) ? rows : stack(rest);
    } else {
      next.x = clamp(r.x + dx, 0, 12 - r.w);
      next.y = clamp(r.y + dy, 0, Math.max(...rows.map(t => t.y + t.h)) + 3);
    }
    if (next.x === r.x && next.y === r.y && next.w === r.w && next.h === r.h) return rows;
    if (mobile) return stack(rows.map(t => t === r ? next : t));
    const swap = rows.find(t => t.x === next.x && t.y === next.y && t.w === r.w && t.h === r.h);
    if (!resize && swap) return rows.map(t => t === r ? { ...r, id: swap.id } : t === swap ? next : t);

    const bottom = Array(12).fill(0);
    const result = [next];
    for (const tile of rows) {
      if (tile === r) continue;
      const { x, w } = tile;
      const t = { ...tile, y: Math.max(tile.y, ...bottom.slice(x, x + w)) };
      if (overlaps(t, next)) t.y = next.y + next.h;
      bottom.fill(t.y + t.h, x, x + w);
      result.push(t);
    }
    return result.sort(order);
  }

  function prepare(tile) {
    const header = tile.querySelector("[data-grid-title]");
    const title = tile.dataset.title || header.querySelector("h2,h3,h4")?.textContent || "chart";
    tile.classList.add("d-flex", "flex-column", "position-relative", "border", "rounded", "bg-body", "p-2", "p-sm-3", "overflow-hidden");
    header.classList.remove("align-items-baseline");
    header.classList.add("chart-grid__title", "user-select-none", "align-items-center");
    tile.querySelector("[data-grid-plot]").classList.add("chart-grid__plot");
    const legend = tile.querySelector("[data-chart-legend]");
    if (legend) {
      legend.classList.remove("flex-wrap");
      legend.classList.add("overflow-x-auto", "text-nowrap", "mw-100");
    }
    const totals = tile.querySelector("[data-chart-totals]");
    if (totals && totals.parentElement === tile) {
      const wrap = document.createElement("div");
      wrap.className = "overflow-auto pe-3";
      totals.replaceWith(wrap);
      wrap.append(totals);
    }
    tile.querySelectorAll("[data-grip]").forEach(el => el.remove());
    for (const action of ["move", "resize"]) {
      const button = document.createElement("button");
      button.type = "button";
      button.className = `btn btn-sm btn-outline-secondary border-0 lh-1 p-1 chart-grid__${action}`;
      button.dataset.grip = action;
      button.title = `Drag to ${action} or use arrow keys`;
      button.setAttribute("aria-label", (action === "move" ? "Move " : "Resize ") + title);
      if (action === "move") {
        button.innerHTML = '<svg width="14" height="18" aria-hidden="true" stroke="currentColor" stroke-width="3" stroke-linecap="round" stroke-dasharray="0 6"><path d="M4 3v13m6-13v13"/></svg>';
        header.prepend(button);
      } else {
        button.classList.add("position-absolute", "bottom-0", "end-0");
        button.innerHTML = '<svg width="18" height="18" aria-hidden="true" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"><path d="M4 14l10-10m-4 10 4-4"/></svg>';
        tile.append(button);
      }
    }
  }

  function mount(root, key) {
    mounted.get(root)?.abort();
    const grid = root.querySelector("[data-grid]");
    const tools = root.querySelector("[data-grid-tools]");
    const tiles = new Map([...grid.querySelectorAll(":scope > [data-tile]")].map(tile => [tile.dataset.tile, tile]));
    const actions = tools.querySelector("[data-grid-actions]");
    tools.replaceChildren();
    if (!tiles.size) return;
    const controller = new AbortController();
    const { signal } = controller;
    mounted.set(root, controller);
    grid.classList.add("chart-grid", "d-grid");
    tiles.forEach(prepare);
    tools.classList.add("d-flex", "align-items-center", "justify-content-end", "flex-wrap", "gap-1", "bg-body", "py-2");
    tools.innerHTML = `<span class="small text-body-secondary me-auto" role="status"></span>
      <button type="button" class="btn btn-sm btn-outline-secondary" data-layout="edit">Edit layout</button>
      <button type="button" class="btn btn-sm btn-outline-secondary" data-layout="undo">Undo</button>
      <button type="button" class="btn btn-sm btn-outline-secondary" data-layout="reset">Reset layout</button>
      <button type="button" class="btn btn-sm btn-outline-secondary" data-layout="cancel">Cancel</button>
      <button type="button" class="btn btn-sm btn-primary" data-layout="save">Save layout</button>`;
    if (actions) tools.prepend(actions);
    const status = tools.querySelector("[role=status]");
    const undo = tools.querySelector("[data-layout=undo]");
    const storage = "hotdish.chart-grid." + key;
    let mobile, rows, saved, gesture;
    let editing = false;
    const history = [];

    function show(layout) {
      rows = layout;
      for (const { id, x, y, w, h } of rows) {
        const tile = tiles.get(id);
        tile.style.gridColumn = `${x + 1} / span ${w}`;
        tile.style.gridRow = `${y + 1} / span ${h}`;
      }
      undo.disabled = !history.length;
    }

    function edit(active) {
      editing = active;
      grid.classList.toggle("chart-grid--editing", active);
      grid.querySelectorAll("[data-grid-plot]").forEach(plot => plot.classList.toggle("pe-none", active));
      tools.classList.toggle("sticky-top", active);
      actions?.classList.toggle("d-none", active);
      tools.querySelectorAll("[data-layout]").forEach(btn => btn.hidden = active === (btn.dataset.layout === "edit"));
      status.textContent = active ? "Drag a title to move. Pull the corner to resize." : "";
      if (!active) history.length = 0;
    }

    function loadLayout() {
      mobile = phone.matches;
      const stored = load(storage + (mobile ? ".mobile" : ""));
      saved = arrange(tiles, mobile && !stored.length ? load(storage) : stored, mobile);
      edit(false);
      show(saved);
    }

    function commit(before, after) {
      if (before !== after) history.push(before);
      if (history.length > 50) history.shift();
      show(after);
    }

    function action(op) {
      if (gesture) return;
      if (op === "edit") {
        edit(true);
        grid.querySelector("[data-grip]").focus({ preventScroll: true });
      }
      if (op === "undo" && history.length) show(history.pop());
      if (op === "reset") commit(rows, arrange(tiles, [], mobile));
      if (op === "cancel") {
        edit(false);
        show(saved);
      }
      if (op === "save") {
        saved = rows;
        edit(false);
        try {
          localStorage.setItem(storage + (mobile ? ".mobile" : ""), JSON.stringify(rows));
          status.textContent = "Layout saved in this browser.";
        } catch {
          status.textContent = "Storage unavailable. Changes will last until reload.";
        }
      }
    }
    tools.addEventListener("click", e => action(e.target.dataset.layout), { signal });

    function update(g) {
      const dx = Math.round((g.x - g.startX) / g.column);
      const dy = Math.round((g.y - g.startY + scrollY - g.scroll) / g.row);
      if (dx === g.dx && dy === g.dy) return;
      g.dx = dx;
      g.dy = dy;
      show(adjust(g.before, g.id, g.resize, dx, dy, mobile));
      const r = rows.find(t => t.id === g.id);
      status.textContent = mobile ? `${r.h} rows` : `${r.w} × ${r.h} on a 12-column grid`;
    }

    function frame() {
      if (!grid.isConnected) return finish(true);
      const g = gesture;
      const speed = clamp(g.y - innerHeight + 48, 0, 15) - clamp(80 - g.y, 0, 15);
      if (speed) window.scrollBy({ top: speed, behavior: "instant" });
      update(g);
      g.frame = requestAnimationFrame(frame);
    }

    function finish(cancel) {
      const g = gesture;
      if (!g) return;
      gesture = null;
      cancelAnimationFrame(g.frame);
      if (g.grip.hasPointerCapture(g.pointer)) g.grip.releasePointerCapture(g.pointer);
      g.tile.classList.remove("border-primary", "shadow");
      if (cancel) show(g.before);
      else commit(g.before, rows);
      edit(true);
    }

    grid.addEventListener("pointerdown", e => {
      if (gesture || !e.isPrimary || e.button !== 0) return;
      const grip = e.target.closest("[data-grip]");
      if (!grip && (e.target.closest("a,button,input,select,textarea,[data-chart-legend]") || (!editing && e.pointerType === "touch"))) return;
      const handle = grip || e.target.closest("[data-grid-title]")?.querySelector("[data-grip=move]");
      if (!handle) return;
      e.preventDefault();
      edit(true);
      const tile = handle.closest("[data-tile]");
      const style = getComputedStyle(grid);
      const row = parseFloat(style.gridAutoRows) + parseFloat(style.rowGap);
      const column = (grid.clientWidth + parseFloat(style.columnGap)) / 12;
      gesture = { before: rows, id: tile.dataset.tile, resize: handle.dataset.grip === "resize", grip: handle, tile,
        row, column, pointer: e.pointerId, startX: e.clientX, startY: e.clientY, scroll: scrollY };
      tile.classList.add("border-primary", "shadow");
      handle.focus({ preventScroll: true });
      handle.setPointerCapture(e.pointerId);
    }, { signal });
    grid.addEventListener("pointermove", e => {
      if (gesture?.pointer !== e.pointerId) return;
      gesture.x = e.clientX;
      gesture.y = e.clientY;
      if (!gesture.frame) gesture.frame = requestAnimationFrame(frame);
    }, { signal });
    grid.addEventListener("pointerup", e => {
      if (gesture?.pointer !== e.pointerId) return;
      update({ ...gesture, x: e.clientX, y: e.clientY });
      finish(false);
    }, { signal });
    for (const event of ["lostpointercapture", "pointercancel"]) {
      grid.addEventListener(event, e => {
        if (gesture?.pointer === e.pointerId) finish(true);
      }, { signal });
    }

    root.addEventListener("keydown", e => {
      if (e.target.closest("input,select,textarea,[contenteditable]")) return;
      if (editing && e.key === "Escape") return gesture ? finish(true) : action("cancel");
      if (gesture) return;
      if (editing && (e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "z") {
        e.preventDefault();
        return action("undo");
      }
      const grip = e.target.closest("[data-grip]");
      if (!grip) return;
      if (e.key === "Enter" || e.key === " ") return edit(true);
      const delta = { ArrowLeft: [-1, 0], ArrowRight: [1, 0], ArrowUp: [0, -1], ArrowDown: [0, 1] }[e.key];
      if (!delta) return;
      e.preventDefault();
      edit(true);
      commit(rows, adjust(rows, grip.closest("[data-tile]").dataset.tile, grip.dataset.grip === "resize", ...delta, mobile, true));
      grip.scrollIntoView({ block: "nearest" });
    }, { signal });

    const observer = new ResizeObserver(() => {
      if (mobile !== phone.matches) {
        finish(true);
        loadLayout();
      }
    });
    observer.observe(grid);
    signal.addEventListener("abort", () => {
      finish(true);
      observer.disconnect();
    });
    loadLayout();
  }

  window.HotdishGrid = { mount };
})();
