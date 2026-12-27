(() => {
  "use strict";

  const charts = window.HotdishCharts;
  const styles = { line: "Line", area: "Area", stacked: "Stacked area", bar: "Bar", value: "Single value" };
  const aggregates = { auto: "Automatic", average: "Average", sum: "Sum", min: "Minimum", max: "Maximum", last: "Latest" };
  const bounds = { min: "Y-axis minimum", max: "Y-axis maximum", warning: "Warning line", critical: "Critical line" };
  const escape = text => String(text ?? "").replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
  const color = (line, i, theme) => line.color || theme.series[(i + 1) % theme.series.length];

  function unitFor(stream) {
    if (stream.kind === "timestamp") return "s";
    if (stream.kind === "boolean") return "state";
    if (stream.kind === "counter") return stream.unit === "bytes" ? "bytes/s" : stream.unit === "number" ? "/s" : stream.unit;
    return stream.unit;
  }

  function format(value, unit, precision) {
    if (value == null) return "—";
    if (unit === "state") return value >= 0.5 ? "Up" : "Down";
    if (["bytes", "bytes/s", "bytes_per_second"].includes(unit)) return charts.unit(unit).format(value);
    const suffix = { number: "", percent: "%", rps: " req/s", "/s": "/s" };
    return Number(value.toFixed(precision)) + (Object.hasOwn(suffix, unit) ? suffix[unit] : " " + unit);
  }

  function withGaps({ points, step, to }, gap) {
    const rows = [];
    points.forEach(([ts, value], i) => {
      rows.push([ts, value]);
      const end = points[i + 1]?.[0] ?? to;
      if (end - ts <= 3 * step) return;
      if (gap === "break") rows.push([ts + step, null]);
      else for (let t = ts + step; t < end; t += step) rows.push([t, gap === "zero" ? 0 : value]);
    });
    return rows;
  }

  function draw(container, chart, streams, period, onZoom, machines = {}, previewCache) {
    const c = chart.config;
    const lines = c.lines.flatMap(line => {
      const stream = streams.find(s => s.id === line.id && !s.blocked);
      if (!stream) return [];
      const prefix = chart.source === "fleet/0" ? (machines[stream.source] || stream.source) + " · " : "";
      return [{ ...line, stream, label: line.label || prefix + stream.label }];
    });
    container.innerHTML = `<header data-grid-title class="d-flex align-items-center gap-2">
      <div class="flex-grow-1 overflow-hidden">
        <h2 class="h6 mb-1 text-truncate" title="${escape(c.title)}">${escape(c.title || "Untitled chart")}</h2>
        <div class="d-flex align-items-center gap-3 small overflow-x-auto text-nowrap" data-chart-legend></div>
      </div>
      ${chart.id ? `<button type="button" class="btn btn-sm btn-outline-secondary" data-action="edit-chart" data-id="${chart.id}" aria-label="Edit ${escape(c.title)}">Edit</button>` : ""}
    </header>
    <div class="chart" data-grid-plot></div>
    <div class="text-body-secondary small text-truncate pe-3" data-details></div>`;
    const node = container.querySelector("[data-grid-plot]");
    const details = container.querySelector("[data-details]");
    const legend = container.querySelector("[data-chart-legend]");
    const unit = c.unit || (lines.length ? unitFor(lines[0].stream) : "number");
    const precision = Math.max(...lines.map(l => l.stream.precision), lines.some(l => l.stream.kind === "counter") ? 2 : 0);
    const fmt = v => format(v, unit, precision);
    const size = () => ({ width: Math.max(120, node.clientWidth), height: onZoom ? Math.max(70, node.clientHeight) : 210 });
    const controller = new AbortController();
    const { signal } = controller;
    let rows = [], plot, pending = false;

    function paint() {
      const theme = charts.theme();
      const colors = lines.map((l, i) => color(l, i, theme));
      const latest = rows.map(r => r.points.at(-1)?.[1]);
      const marks = [["warning", "#bd8400"], ["critical", "#cf3853"]].filter(([key]) => Number.isFinite(c[key]));
      const [xs, ...cols] = charts.align(rows.map(row => withGaps(row, c.gap)));
      plot?.destroy();
      plot = null;
      node.replaceChildren();
      legend.innerHTML = lines.map((line, i) => `<span class="d-inline-flex align-items-center gap-1"><span class="chart__swatch" style="background-color:${colors[i]}"></span>${lines.length > 1 ? escape(line.label) : ""} <strong class="fw-medium">${escape(fmt(latest[i]))}</strong></span>`).join("");
      const cells = legend.querySelectorAll("strong");
      const notes = [styles[c.style], ...marks.map(([k]) => bounds[k] + " " + fmt(c[k]))];
      if (lines.length !== c.lines.length) notes.push("Some metrics unavailable");
      if (!period.has("from")) {
        const late = rows.filter(row => row.to - (row.points.at(-1)?.[0] ?? row.from) > row.step * 3);
        if (late.length) notes.push(late.length + " overdue");
      }
      if (lines.length === 1 && xs.length && unit !== "state") {
        const values = rows[0].points.map(p => p[1]);
        notes.push("Average " + fmt(values.reduce((sum, v) => sum + v, 0) / values.length), "Peak " + fmt(Math.max(...values)));
      }
      details.textContent = details.title = notes.join(" · ");
      if (!xs.length) {
        node.textContent = "No readings in this range.";
        return;
      }
      if (c.style === "value") {
        node.innerHTML = `<div class="d-flex flex-wrap gap-4 align-items-center h-100 overflow-auto">${lines.map((l, i) => {
          const level = marks.filter(([key]) => latest[i] >= c[key]).at(-1)?.[0];
          return `<div><span class="text-body-secondary">${escape(l.label)}</span>
            <div class="fs-2 fw-semibold ${level === "critical" ? "text-danger" : level ? "text-warning-emphasis" : ""}">${escape(fmt(latest[i]))}</div></div>`;
        }).join("")}</div>`;
        return;
      }
      const stacked = c.style === "stacked", bars = c.style === "bar";
      const totals = xs.map(() => 0);
      const data = stacked ? cols.map(col => {
        let last = null;
        return col.map((value, i) => {
          if (value !== undefined) last = value;
          return last == null ? null : (totals[i] += last);
        });
      }) : cols;
      const domain = data.flat().filter(Number.isFinite).concat(marks.map(([key]) => c[key]));
      const low = c.min ?? Math.min(0, ...domain);
      const high = c.max ?? Math.max(unit === "percent" ? 100 : 0, Math.max(...domain) * 1.1);
      const axis = { font: theme.font, stroke: theme.muted, ticks: { show: false }, gap: 6 };
      plot = new uPlot({
        ...size(), legend: { show: false }, padding: [8, 16, 0, 0],
        cursor: { drag: { x: !!onZoom, y: false, setScale: false } },
        scales: {
          x: { range: () => [Math.min(rows[0].from, xs[0]), Math.max(rows[0].to, xs.at(-1))] },
          y: { range: () => high > low ? [low, high] : c.max != null ? [high - 1, high] : [low, low + 1] }
        },
        axes: [
          { ...axis, grid: { show: false }, space: 90, values: charts.timeLabels },
          { ...axis, grid: { stroke: theme.grid }, size: 72, space: 36, values: (_, ticks) => ticks.map(v => format(v, unit, Math.max(2, precision))),
            ...(unit === "state" ? { splits: () => [0, 1] } : {}) }
        ],
        series: [{}, ...lines.map((l, i) => ({
          stroke: colors[i], width: bars ? 0 : 1.6,
          fill: bars ? colors[i] + "bc" : c.style === "area" || stacked ? colors[i] + "48" : null,
          points: { show: !bars && rows[i].points.length <= 15, size: 5 },
          ...(bars ? { paths: uPlot.paths.bars({ size: [0.8, 36] }) } : l.stream.kind === "boolean" ? { paths: uPlot.paths.stepped({ align: 1 }) } : {})
        }))],
        bands: stacked ? lines.slice(1).map((_, i) => ({ series: [i + 2, i + 1] })) : [],
        hooks: {
          draw: [u => {
            const { ctx, bbox } = u;
            ctx.save();
            ctx.setLineDash([5, 4]);
            marks.forEach(([key, stroke]) => {
              const y = u.valToPos(c[key], "y", true);
              if (y < bbox.top || y > bbox.top + bbox.height) return;
              ctx.strokeStyle = stroke;
              ctx.beginPath();
              ctx.moveTo(bbox.left, y);
              ctx.lineTo(bbox.left + bbox.width, y);
              ctx.stroke();
            });
            ctx.restore();
          }],
          setCursor: [u => {
            const idx = u.cursor.idx;
            cells.forEach((cell, i) => { cell.textContent = fmt(idx == null ? latest[i] : cols[i][idx]); });
            details.textContent = idx == null ? details.title : new Date(xs[idx] * 1000).toLocaleString();
          }],
          setSelect: [u => {
            if (!onZoom || u.select.width < 8) return;
            const from = Math.floor(u.posToVal(u.select.left, "x"));
            const to = Math.ceil(u.posToVal(u.select.left + u.select.width, "x"));
            requestAnimationFrame(() => onZoom(from, to));
          }]
        }
      }, [xs, ...data], node);
      if (onZoom) plot.over.ondblclick = () => onZoom();
    }

    async function refresh() {
      if (pending || signal.aborted) return;
      if (!lines.length) {
        node.textContent = c.lines.length ? "No available metrics." : "Select a metric to preview the chart.";
        return;
      }
      pending = true;
      try {
        const params = new URLSearchParams(period);
        params.set("agg", c.agg || "auto");
        rows = await Promise.all(lines.map(async line => {
          const path = `/monitoring/custom/points/${line.id}?${params}`;
          if (previewCache?.has(path)) return previewCache.get(path);
          const response = await fetch(path, { signal, redirect: "error" });
          if (!response.ok) throw new Error("Couldn’t load readings.");
          const row = await response.json();
          previewCache?.set(path, row);
          return row;
        }));
        if (!signal.aborted) paint();
      } catch {
        if (!signal.aborted) details.textContent = "Couldn’t load readings.";
      } finally {
        pending = false;
      }
    }

    const resize = new ResizeObserver(() => plot?.setSize(size()));
    resize.observe(node);
    const theme = new MutationObserver(() => { if (rows.length) paint(); });
    theme.observe(document.documentElement, { attributes: true, attributeFilter: ["data-bs-theme"] });
    refresh();
    return {
      refresh,
      csv: () => rows.flatMap((row, i) => row.points.map(([t, v]) => [new Date(t * 1000).toISOString(), c.title, lines[i].label, v, unit])),
      destroy() {
        controller.abort();
        resize.disconnect();
        theme.disconnect();
        plot?.destroy();
      }
    };
  }

  function edit(chart, streams, machines, save) {
    const c = chart.config || {};
    const fleet = chart.source === "fleet/0";
    const available = streams.filter(s => !s.blocked && (fleet || s.source === chart.source));
    const name = s => (fleet ? machines[s.source] + " · " : "") + s.label;
    const draft = new Map((c.lines || []).map(l => [l.id, { ...l }]));
    const select = (field, label, choices) => `<label class="col-sm-6"><span class="form-label d-block">${label}</span>
      <select class="form-select" name="${field}">${Object.entries(choices).map(([key, text]) =>
        `<option value="${key}" ${key === c[field] ? "selected" : ""}>${text}</option>`).join("")}</select></label>`;
    const check = (key, label) => `<label class="form-check form-switch"><input type="checkbox" name="${key}" class="form-check-input"
      ${(c[key] ?? (key === "visible")) ? "checked" : ""}>${label}</label>`;
    const dialog = document.createElement("div");
    dialog.className = "modal";
    dialog.tabIndex = -1;
    dialog.setAttribute("aria-labelledby", "metric-chart-editor");
    dialog.innerHTML = `<div class="modal-dialog modal-xl modal-dialog-scrollable">
      <form class="modal-content" novalidate>
        <div class="modal-header">
          <h2 id="metric-chart-editor" class="modal-title h5">${chart.id ? "Edit" : "Add"} ${fleet ? "comparison" : "chart"}</h2>
          <button type="button" class="btn-close" data-bs-dismiss="modal" aria-label="Close"></button>
        </div>
        <div class="modal-body"><div class="row g-4">
          <div class="col-lg-5">
            <label class="form-label" for="metric-chart-title">Chart title</label>
            <input class="form-control mb-2" id="metric-chart-title" name="title" maxlength="100" value="${escape(c.title)}" required>
            <nav class="nav nav-underline border-bottom mb-3" role="tablist">
              ${["Metrics", "Display", "Axes &amp; thresholds"].map((label, i) => `<button class="nav-link ${i === 0 ? "active" : ""}" type="button" role="tab" data-bs-toggle="tab" data-bs-target="#metric-pane-${i}">${label}</button>`).join("")}
            </nav>
            <div class="tab-content">
              <div class="tab-pane active" id="metric-pane-0">
                <input class="form-control mb-2" type="search" name="lookup" placeholder="Find a metric" aria-label="Find a metric">
                <div class="ratio ratio-4x3"><div class="list-group overflow-y-auto">
                  ${available.map(s => `<label class="list-group-item list-group-item-action d-flex align-items-center gap-2">
                    <input type="checkbox" class="form-check-input flex-shrink-0 mt-0" value="${s.id}" name="stream" ${draft.has(s.id) ? "checked" : ""}>
                    <span class="text-break">${escape(name(s))}<code class="d-block text-body-secondary small">${escape(s.name)}</code></span>
                    <span class="ms-auto small text-body-secondary">${escape(s.kind)}</span></label>`).join("")}
                </div></div>
                <p class="form-text">Choose up to six metrics. Change labels and colors in Display.</p>
              </div>
              <div class="tab-pane" id="metric-pane-1">
                <div class="row g-3">
                  ${select("agg", "Aggregation", aggregates)}
                  ${select("gap", "Missing readings", { break: "Leave a gap", zero: "Show zero", last: "Hold last value" })}
                  <label class="col-sm-6"><span class="form-label d-block">Display unit</span>
                    <input class="form-control" name="unit" list="metric-units" placeholder="First metric" maxlength="20" value="${escape(c.unit)}">
                    <datalist id="metric-units">${["number", "percent", "ms", "s", "bytes", "bytes/s", "rps"].map(u => `<option value="${u}">`).join("")}</datalist>
                  </label>
                  <label class="col-sm-6"><span class="form-label d-block">Default width</span>
                    <select class="form-select" name="width"><option value="half">Half width</option><option value="full" ${c.wide ? "selected" : ""}>Full width</option></select>
                  </label>
                </div>
                <h3 class="h6 mt-4">Series labels and colors</h3>
                <div data-lines></div>
              </div>
              <div class="tab-pane" id="metric-pane-2">
                <div class="row g-3">${Object.entries(bounds).map(([key, label]) => `<label class="col-6">
                  <span class="form-label d-block">${label}</span><input name="${key}" type="number" step="any" class="form-control"
                    placeholder="${["min", "max"].includes(key) ? "Auto" : "Off"}" value="${escape(c[key])}"></label>`).join("")}
                </div>
                <p class="form-text">Leave bounds blank for automatic scaling. To send notifications, set up an alert.</p>
              </div>
            </div>
          </div>
          <div class="col-lg-7">
            <div class="d-flex flex-wrap align-items-center gap-2 mb-3">
              <div class="btn-group btn-group-sm flex-wrap" role="group" aria-label="Chart type">
                ${Object.entries(styles).map(([key, label]) => `<input type="radio" class="btn-check" id="metric-style-${key}" name="style" value="${key}" ${key === (c.style || "line") ? "checked" : ""}>
                  <label class="btn btn-outline-secondary" for="metric-style-${key}">${label}</label>`).join("")}
              </div>
              <span class="small text-body-secondary ms-auto" data-span></span>
            </div>
            <div data-preview></div>
            <p class="small text-warning-emphasis mt-2" data-warning></p>
            <fieldset class="border-top pt-3 mt-3">
              <legend class="h5 float-none w-auto">Where to show it</legend>
              ${check("visible", fleet ? "Show on Compare machines" : "Show on Monitoring")}
              ${fleet ? "" : check("home", "Pin to the machine overview")}
              ${check("dash", "Pin to the main dashboard")}
            </fieldset>
          </div>
        </div></div>
        <div class="modal-footer">
          <div class="text-danger me-auto" role="alert"></div>
          <button class="btn btn-outline-secondary" type="button" data-bs-dismiss="modal">Cancel</button>
          <button class="btn btn-primary" type="submit">${chart.id ? "Save changes" : fleet ? "Create comparison" : "Create chart"}</button>
        </div>
      </form>
    </div>`;
    document.body.append(dialog);
    const modal = new bootstrap.Modal(dialog);
    const get = query => dialog.querySelector(query);
    const form = get("form");
    const error = get('[role="alert"]');
    const title = get('[name="title"]');
    const selected = () => available.filter(s => draft.has(s.id));
    const previewCache = new Map();
    let timer, preview;

    function lineInputs() {
      const theme = charts.theme();
      get("[data-lines]").innerHTML = selected().map((s, i) => {
        const line = draft.get(s.id);
        return `<div class="d-flex gap-2 mb-2">
          <input type="color" class="form-control form-control-color flex-shrink-0" data-line="${s.id}" name="color"
            aria-label="Color for ${escape(name(s))}" value="${color(line, i, theme)}">
          <input class="form-control" data-line="${s.id}" name="label" maxlength="100" placeholder="${escape(name(s))}"
            aria-label="Label for ${escape(name(s))}" value="${escape(line.label)}"></div>`;
      }).join("") || "Choose a metric first.";
    }

    function read() {
      const f = new FormData(form);
      const lines = selected().map(s => draft.get(s.id));
      const config = {
        lines, title: title.value.trim(), style: f.get("style"), unit: f.get("unit").trim(), agg: f.get("agg"), gap: f.get("gap"),
        wide: f.get("width") === "full", visible: f.has("visible"), home: f.has("home"), dash: f.has("dash")
      };
      for (const key of Object.keys(bounds)) config[key] = f.get(key) === "" ? null : Number(f.get(key));
      return config;
    }

    function refresh() {
      preview?.destroy();
      const config = read();
      const chosen = selected();
      const span = Math.max(3600, ...chosen.map(s => Math.max(4 * s.interval, s.ts ? Date.now() / 1000 - s.ts + 60 : 0)));
      const range = span <= 3600 ? "1h" : span <= 86400 ? "24h" : span <= 604800 ? "7d" : span <= 2592000 ? "30d" : "90d";
      get("[data-span]").textContent = "Last " + range;
      get("[data-warning]").textContent = new Set(chosen.map(unitFor)).size > 1 ? "These metrics use different units and will share one scale." : "";
      preview = draw(get("[data-preview]"), { source: chart.source, config }, available, new URLSearchParams({ range }), null, machines, previewCache);
    }

    form.oninput = e => {
      const { name, value, checked, dataset } = e.target;
      error.textContent = "";
      if (name === "lookup") {
        form.querySelectorAll(".list-group-item").forEach(item => item.classList.toggle("d-none", !item.textContent.toLowerCase().includes(value.toLowerCase())));
        return;
      }
      if (name === "stream") {
        const id = Number(value);
        if (checked && selected().length >= 6) {
          e.target.checked = false;
          error.textContent = "Choose up to six metrics.";
          return;
        }
        if (checked) draft.set(id, { id });
        else draft.delete(id);
        if (!title.value && checked) title.value = selected()[0].label.slice(0, 100);
        lineInputs();
      }
      if (dataset.line) draft.get(Number(dataset.line))[name] = value;
      if (["home", "dash", "visible", "width"].includes(name)) return;
      clearTimeout(timer);
      timer = setTimeout(refresh, 180);
    };

    form.onsubmit = async event => {
      event.preventDefault();
      const config = read();
      if (!config.title) return error.textContent = "Give the chart a title.";
      if (!config.lines.length) return error.textContent = "Choose a metric.";
      if (!form.checkValidity()) return error.textContent = "Check the values in Axes & thresholds.";
      if (config.min != null && config.max != null && config.min >= config.max) return error.textContent = "The maximum must exceed the minimum.";
      const submit = get('[type="submit"]');
      submit.disabled = true;
      try {
        await save(config);
        modal.hide();
      } catch (err) {
        error.textContent = err.message;
        submit.disabled = false;
      }
    };
    dialog.addEventListener("hidden.bs.modal", () => {
      clearTimeout(timer);
      preview?.destroy();
      modal.dispose();
      dialog.remove();
    });
    modal.show();
    title.focus();
    lineInputs();
    refresh();
  }

  window.MetricCharts = { draw, edit };
})();
