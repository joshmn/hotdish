(() => {
  "use strict";

  const api = window.Hotdish;
  if (!api) return;

  const DOT_KINDS = {
    running: "success",
    ready: "success",
    succeeded: "success",
    ok: "success",
    passed: "success",
    online: "success",
    resolved: "success",
    failed: "danger",
    failing: "danger",
    crashed: "danger",
    firing: "danger",
    offline: "danger",
    error: "danger",
    provisioning: "warning",
    queued: "warning",
    waiting: "warning",
    deleting: "warning",
    catching_up: "warning",
    reconnecting: "warning",
    warning: "warning",
    paused: "warning",
    shutting_down: "warning",
    shutdown: "warning",
    moving: "primary",
    rescue: "primary",
    info: "primary",
    running_job: "primary"
  };
  const liveState = (state, desired) =>
    state === "shutdown" || (state === "running" && desired === "stopped") ? "shutting_down" : state;
  const LABELS = { shut_off: "stopped" };
  const HIGH_USAGE = 70;
  const FULL_USAGE = 90;
  const UNITS = ["B", "KB", "MB", "GB", "TB", "PB"];

  const formatBytes = (value) => {
    let size = Number(value);
    if (!Number.isFinite(size)) return "-";
    let unit = 0;
    while (size >= 1024 && unit < UNITS.length - 1) {
      size /= 1024;
      unit += 1;
    }
    if (unit === 0) return `${Math.round(size)} B`;
    return `${String(Number(size.toFixed(size < 10 ? 1 : 0)))} ${UNITS[unit]}`;
  };

  const formatPair = (part, whole) => {
    const left = formatBytes(part);
    const right = formatBytes(whole);
    const [number, unit] = left.split(" ");
    return right.endsWith(` ${unit}`) ? `${number} of ${right}` : `${left} of ${right}`;
  };

  const formatPercent = (value) => (Number.isFinite(Number(value)) ? `${Math.round(Number(value))}%` : "-");

  const setBadge = (cell, state) => {
    if (!cell) return;
    const key = String(state || "unknown").replace(/ /g, "_");
    const words = (LABELS[key] || key).replace(/_/g, " ");
    const label = words.charAt(0).toUpperCase() + words.slice(1);
    let wrap = cell.firstElementChild;
    if (!wrap || !wrap.querySelector(".dot")) {
      cell.textContent = "";
      wrap = document.createElement("span");
      wrap.className = "d-inline-flex align-items-center gap-2";
      wrap.appendChild(document.createElement("span"));
      wrap.appendChild(document.createTextNode(""));
      cell.appendChild(wrap);
    }
    wrap.querySelector(".dot").className = `dot bg-${DOT_KINDS[key] || "secondary"}`;
    wrap.lastChild.textContent = label;
  };

  const bar = (root, key, value) => {
    const track = root.querySelector(`[data-host-bar="${key}"]`);
    const fill = track && track.querySelector(".progress-bar");
    const number = Number(value);
    if (!fill || !Number.isFinite(number)) return;
    const width = Math.max(0, Math.min(100, number));
    fill.style.width = `${width}%`;
    fill.classList.remove("bg-warning", "bg-danger");
    if (width >= FULL_USAGE) fill.classList.add("bg-danger");
    else if (width >= HIGH_USAGE) fill.classList.add("bg-warning");
    track.setAttribute("aria-valuenow", String(Math.round(width)));
  };

  const text = (root, key, value) => {
    const element = root.querySelector(`[data-host-metric="${key}"]`);
    if (element) element.textContent = value;
  };

  const usage = (section, stats) => {
    if (Number.isFinite(Number(stats.cpu_percent))) {
      text(section, "cpu", formatPercent(stats.cpu_percent));
      bar(section, "cpu", stats.cpu_percent);
    }
    if (stats.memory_total_kb > 0) {
      const memory = (stats.memory_used_kb * 100) / stats.memory_total_kb;
      text(section, "ram", formatPercent(memory));
      bar(section, "ram", memory);
      text(section, "ram_detail", `${formatBytes(stats.memory_used_kb * 1024)} of ${formatBytes(stats.memory_total_kb * 1024)}`);
    }
    const disks = stats.disks || [];
    const disk = disks.find((entry) => entry.mount === "/") || disks[0];
    if (disk && disk.total_bytes > 0) {
      const used = (disk.used_bytes * 100) / disk.total_bytes;
      text(section, "disk", formatPercent(used));
      bar(section, "disk", used);
      text(section, "disk_detail", `${formatBytes(disk.used_bytes)} of ${formatBytes(disk.total_bytes)}`);
    }
    const links = (stats.network || []).filter((entry) => entry.interface !== "lo");
    text(section, "net_rx", `${formatBytes(links.reduce((sum, entry) => sum + entry.rx_bps, 0))}/s`);
    text(section, "net_tx", `${formatBytes(links.reduce((sum, entry) => sum + entry.tx_bps, 0))}/s`);
  };

  const wireHost = (row) => {
    const id = row.dataset.host;
    api.subscribe(`host:${id}`, (message) => {
      if (message.type !== "stats" || !message.data) return;
      const stats = message.data;
      usage(row, stats);
    });
  };

  const field = (row, name) => row.querySelector(`[data-vm-field="${name}"]`);

  const setRam = (row, usedKb) => {
    const cell = field(row, "ram");
    const total = Number(row.dataset.ramTotalKb);
    if (!cell || !total) return;
    const known = usedKb !== null && usedKb !== undefined;
    if (cell.dataset.ramFormat === "used") {
      cell.textContent = known ? formatBytes(usedKb * 1024) : "-";
      return;
    }
    cell.textContent = known ? formatPair(usedKb * 1024, total * 1024) : formatBytes(total * 1024);
  };

  const wireVm = (row) => {
    const name = row.dataset.vmRow;
    if (!row.dataset.status) row.dataset.status = "ready";
    api.subscribe(`vm:${name}`, (message) => {
      const data = message.data || {};
      if (message.type === "state") {
        if (data.status) row.dataset.status = data.status;
        if (row.dataset.status !== "ready") setBadge(field(row, "state"), row.dataset.status);
      } else if (message.type === "stats") {
        if (row.dataset.status === "ready" && data.state) setBadge(field(row, "state"), liveState(data.state, row.dataset.desired));
        setRam(row, data.memory_used_kb);
      }
    });
  };

  const applyVm = (row, vm) => {
    setBadge(field(row, "state"), vm.state);
    row.dataset.status = vm.status;
    const ip = field(row, "ip_address");
    if (ip) ip.textContent = vm.ip_address || "-";
    const tailscale = field(row, "tailscale_ip");
    if (tailscale) tailscale.textContent = vm.tailscale_ip || "-";
    setRam(row, vm.memory_used_kb);
  };

  const refetch = () => {
    fetch("/api/v1/vms", { credentials: "same-origin", headers: { Accept: "application/json" } })
      .then((response) => (response.ok ? response.json() : null))
      .then((body) => {
        if (!body || !Array.isArray(body.vms)) return;
        const byName = new Map(body.vms.map((vm) => [vm.name, vm]));
        document.querySelectorAll("[data-vm-row]").forEach((row) => {
          const vm = byName.get(row.dataset.vmRow);
          if (vm) applyVm(row, vm);
        });
      })
      .catch(() => {});
  };

  const wireAlerts = () => {
    let timer = null;
    const reload = () => {
      if (timer) clearTimeout(timer);
      timer = setTimeout(() => location.reload(), 750);
    };
    api.subscribe("alerts", reload);
  };

  document.querySelectorAll("[data-host]").forEach(wireHost);
  document.querySelectorAll("[data-vm-row]").forEach(wireVm);
  wireAlerts();
  api.onReconnect(refetch);
})();
