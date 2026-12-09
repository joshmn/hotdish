(() => {
  "use strict";

  const wire = (form) => {
    const bar = document.querySelector("[data-bulk-bar]");
    const count = document.querySelector("[data-bulk-count]");
    const all = document.querySelector("[data-bulk-all]");
    const rows = Array.from(document.querySelectorAll("[data-bulk-row]"));
    if (!bar || !all || rows.length === 0) return;
    let last = null;

    const picked = () => rows.filter((box) => box.checked);

    const update = () => {
      const chosen = picked();
      rows.forEach((box) => {
        const row = box.closest("tr");
        if (row) row.classList.toggle("table-active", box.checked);
      });
      all.checked = chosen.length === rows.length;
      all.indeterminate = chosen.length > 0 && chosen.length < rows.length;
      bar.classList.toggle("d-none", chosen.length === 0);
      if (count) count.textContent = `${chosen.length} selected`;
    };

    rows.forEach((box, index) => {
      box.addEventListener("click", (event) => {
        if (event.shiftKey && last !== null) {
          const from = Math.min(last, index);
          const to = Math.max(last, index);
          for (let i = from; i <= to; i += 1) rows[i].checked = box.checked;
        }
        last = index;
        update();
      });
    });

    all.addEventListener("change", () => {
      rows.forEach((box) => {
        box.checked = all.checked;
      });
      last = null;
      update();
    });

    form.addEventListener("reset", () => {
      last = null;
      window.setTimeout(update, 0);
    });

    document.querySelectorAll("[data-bulk-confirm]").forEach((button) => {
      button.addEventListener("click", (event) => {
        const total = picked().length;
        const noun = total === 1 ? "VM" : "VMs";
        if (total > 0 && !window.confirm(`Reboot ${total} selected ${noun}?`)) event.preventDefault();
      });
    });

    update();
  };

  const DOTS = {
    running: "success",
    crashed: "danger",
    failed: "danger",
    host_offline: "danger",
    paused: "warning",
    provisioning: "warning",
    deleting: "warning",
    shutting_down: "warning",
    moving: "primary",
    rescue: "primary"
  };
  const LABELS = { shut_off: "Stopped", provisioning: "Setting up", shutting_down: "Shutting down", host_offline: "Host offline" };

  const nothingSelected = () => !document.querySelector("[data-bulk-row]:checked");

  let reloadTimer = null;
  const reloadSoon = () => {
    if (reloadTimer) return;
    reloadTimer = window.setTimeout(() => {
      reloadTimer = null;
      if (nothingSelected() && !document.querySelector(".dropdown-menu.show")) window.location.reload();
      else reloadSoon();
    }, 1500);
  };

  const setState = (cell, state) => {
    const dot = cell && cell.querySelector(".dot");
    if (!dot || !dot.nextSibling) return;
    const key = String(state || "unknown").replace(/ /g, "_");
    const words = LABELS[key] || key.replace(/_/g, " ");
    dot.className = `dot bg-${DOTS[key] || "secondary"}`;
    dot.nextSibling.textContent = words.charAt(0).toUpperCase() + words.slice(1);
  };

  const wireRow = (row) => {
    const api = window.Hotdish;
    if (!api) return;
    const name = row.dataset.vmRow;
    const cell = row.querySelector('[data-vm-field="state"]');
    const cpu = row.querySelector('[data-vm-field="cpu"]');
    const status = row.dataset.status || "ready";
    api.subscribe(`vm:${name}`, (message) => {
      const data = message.data || {};
      if (message.type === "state") {
        if (data.status && data.status !== status) reloadSoon();
      } else if (message.type === "stats") {
        if (status !== "ready" || !data.state) return;
        const live = data.state === "running" && row.dataset.desired === "stopped" ? "shutting_down" : data.state;
        setState(cell, live);
        if (!cpu) return;
        const value = Number(data.cpu_percent);
        const running = data.state === "running" && Number.isFinite(value);
        cpu.textContent = running ? `${Math.round(value)}%` : "-";
        cpu.classList.toggle("text-body-secondary", !running);
      } else if (message.type === "deleted" || message.type === "moved") {
        reloadSoon();
      }
    });
  };

  const start = () => {
    document.querySelectorAll("form[data-bulk-form]").forEach(wire);
    document.querySelectorAll("tr[data-vm-row]").forEach(wireRow);
    if (window.Hotdish) window.Hotdish.onReconnect(reloadSoon);
  };

  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", start);
  else start();
})();
