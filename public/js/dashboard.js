(() => {
  "use strict";

  const api = window.Hotdish;
  if (!api) return;

  const STATE_CLASSES = {
    running: "bg-success-subtle text-success-emphasis",
    ready: "bg-success-subtle text-success-emphasis",
    failed: "bg-danger-subtle text-danger-emphasis",
    crashed: "bg-danger-subtle text-danger-emphasis",
    provisioning: "bg-warning-subtle text-warning-emphasis",
    deleting: "bg-warning-subtle text-warning-emphasis",
    shutdown: "bg-warning-subtle text-warning-emphasis",
    paused: "bg-warning-subtle text-warning-emphasis",
    shutting_down: "bg-warning-subtle text-warning-emphasis",
    moving: "bg-info-subtle text-info-emphasis",
    rescue: "bg-info-subtle text-info-emphasis"
  };
  const liveState = (state, desired) =>
    state === "shutdown" || (state === "running" && desired === "stopped") ? "shutting_down" : state;
  const NEUTRAL = "bg-body-secondary text-body-secondary";
  const LABELS = { shut_off: "stopped" };
  const BADGE_COLORS = /\b(bg|text)-[a-z-]+/g;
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

  const formatPercent = (value) => (Number.isFinite(Number(value)) ? `${String(Number(Number(value).toFixed(1)))}%` : "-");

  const setBadge = (cell, state) => {
    let badge = cell.querySelector(".badge");
    if (!badge) {
      badge = document.createElement("span");
      badge.className = "badge";
      cell.appendChild(badge);
    }
    const key = String(state || "unknown").replace(/ /g, "_");
    const classes = badge.className.replace(BADGE_COLORS, "").replace(/\s+/g, " ").trim();
    badge.className = `${classes} ${STATE_CLASSES[key] || NEUTRAL}`.trim();
    badge.textContent = (LABELS[key] || key).replace(/_/g, " ");
  };

  const text = (root, key, value) => {
    const element = root.querySelector(`[data-host-metric="${key}"]`);
    if (element) element.textContent = value;
  };

  const wireHost = (section) => {
    const id = section.dataset.host;
    api.subscribe(`host:${id}`, (message) => {
      if (message.type !== "stats" || !message.data) return;
      const stats = message.data;
      if (stats.memory_total_kb > 0) {
        text(section, "ram", formatPercent((stats.memory_used_kb * 100) / stats.memory_total_kb));
        text(section, "ram_detail", `${formatBytes(stats.memory_used_kb * 1024)} of ${formatBytes(stats.memory_total_kb * 1024)}`);
      }
      const disks = stats.disks || [];
      const disk = disks.find((entry) => entry.mount === "/") || disks[0];
      if (disk && disk.total_bytes > 0) {
        text(section, "disk", formatPercent((disk.used_bytes * 100) / disk.total_bytes));
        text(section, "disk_detail", `${formatBytes(disk.used_bytes)} of ${formatBytes(disk.total_bytes)}`);
      }
      const links = (stats.network || []).filter((entry) => entry.interface !== "lo");
      text(section, "net_rx", `${formatBytes(links.reduce((sum, entry) => sum + entry.rx_bps, 0))}/s`);
      text(section, "net_tx", `${formatBytes(links.reduce((sum, entry) => sum + entry.tx_bps, 0))}/s`);
    });
  };

  const field = (row, name) => row.querySelector(`[data-vm-field="${name}"]`);

  const setRam = (row, usedKb) => {
    const cell = field(row, "ram");
    const total = Number(row.dataset.ramTotalKb);
    if (!cell || !total) return;
    cell.textContent =
      usedKb === null || usedKb === undefined
        ? formatBytes(total * 1024)
        : `${formatBytes(usedKb * 1024)} of ${formatBytes(total * 1024)}`;
  };

  const wireVm = (row) => {
    const name = row.dataset.vmRow;
    let status = row.dataset.status || "ready";
    api.subscribe(`vm:${name}`, (message) => {
      const data = message.data || {};
      if (message.type === "state") {
        status = data.status || status;
        if (status !== "ready") setBadge(field(row, "state"), status);
      } else if (message.type === "stats") {
        if (status === "ready" && data.state) setBadge(field(row, "state"), liveState(data.state, row.dataset.desired));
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
