(() => {
  "use strict";

  document.querySelectorAll("[data-system-grid]").forEach(root => HotdishGrid.mount(root, root.dataset.systemGrid + "/system"));
  const root = document.querySelector("[data-metrics]");
  if (!root) return;

  const {metrics: source, view} = root.dataset;
  const fleet = source === "fleet/0";
  const managing = view === "manage";
  const base = "/monitoring/custom/";
  const url = base + source;
  const panel = document.querySelector("[data-vm-charts], [data-monitoring=host]");
  const tabs = fleet ? {machines: "Machines", compare: "Compare machines", charts: "Charts"} :
    {overview: "Overview", charts: "Charts", metrics: "Metrics", keys: "Reporting keys", alerts: "Alerts", log: "Report log", settings: "Settings"};
  const esc = value => String(value ?? "").replace(/[&<>"']/g, c => ({"&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;"})[c]);
  const date = ts => ts ? new Date(ts * 1000).toLocaleString() : "Never";
  const btn = (op, label, id = "", style = "outline-secondary") =>
    `<button type="button" class="btn btn-sm btn-${style}" data-action="${op}" data-id="${id}">${label}</button>`;
  const link = (href, label) => `<a href="${esc(href)}">${esc(label)}</a>`;
  const muted = text => `<div class="small text-body-secondary">${esc(text)}</div>`;
  const table = (heads, rows, empty) => rows.length ? `<div class="table-responsive"><table class="table table-hover align-middle">
    <thead class="small"><tr>${heads.map(h => `<th class="text-body-secondary">${h}</th>`).join("")}</tr></thead>
    <tbody>${rows.map(row => `<tr>${row.map((cell, i) => `<td class="${i === row.length - 1 ? "text-end text-nowrap pe-0" : i ? "" : "ps-0"}">${cell}</td>`).join("")}</tr>`).join("")}</tbody></table></div>` : `<p>${empty}</p>`;
  let data, tab, streams, active, handles = [], filter = "all";
  let period = new URLSearchParams();
  const machine = key => data.machines[key] || "All machines";
  const stream = id => data.streams.find(s => s.id === id);
  const stale = s => !s.ts || Date.now() / 1000 > s.ts + s.interval * 3;
  const message = (where, error) => {
    where.textContent = error.message || String(error);
    where.classList.remove("d-none");
  };

  async function json(request) {
    const response = await request;
    if (response.redirected) throw new Error("Sign in again to continue.");
    const body = await response.json();
    if (!response.ok) throw new Error(body.error || "Could not save changes.");
    return body;
  }

  const post = (op, values, target = source) => json(Hotdish.post(base + target + "/" + op, values));

  async function load() {
    data = await json(fetch(url + "/data" + (view === "dashboard" ? "?dashboard" : "")));
    streams = data.streams.filter(s => !s.blocked);
    active = data.keys.filter(k => !k.revoked);
  }

  async function reload() {
    try {
      await load();
      render();
    } catch (error) {
      message(root, error);
    }
  }

  function machineList() {
    return table(["Machine", "Type", "Series", "Last reading", ""], Object.entries(data.machines).map(([key, name]) => {
      const list = streams.filter(s => s.source === key);
      const late = list.filter(stale).length;
      return [link(base + key, name), key.startsWith("vm/") ? "VM" : "Host", list.length,
        date(Math.max(0, ...list.map(s => s.ts))) + (late ? muted(late + " overdue") : ""),
        link(base + key, list.length ? "Manage" : "Set up")];
    }), "No machines yet.");
  }

  function chartList() {
    return table(["Chart", "Series", "Shown on", ""], data.charts.map(({id, config: c}) => [
      esc(c.title) + muted(c.style), c.lines.map(l => esc(stream(l.id)?.name || "Removed")).join("<br>"),
      [c.visible && (fleet ? "Compare" : "Monitoring"), c.home && "Overview", c.dash && "Dashboard"].filter(Boolean).join(", ") || "Hidden",
      btn("edit-chart", "Edit", id) + " " + btn("duplicate", "Duplicate", id) + " " + btn("toggle", c.visible ? "Hide" : "Show", id) + " " + btn("delete-chart", "Delete", id, "outline-danger")
    ]), "New metrics get a chart automatically.");
  }

  function metricList() {
    const blocked = data.streams.filter(s => s.blocked);
    return table(["Metric", "Type", "Last reading", ""], streams.map(s => [
      esc(s.label) + muted(s.name), esc(s.kind) + muted(s.unit), esc(s.value ?? "—") + muted((stale(s) ? "Overdue · " : "") + date(s.ts)),
      btn("metric", "Edit", s.id) + " " + btn("add-chart", "Add chart", s.id) + " " + btn("add-alert", "Add alert", s.id) + " " + btn("block", "Block", s.id, "outline-danger")
    ]), "No readings yet.") + (blocked.length ? '<h3 class="h5 mt-5">Blocked metrics</h3>' +
      table(["Name", ""], blocked.map(s => [esc(s.name), btn("restore", "Restore metric", s.id)])) : "");
  }

  function keyList() {
    return table(["Name", "Created", "Last report", ""], data.keys.map(k => [
      esc(k.name), date(k.created), date(k.used), k.revoked ? muted("Revoked " + date(k.revoked)) :
        btn("instructions", "Instructions", k.id) + " " + btn("rotate", "Rotate", k.id) + " " + btn("revoke", "Revoke", k.id, "outline-danger")
    ]), "Create a key to start reporting from this machine.");
  }

  function alertList() {
    return `<div class="d-flex align-items-center mb-3 gap-2"><span>Review firing alerts under ${link("/monitoring", "Monitoring")}.</span>
      ${streams.length ? btn("add-alert", "Add alert") : ""}</div>` +
      table(["Metric", "Condition", "Status", ""], data.alerts.map(a => [
        esc(stream(a.stream)?.label), `${a.condition} ${a.condition === "missing" ? "" : a.threshold} for ${a.duration} min`,
        !a.enabled || stream(a.stream)?.blocked ? "Paused" : "Enabled",
        btn("alert", "Edit", a.id) + " " + btn("delete-alert", "Delete", a.id, "outline-danger")
      ]), "No alert rules yet.");
  }

  function log() {
    const reports = data.reports.filter(r => filter === "all" || (r.status === 202) === (filter === "accepted"));
    return `<div class="d-flex gap-2 mb-3">${btn("all", "All")}${btn("accepted", "Accepted")}${btn("rejected", "Rejected")}
      ${active.length ? btn("instructions", "Test a report", active[0].id) : ""}</div>` +
      table(["Time", "Key", "Route", "Status", "Result"], reports.map(r => [date(r.ts), esc(r.key), esc(r.via), r.status, esc(r.message)]), "No matching reports.");
  }

  function settings() {
    const limits = data.limits;
    if (!limits) return "<p>Create a reporting key to configure limits.</p>";
    return `<h3 class="h5">Reporting limits</h3>
      <p>${streams.length} of ${limits.count} series · ${limits.rpm} reports per minute · ${limits.kib} KiB per report · ${limits.days} days of history</p>
      ${btn("limits", "Edit limits")}
      <p class="mt-4">Each combination of dimensions counts as a series. Limits apply across all reporting keys on this machine.</p>
      ${source.startsWith("vm/") ? "<p>Keys and history follow the VM when it moves. After a restore, check which key the guest uses. Before starting a copy, remove the original guest’s key from it and create a separate key.</p>" : ""}`;
  }

  function render() {
    handles.forEach(h => h.destroy());
    handles = [];
    const hash = location.hash.slice(1);
    tab = managing ? Object.hasOwn(tabs, hash) ? hash : Object.keys(tabs)[0] : view;
    let html = "";
    if (managing) {
      const monitoring = source.startsWith("vm/") ? "/vms/" + encodeURIComponent(machine(source)) + "/monitoring" : "/hosts/" + source.split("/")[1] + "/charts";
      html = `<div class="d-flex flex-wrap gap-2 align-items-center mb-3">
        <h2 class="h4 mb-0">${esc(machine(source))}</h2>
        ${fleet ? "" : link(monitoring, "Monitoring") + " · " + link(base + "fleet/0", "All machines")}
        <div class="ms-auto d-flex gap-2">
          ${fleet ? "" : btn("key", "Create reporting key", "", streams.length ? "outline-secondary" : "primary")}
          ${streams.length ? btn("add-chart", fleet ? "New comparison" : "Add chart", "", "primary") : ""}
        </div></div>
        <nav class="nav nav-underline border-bottom mb-4" aria-label="Custom metrics">
          ${Object.entries(tabs).map(([k, title]) => `<a class="nav-link ${tab === k ? "active" : ""}" href="#${k}">${title}</a>`).join("")}
        </nav>`;
    } else {
      html = `<div class="d-flex align-items-center gap-2 mb-3"><h2 class="h4 mb-0">${view === "monitoring" ? "Custom metrics" : "Pinned charts"}</h2>
        <a href="${url}" class="btn btn-sm btn-outline-secondary ms-auto">Manage custom metrics</a></div>`;
    }
    const section = {machines: machineList, charts: chartList, metrics: metricList, keys: keyList, alerts: alertList, log, settings}[tab];
    root.innerHTML = html + '<p class="alert alert-danger d-none" role="alert"></p>' + (section ? section() : "");
    if (!section) draw();
  }

  function setPeriod(next) {
    period = new URLSearchParams();
    if (next.from && next.to) {
      period.set("from", next.from);
      period.set("to", next.to);
    } else period.set("range", next.range || "1h");
  }

  function zoom(from, to) {
    if (panel) {
      panel.dispatchEvent(new CustomEvent("chart-zoom", {detail: from ? {from, to} : null}));
      return;
    }
    to = Math.min(Math.ceil(to), Math.floor(Date.now() / 1000));
    setPeriod(from ? {from: Math.min(Math.floor(from), to - 60), to} : {range: "1h"});
    render();
  }

  function draw() {
    const cards = data.charts.filter(({config: c}) => (view === "home" ? c.home : view === "dashboard" ? c.dash : c.visible) &&
      c.lines.some(line => streams.some(s => s.id === line.id)));
    if (!cards.length) {
      root.insertAdjacentHTML("beforeend", !streams.length && !fleet ?
        `<p class="text-body-secondary">${active.length ? "Waiting for a report. Send a reading using your reporting key." : "Send numeric readings from a script or app. Each new series gets a chart automatically."}</p>
        ${active.length ? btn("instructions", "View instructions", active[0].id) : managing ? "" : btn("key", "Create reporting key")}` :
        `<p>No visible charts. ${link(url + "#charts", "Manage charts")}</p>`);
      return;
    }
    const board = document.createElement("section");
    const ranges = ["15m", "1h", "6h", "24h", "7d", "30d", "90d"];
    board.innerHTML = `<div data-grid-tools><div data-grid-actions class="d-flex flex-wrap align-items-center gap-2">
      ${panel ? "" : `<div class="btn-group flex-wrap">${ranges.map(r => btn("range", r, r, period.get("range") === r ? "primary" : "outline-secondary")).join("")}</div>
      ${period.has("from") ? btn("range", "Reset zoom", "1h") : ""}`}
      ${btn("csv", "Export CSV")}</div>
      </div><div data-grid></div>`;
    root.append(board);
    const tiles = cards.map(({id, config}) => {
      const tile = document.createElement("section");
      tile.dataset.tile = id;
      tile.dataset.title = config.title;
      if (config.wide) tile.dataset.wide = "";
      board.querySelector("[data-grid]").append(tile);
      return tile;
    });
    handles = cards.map((chart, i) => {
      const config = {...chart.config, lines: chart.config.lines.filter(l => !stream(l.id)?.blocked && stream(l.id))};
      if (view === "dashboard" && chart.source !== "fleet/0") config.title = machine(chart.source) + " · " + config.title;
      return MetricCharts.draw(tiles[i], {...chart, config}, streams, period, zoom, data.machines);
    });
    HotdishGrid.mount(board, source + "/" + (managing || panel ? "charts" : view));
  }

  const field = (key, label, value = "", attrs = "required") =>
    `<label class="form-label w-100">${esc(label)}<input name="${key}" class="form-control mt-1" value="${esc(value)}" ${attrs}></label>`;
  const num = (key, label, value, min, max) => field(key, label, value, `type="number" min="${min}" max="${max}" required`);
  const select = (key, label, choices, value) => `<label class="form-label w-100">${label}<select class="form-select mt-1" name="${key}">
    ${Object.entries(choices).map(([id, title]) => `<option value="${esc(id)}" ${id === String(value) ? "selected" : ""}>${esc(title)}</option>`).join("")}</select></label>`;
  const check = (key, label, yes) => `<label class="form-check"><input type="checkbox" name="${key}" class="form-check-input" ${yes ? "checked" : ""}>${label}</label>`;

  function modal(title, body, submit, save, danger = false) {
    const el = document.createElement("div");
    el.className = "modal";
    el.tabIndex = -1;
    el.setAttribute("aria-labelledby", "metric-dialog-title");
    el.innerHTML = `<div class="modal-dialog ${save ? "" : "modal-lg"} modal-dialog-scrollable">
      <form class="modal-content" autocomplete="off">
        <div class="modal-header"><h2 class="modal-title h5" id="metric-dialog-title">${esc(title)}</h2><button type="button" class="btn-close" aria-label="Close" data-bs-dismiss="modal"></button></div>
        <div class="modal-body">${body}<div class="alert alert-danger mt-2 d-none" role="alert"></div></div>
        <div class="modal-footer">
          <button class="btn btn-outline-secondary" type="button" data-bs-dismiss="modal">${save ? "Cancel" : "Done"}</button>
          ${save ? `<button class="btn btn-${danger ? "danger" : "primary"}" type="submit">${submit}</button>` : ""}
        </div>
      </form></div>`;
    document.body.append(el);
    const dialog = new bootstrap.Modal(el);
    el.addEventListener("hidden.bs.modal", () => { dialog.dispose(); el.remove(); });
    const form = el.querySelector("form");
    form.onsubmit = async e => {
      e.preventDefault();
      if (!save) return;
      const submitButton = form.querySelector("[type=submit]");
      submitButton.disabled = true;
      try {
        const after = await save(Object.fromEntries(new FormData(form)));
        dialog.hide();
        if (typeof after === "function") after();
        await reload();
      } catch (error) {
        message(el.querySelector("[role=alert]"), error);
        submitButton.disabled = false;
      }
    };
    dialog.show();
    return form;
  }

  function confirmChange(op, id, label, name, note, extra = "") {
    const form = modal(label, `<p>${esc(note)}</p>${extra}${field("confirm", "Type " + name + " to confirm") }`, label,
      f => post(op, {id, confirm: f.confirm, purge: !!f.purge}), true);
    const button = form.querySelector("[type=submit]");
    button.disabled = true;
    form.oninput = () => button.disabled = form.elements.confirm.value !== name;
  }

  function createKey(old) {
    modal(old ? "Rotate reporting key" : "Create reporting key",
      `<p>Reports go only to <strong>${esc(machine(source))}</strong>. ${old ? "Send a report with the replacement before you revoke the old key." : "The key can only send metrics. You’ll see it once."}</p>
      ${field("name", "Key name", old ? old.name.slice(0, 45) + " replacement" : "", 'required maxlength="60" placeholder="Queue worker"')}`,
      old ? "Create replacement" : "Create key", async ({name}) => {
        const {secret} = await post("key", {name});
        return () => instructions(name, secret);
      });
  }

  function instructions(name, secret = "") {
    const endpoint = location.origin + "/api/v1/metrics/push";
    const sample = {queue_depth: 12};
    const batch = {at: Math.floor(Date.now() / 1000), readings: [{metric: "queue_depth", value: 8, dimensions: {queue: "billing"}}]};
    const form = modal("Report to " + machine(source), `<p>${esc(name)} · ${secret ? "Save this key now. You won’t see it again." : "Use your saved key or rotate it if you’ve lost it."}</p>
      ${secret ? `<div class="input-group mb-3"><input readonly id="new-reporting-key" aria-label="Reporting key" class="form-control font-monospace" value="${esc(secret)}">
      <button type="button" class="btn btn-outline-secondary" data-copy="#new-reporting-key">Copy key</button></div>` : ""}
      <div class="row"><div class="col-sm-6">${select("language", "Example", {curl:"curl", ruby:"Ruby", python:"Python"}, "curl")}</div>
      <div class="col-sm-6">${select("shape", "Format", {simple:"Simple JSON", batch:"Timestamp and dimensions"}, "simple")}</div></div>
      ${data.remote ? check("relay", "Use the agent socket on the remote host (curl only)", false) : ""}
      <p class="form-text" data-route></p>
      <pre class="border rounded bg-body-tertiary p-3" id="report-example"></pre>
      <button type="button" class="btn btn-sm btn-outline-secondary" data-copy="#report-example">Copy example</button>
      <details class="mt-3"><summary>Metric formats and limits</summary>
        <p class="mt-2">Send 1–24 numbers. Names start with a lowercase letter and use lowercase letters, digits and underscores. Use up to 48 characters.</p>
        <p>In a batch, each reading can include up to three dimensions, a Unix time in seconds and a type. Use gauge, counter, increment, duration, boolean (0 or 1) or timestamp. Each combination of dimensions creates a series.</p></details>
      <hr><h3 class="h6">Test a report</h3><p class="form-text">This sends real readings directly to the panel and creates charts for new metrics.</p>
      ${secret ? "" : field("saved", "Reporting key", "", 'type="password" autocomplete="off"')}
      <textarea class="form-control font-monospace mb-2" aria-label="Report JSON" name="payload" rows="4"></textarea>
      <div class="d-flex flex-wrap align-items-center gap-2"><button type="button" class="btn btn-primary" data-send>Send report</button>
      <span role="status"></span>${link(url + "#overview", "View charts")}</div>`);
    const fields = form.elements;
    function snippet() {
      const relay = fields.relay?.checked;
      if (relay) fields.language.value = "curl";
      fields.language.disabled = !!relay;
      const auth = "Bearer " + (secret || "YOUR_REPORTING_KEY");
      const body = JSON.stringify(fields.shape.value === "batch" ? batch : sample);
      const target = relay ? "--unix-socket /var/lib/hotdish/host/metrics/report.sock http://localhost/report" : `'${endpoint}'`;
      form.querySelector("[data-route]").textContent = relay ?
        "Run as hotdish or root on the remote host. Guests can use the panel endpoint." :
        "Use the panel’s HTTPS address from your script. Keep the key in a private file.";
      form.querySelector("pre").textContent = {
        curl: `curl --fail-with-body ${target} \\
  -H 'Authorization: ${auth}' \\
  -H 'Content-Type: application/json' \\
  --data '${body}'`,
        ruby: `require "net/http"

uri = URI("${endpoint}")
response = Net::HTTP.post(uri, '${body}',
  "Authorization" => "${auth}",
  "Content-Type" => "application/json")
response.value`,
        python: `from urllib.request import Request, urlopen

request = Request("${endpoint}",
    data=b'${body}',
    headers={"Authorization": "${auth}",
             "Content-Type": "application/json"})
with urlopen(request, timeout=5) as response:
    print(response.status)`
      }[fields.language.value];
    }
    fields.shape.onchange = () => {
      fields.payload.value = JSON.stringify(fields.shape.value === "batch" ? batch : sample, null, 2);
      snippet();
    };
    fields.shape.onchange();
    fields.language.onchange = snippet;
    if (fields.relay) fields.relay.onchange = snippet;
    form.querySelector("a").onclick = () => bootstrap.Modal.getInstance(form.closest(".modal")).hide();
    form.querySelector("[data-send]").onclick = async e => {
      const button = e.currentTarget;
      button.disabled = true;
      const status = form.querySelector("[role=status]");
      const key = secret || fields.saved.value.trim();
      try {
        const result = await json(fetch(endpoint, {method: "POST", credentials: "omit", redirect: "error",
          headers: {"Content-Type": "application/json", Authorization: "Bearer " + key}, body: fields.payload.value}));
        status.textContent = result.message;
      } catch (error) {
        status.textContent = error.message;
      } finally {
        button.disabled = false;
        await reload();
      }
    };
  }

  function editMetric(s) {
    const kinds = {gauge: "Gauge", counter: "Counter (rate per second)", increment: "Increment (sum)", duration: "Duration", boolean: "Boolean", timestamp: "Timestamp (age)"};
    modal("Edit " + s.name, field("label", "Label", s.label, "required maxlength=150") + select("kind", "Type", kinds, s.kind) +
      field("unit", "Unit", s.unit, "required maxlength=20") + muted("Use number, percent, bytes, ms, s or a custom suffix.") +
      num("precision", "Decimal places", s.precision, 0, 6) + num("interval", "Expected interval in seconds", s.interval, 1, 86400),
      "Save changes", f => post("metric", {...f, id: s.id, precision: +f.precision, interval: +f.interval}));
  }

  function editAlert(a, streamId) {
    const form = modal(a ? "Edit alert" : "Add alert",
      select("stream", "Metric", Object.fromEntries(streams.map(s => [s.id, s.label])), a?.stream || streamId) +
      select("condition", "Alert when the reading is", {above: "Above", below: "Below", missing: "Missing"}, a?.condition) +
      field("threshold", "Threshold", a?.threshold ?? 100, 'type="number" required step="any"') +
      num("duration", "For at least (minutes)", a?.duration || 5, 1, 1440) + check("enabled", "Enable alert", a?.enabled ?? true),
      "Save alert", f => post("alert", {id: a?.id, stream: +f.stream, condition: f.condition, threshold: +f.threshold || 0, duration: +f.duration, enabled: !!f.enabled}));
    const {condition, threshold} = form.elements;
    condition.onchange = () => threshold.disabled = threshold.parentElement.hidden = condition.value === "missing";
    condition.onchange();
  }

  function limits() {
    const l = data.limits;
    modal("Reporting limits", num("count", "Series", l.count, Math.max(1, streams.length), 300) +
      num("rpm", "Reports per minute", l.rpm, 1, 600) + num("kib", "Maximum size (KiB)", l.kib, 1, 512) +
      num("days", "Retention in days", l.days, 1, 90) + muted("Older samples are permanently removed during daily cleanup."),
      "Save limits", f => post("limits", Object.fromEntries(Object.entries(f).map(([k, v]) => [k, +v]))));
  }

  function editChart(chart) {
    MetricCharts.edit(chart, streams, data.machines, async config => {
      await post("chart", {...config, id: chart.id}, chart.source);
      if (managing && !chart.id) history.replaceState(null, "", fleet ? "#compare" : "#overview");
      await reload();
    });
  }

  function exportCharts() {
    const rows = handles.flatMap(h => h.csv());
    if (!rows.length) throw new Error("No readings in this period.");
    const cell = value => {
      const text = String(value ?? "");
      return '"' + (typeof value === "string" && /^\s*[=+@-]/.test(text) ? "'" : "") + text.replaceAll('"', '""') + '"';
    };
    const csv = "Time,Chart,Series,Value,Unit\r\n" + rows.map(row => row.map(cell).join(",")).join("\r\n");
    const a = document.createElement("a");
    a.href = URL.createObjectURL(new Blob([csv], {type: "text/csv"}));
    a.download = "custom-metrics.csv";
    a.click();
    setTimeout(() => URL.revokeObjectURL(a.href), 1000);
  }

  root.addEventListener("click", async e => {
    const button = e.target.closest("[data-action]");
    if (!button) return;
    const op = button.dataset.action;
    const id = +button.dataset.id;
    const key = active.find(k => k.id === id);
    const s = stream(id);
    const chart = data.charts.find(c => c.id === id);
    const alert = data.alerts.find(a => a.id === id);
    try {
      switch (op) {
        case "key": return createKey();
        case "rotate": return createKey(key);
        case "revoke": return confirmChange(op, id, "Revoke key", key.name, "Reports using this key will stop immediately. Readings will stay.");
        case "instructions": return instructions(key.name);
        case "metric": return editMetric(s);
        case "limits": return limits();
        case "add-alert": return editAlert(null, id);
        case "alert": return editAlert(alert);
        case "delete-alert": return confirmChange(op, id, "Delete alert", stream(alert.stream).name, "This rule will stop checking the metric.");
        case "block": return confirmChange(op, id, "Block metric", s.name, "Reports containing this metric will be rejected. Its charts and alerts will pause.", check("purge", "Permanently delete its readings", false));
        case "restore": await post(op, {id}); return reload();
        case "add-chart": return editChart({source, config: {title: s?.label.slice(0, 100) || "", lines: s ? [{id}] : [], visible: true}});
        case "edit-chart": return editChart(chart);
        case "duplicate": return editChart({source, config: {...chart.config, title: chart.config.title.slice(0, 95) + " copy"}});
        case "delete-chart": return confirmChange(op, id, "Delete chart", chart.config.title, "Readings and alerts will stay.");
        case "toggle": await post("chart", {...chart.config, id, visible: !chart.config.visible}); return reload();
        case "all": case "accepted": case "rejected":
          filter = op;
          return render();
        case "range": setPeriod({range: button.dataset.id}); return render();
        case "csv": return exportCharts();
      }
    } catch (error) {
      message(root.querySelector("[role=alert]"), error);
    }
  });

  setPeriod(panel?.dataset || {});
  panel?.addEventListener("chart-period", e => {
    setPeriod(e.detail);
    if (data) render();
  });
  if (managing) window.addEventListener("hashchange", () => { filter = "all"; reload(); });
  setInterval(() => {
    if (!data || document.hidden || document.querySelector(".modal.show, .chart-grid--editing")) return;
    if (handles.length) handles.forEach(h => h.refresh());
    else if (active.length && ["overview", "log", "monitoring"].includes(tab)) reload();
  }, 30000);
  reload();
})();
