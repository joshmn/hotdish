(() => {
  "use strict";

  const hd = () => window.Hotdish;
  const charts = () => window.HotdishCharts;
  const FINISHED = new Set(["succeeded", "failed", "cancelled", "canceled"]);
  const SPARK_POINTS = 600;

  const STATE_KINDS = {
    running: "success",
    ready: "success",
    failed: "danger",
    crashed: "danger",
    provisioning: "warning",
    deleting: "warning",
    shutdown: "warning",
    paused: "warning",
    shutting_down: "warning",
    moving: "primary",
    rescue: "primary"
  };
  const liveState = (state, desired) =>
    state === "shutdown" || (state === "running" && desired === "stopped") ? "shutting_down" : state;
  const LABELS = { shut_off: "stopped" };

  const LIVE = {
    cpu: (stats) => stats.cpu_percent,
    mem: (stats) =>
      stats.memory_total_kb > 0 && stats.memory_used_kb !== null && stats.memory_used_kb !== undefined
        ? Math.round((stats.memory_used_kb * 1000) / stats.memory_total_kb) / 10
        : null,
    disk_read: (stats) => stats.disk_read_bps,
    disk_write: (stats) => stats.disk_write_bps,
    net_rx: (stats) => stats.net_rx_bps,
    net_tx: (stats) => stats.net_tx_bps
  };

  const SPARK_METRICS = {
    cpu: ["cpu"],
    mem: ["mem"],
    disk: ["disk_read", "disk_write"],
    net: ["net_rx", "net_tx"]
  };

  const isStats = (data) => data && typeof data.cpu_percent === "number";

  const capitalize = (text) => (text ? text.charAt(0).toUpperCase() + text.slice(1) : text);

  const setBadge = (container, state) => {
    const key = String(state || "unknown").replace(/ /g, "_");
    const label = capitalize((LABELS[key] || key).replace(/_/g, " "));
    const wrapper = document.createElement("span");
    wrapper.className = "d-inline-flex align-items-center gap-2";
    const dot = document.createElement("span");
    dot.className = `dot bg-${STATE_KINDS[key] || "secondary"}`;
    wrapper.appendChild(dot);
    wrapper.appendChild(document.createTextNode(label));
    container.replaceChildren(wrapper);
  };

  const wireIpPicker = (picker) => {
    const radios = picker.querySelectorAll("[data-ip-mode]");
    const select = picker.querySelector("[data-ip-select]");
    if (!select) return;
    const sync = () => {
      const pick = Array.from(radios).some((radio) => radio.checked && radio.value === "pick");
      select.disabled = !pick;
    };
    radios.forEach((radio) => radio.addEventListener("change", sync));
    sync();
  };

  const wireMoveAddress = (form) => {
    const open = document.querySelector("[data-move-open]");
    if (!open) return;
    const chosen = () => new URLSearchParams(new FormData(form)).toString();
    const checked = chosen();
    form.addEventListener("change", () => {
      open.disabled = chosen() !== checked;
    });
  };

  const hostValue = (control) => {
    if (control.matches("select")) return control.value;
    const chosen = control.querySelector("input[type=radio]:checked");
    return chosen ? chosen.value : "";
  };

  const setHostValue = (control, value) => {
    if (control.matches("select")) {
      control.value = value;
      return;
    }
    const radio = Array.from(control.querySelectorAll("input[type=radio]")).find((input) => input.value === value && !input.disabled);
    if (radio) radio.checked = true;
  };

  const wireHostFilter = (hostSelect) => {
    const form = hostSelect.closest("form");
    const select = form ? form.querySelector("[data-ip-select]") : null;
    if (!select) return;
    const filter = () => {
      const host = hostValue(hostSelect);
      Array.from(select.options).forEach((option) => {
        const hidden = host !== "" && option.dataset.hostId !== host;
        option.hidden = hidden;
        option.disabled = hidden;
      });
      const first = Array.from(select.options).find((option) => !option.disabled);
      const current = select.options[select.selectedIndex];
      if (current && current.disabled) {
        select.value = first ? first.value : "";
      }
      const next = form.querySelector("[data-ip-next]");
      if (next) next.textContent = first ? first.value : "none free";
      const pick = form.querySelector("[data-ip-mode][value=pick]");
      if (pick) {
        pick.disabled = !first;
        if (!first && pick.checked) {
          const auto = form.querySelector("[data-ip-mode][value=auto]");
          if (auto) {
            auto.checked = true;
            auto.dispatchEvent(new Event("change"));
          }
        }
      }
    };
    hostSelect.addEventListener("change", filter);
    filter();
  };

  const wireProtectSwitch = () => {
    document.addEventListener("hidden.bs.modal", (event) => {
      document.querySelectorAll("[data-protect-switch]").forEach((toggle) => {
        if (toggle.dataset.bsTarget === `#${event.target.id}`) toggle.checked = true;
      });
    });
  };

  const wireConnectSwap = (button) => {
    const input = document.querySelector(button.dataset.connectSwap);
    if (!input) return;
    button.addEventListener("click", () => {
      const command = button.dataset.command;
      const label = button.dataset.otherLabel;
      button.dataset.command = input.value;
      button.dataset.otherLabel = button.textContent;
      input.value = command;
      button.textContent = label;
    });
  };

  const wireJobReload = (element) => {
    const api = hd();
    if (!api || element.dataset.reloadBound === "1") return;
    element.dataset.reloadBound = "1";
    const topic = `job:${element.dataset.jobId}`;
    const handler = (message) => {
      if (message.type !== "status") return;
      const status = String((message.data || {}).status || "");
      if (!FINISHED.has(status)) return;
      api.unsubscribe(topic, handler);
      setTimeout(() => location.reload(), 800);
    };
    api.subscribe(topic, handler);
  };

  const wireSparks = () => {
    const api = hd();
    const lib = charts();
    const holders = document.querySelectorAll("[data-spark]");
    if (!api || !lib || typeof window.uPlot === "undefined" || holders.length === 0) return;
    const handles = {};
    let name = null;
    holders.forEach((element) => {
      name = element.dataset.vm;
      let points = [];
      try {
        points = JSON.parse(element.dataset.points || "[]");
      } catch (_error) {
        points = [];
      }
      handles[element.dataset.spark] = lib.sparkline(element, points.slice(-SPARK_POINTS), { max: SPARK_POINTS, unit: element.dataset.unit });
    });
    if (!name) return;
    const formatters = {
      percent: lib.unit("percent").format,
      rate: lib.unit("bytes_per_second").format
    };
    const units = { cpu: "percent", mem: "percent", disk: "rate", net: "rate" };
    api.subscribe(`vm:${name}`, (message) => {
      if (message.type !== "stats" || !isStats(message.data)) return;
      Object.keys(SPARK_METRICS).forEach((key) => {
        const values = SPARK_METRICS[key].map((metric) => LIVE[metric](message.data));
        if (values.some((value) => value === null || value === undefined)) return;
        const total = values.reduce((sum, value) => sum + value, 0);
        if (handles[key]) handles[key].append(total);
        const label = document.querySelector(`[data-spark-value="${key}"]`);
        if (label) label.textContent = formatters[units[key]](total);
      });
    });
  };

  const wireCharts = (root) => {
    const lib = charts();
    if (!lib || typeof window.uPlot === "undefined") return;
    lib.panel(root, { topic: `vm:${root.dataset.vm}`, read: LIVE, accept: isStats });
  };

  const wireBandwidth = (element) => {
    const lib = charts();
    if (!lib || typeof window.uPlot === "undefined") return;
    let rows = [];
    try {
      rows = JSON.parse(element.dataset.days || "[]");
    } catch (_error) {
      rows = [];
    }
    lib.bars(element, rows, { legend: element.parentElement.querySelector("[data-bandwidth-legend]") });
  };

  const wireConsole = (element) => {
    const api = hd();
    if (!api) return;
    element.scrollTop = element.scrollHeight;
    api.subscribe(`console:${element.dataset.console}`, (message) => {
      if (message.type !== "chunk" || !message.data || typeof message.data.text !== "string") return;
      const nearBottom = element.scrollHeight - element.scrollTop - element.clientHeight < 40;
      element.appendChild(document.createTextNode(message.data.text));
      if (nearBottom) element.scrollTop = element.scrollHeight;
    });
  };

  const wireVmState = (element) => {
    const api = hd();
    if (!api) return;
    let status = element.dataset.vmStatus || "ready";
    const since = element.parentElement ? element.parentElement.querySelector("[data-vm-since]") : null;
    const shown = element.textContent.trim().toLowerCase();
    const paint = (state) => {
      setBadge(element, state);
      if (since) since.classList.toggle("d-none", element.textContent.trim().toLowerCase() !== shown);
    };
    api.subscribe(`vm:${element.dataset.vmState}`, (message) => {
      if (message.type === "state" && message.data) {
        status = message.data.status || status;
        if (status !== "ready") paint(status);
      } else if (message.type === "stats" && isStats(message.data) && status === "ready") {
        paint(liveState(message.data.state, element.dataset.vmDesired));
      }
    });
  };

  const wireRun = (form) => {
    const api = hd();
    if (!api || !window.fetch) return;
    const submit = form.querySelector("[data-run-submit]");
    const page = form.parentElement;
    const result = page.querySelector("[data-run-result]");
    const failure = page.querySelector("[data-run-error]");
    const code = page.querySelector("[data-run-code]");
    const timeout = page.querySelector("[data-run-timeout]");
    const stdout = page.querySelector("[data-run-stdout]");
    const stderr = page.querySelector("[data-run-stderr]");

    const showError = (text) => {
      result.classList.add("d-none");
      failure.textContent = text;
      failure.classList.remove("d-none");
    };

    const showResult = (body) => {
      failure.classList.add("d-none");
      const ok = body.exit_code === 0 && !body.timed_out;
      code.textContent = `exit code ${body.exit_code}`;
      code.className = `badge ${ok ? "bg-success-subtle text-success-emphasis" : "bg-danger-subtle text-danger-emphasis"}`;
      timeout.classList.toggle("d-none", !body.timed_out);
      stdout.textContent = body.stdout || "";
      stderr.textContent = body.stderr || "";
      result.classList.remove("d-none");
    };

    form.addEventListener("submit", (event) => {
      event.preventDefault();
      const command = form.elements.command.value;
      if (!command.trim()) return;
      submit.disabled = true;
      api
        .post(`/api/v1/vms/${encodeURIComponent(form.dataset.vm)}/exec`, { command })
        .then((response) => response.text().then((text) => {
          let body;
          try {
            body = JSON.parse(text);
          } catch (error) {
            body = { error: text.trim() || `the panel answered ${response.status}` };
          }
          return { ok: response.ok, body };
        }))
        .then(({ ok, body }) => {
          if (ok) showResult(body);
          else showError(capitalize(String(body.error || "No reason was given")) + ".");
        })
        .catch(() => showError("Couldn't reach the panel."))
        .finally(() => {
          submit.disabled = false;
        });
    });
  };

  const wirePrivateNetworks = (hostSelect) => {
    const form = hostSelect.closest("form");
    if (!form) return;
    const choices = Array.from(form.querySelectorAll("[data-private-network]"));
    if (choices.length === 0) return;
    const filter = () => {
      const host = hostValue(hostSelect);
      choices.forEach((choice) => {
        const hidden = host !== "" && choice.dataset.hostId !== host;
        choice.classList.toggle("d-none", hidden);
        const box = choice.querySelector("input[type=checkbox]");
        if (box && hidden) box.checked = false;
      });
    };
    choices.forEach((choice) => {
      const box = choice.querySelector("input[type=checkbox]");
      if (!box) return;
      box.addEventListener("change", () => {
        if (box.checked && hostValue(hostSelect) === "") {
          setHostValue(hostSelect, choice.dataset.hostId);
          hostSelect.dispatchEvent(new Event("change", { bubbles: true }));
        }
      });
    });
    hostSelect.addEventListener("change", filter);
    filter();
  };

  const wirePasswordChoice = (section) => {
    const radios = section.querySelectorAll("[data-password-mode]");
    const own = section.querySelector("[data-password-own]");
    const ssh = section.querySelector("[data-password-ssh]");
    const sync = () => {
      const chosen = Array.from(radios).find((radio) => radio.checked);
      const mode = chosen ? chosen.value : "none";
      if (own) {
        own.classList.toggle("d-none", mode !== "set");
        own.querySelectorAll("input").forEach((input) => {
          input.disabled = mode !== "set";
          input.required = mode === "set";
        });
      }
      if (ssh) {
        ssh.disabled = mode === "none";
        if (mode === "none") ssh.checked = false;
      }
    };
    radios.forEach((radio) => radio.addEventListener("change", sync));
    sync();
  };

  const bytesText = (value) => {
    const units = ["B", "KB", "MB", "GB", "TB"];
    let size = Number(value) || 0;
    let unit = 0;
    while (size >= 1024 && unit < units.length - 1) {
      size /= 1024;
      unit += 1;
    }
    if (unit === 0) return `${Math.round(size)} B`;
    const rounded = size < 10 ? size.toFixed(1).replace(/\.0$/, "") : String(Math.round(size));
    return `${rounded} ${units[unit]}`;
  };

  const agoText = (unix) => {
    const seconds = Math.max(0, Math.round(Date.now() / 1000 - unix));
    if (seconds < 90) return "just now";
    if (seconds < 5400) return `${Math.round(seconds / 60)} min ago`;
    if (seconds < 129600) return `${Math.round(seconds / 3600)} h ago`;
    return `${Math.round(seconds / 86400)} days ago`;
  };

  const plural = (count, one, many) => `${count} ${count === 1 ? one : many}`;

  const mono = (text) => ({ mono: text });

  const monoList = (values) =>
    values.flatMap((value, index) => (index === 0 ? [mono(value)] : [", ", mono(value)]));

  const fillList = (list, lines) => {
    list.replaceChildren(
      ...lines.map((line) => {
        const item = document.createElement("li");
        (Array.isArray(line) ? line : [line]).forEach((part) => {
          if (typeof part === "string") {
            item.appendChild(document.createTextNode(part));
          } else {
            const code = document.createElement("span");
            code.className = "font-monospace";
            code.textContent = part.mono;
            item.appendChild(code);
          }
        });
        return item;
      })
    );
  };

  const deleteLines = (data) => {
    const goes = [];
    const stays = [];
    const disks = data.disks.map((disk) => (disk.name === "main" ? `${disk.size_gb} GB` : `${disk.name} ${disk.size_gb} GB`));
    goes.push(`The VM and ${data.disks.length === 1 ? "its disk" : "its disks"} on ${data.host}: ${disks.join(", ")}`);
    if (data.snapshots == null) {
      goes.push("Its snapshots. Hot Dish couldn't reach the host to count them");
    } else if (data.snapshots.count > 0) {
      goes.push(`${plural(data.snapshots.count, "snapshot", "snapshots")}, newest "${data.snapshots.newest}" from ${agoText(data.snapshots.newest_at)}`);
    }
    if (data.addresses.length > 0) {
      goes.push([...monoList(data.addresses), ` ${data.addresses.length === 1 ? "goes" : "go"} back to the pool for the next VM`]);
    }
    if (data.tailscale != null) {
      const label = data.tailscale.ip ? ["Its Tailscale device, ", mono(data.tailscale.ip)] : ["Its Tailscale device"];
      if (data.tailscale.removed) goes.push(label);
      else stays.push([...label, ". Remove it in Tailscale, or set an OAuth client under Integrations so Hot Dish can"]);
    }
    if (data.backups.count > 0) {
      stays.push(
        `${plural(data.backups.count, "backup", "backups")} in your bucket, ${bytesText(data.backups.bytes)}, newest ${agoText(data.backups.newest_at)}. You can restore one as a new VM later`
      );
    } else {
      stays.push("No backups. Nothing of this VM is kept");
    }
    return { goes, stays };
  };

  const wireDeletePreview = (root) => {
    const modal = root.closest(".modal");
    if (!modal) return;
    let loaded = false;
    modal.addEventListener("show.bs.modal", () => {
      if (loaded) return;
      fetch(root.dataset.deletePreview, { headers: { Accept: "application/json" }, credentials: "same-origin" })
        .then((response) => (response.ok ? response.json() : Promise.reject(response.status)))
        .then((data) => {
          const { goes, stays } = deleteLines(data);
          fillList(root.querySelector("[data-delete-goes]"), goes);
          fillList(root.querySelector("[data-delete-stays]"), stays);
          root.querySelector("[data-delete-fallback]").classList.add("d-none");
          root.querySelector("[data-delete-lists]").classList.remove("d-none");
          loaded = true;
        })
        .catch(() => {});
    });
  };

  const init = () => {
    document.querySelectorAll("[data-delete-preview]").forEach(wireDeletePreview);
    document.querySelectorAll("[data-password-choice]").forEach(wirePasswordChoice);
    document.querySelectorAll("[data-ip-picker]").forEach(wireIpPicker);
    document.querySelectorAll("[data-move-address]").forEach(wireMoveAddress);
    document.querySelectorAll("[data-host-select]").forEach(wireHostFilter);
    document.querySelectorAll("[data-host-select]").forEach(wirePrivateNetworks);
    document.querySelectorAll("[data-job-id][data-reload-on-finish]").forEach(wireJobReload);
    document.querySelectorAll("[data-vm-charts]").forEach(wireCharts);
    document.querySelectorAll("[data-bandwidth-chart]").forEach(wireBandwidth);
    document.querySelectorAll("[data-console]").forEach(wireConsole);
    document.querySelectorAll("[data-vm-state]").forEach(wireVmState);
    document.querySelectorAll("[data-run-form]").forEach(wireRun);
    document.querySelectorAll("[data-connect-swap]").forEach(wireConnectSwap);
    wireSparks();
    wireProtectSwitch();
  };

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
