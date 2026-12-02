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

  const wireHostFilter = (hostSelect) => {
    const form = hostSelect.closest("form");
    const select = form ? form.querySelector("[data-ip-select]") : null;
    if (!select) return;
    const filter = () => {
      const host = hostSelect.value;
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

  const wireSubmitOnChange = () => {
    document.addEventListener("change", (event) => {
      const target = event.target;
      if (!target.matches || !target.matches("[data-submit-on-change]")) return;
      const form = target.closest("form");
      if (form) form.requestSubmit();
    });
  };

  const wireProtectSwitch = () => {
    document.addEventListener("hidden.bs.modal", (event) => {
      document.querySelectorAll("[data-protect-switch]").forEach((toggle) => {
        if (toggle.dataset.bsTarget === `#${event.target.id}`) toggle.checked = true;
      });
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
    api.subscribe(`vm:${element.dataset.vmState}`, (message) => {
      if (message.type === "state" && message.data) {
        status = message.data.status || status;
        if (status !== "ready") setBadge(element, status);
      } else if (message.type === "stats" && isStats(message.data) && status === "ready") {
        setBadge(element, liveState(message.data.state, element.dataset.vmDesired));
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
        .then((response) => response.json().then((body) => ({ ok: response.ok, body })))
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
      const host = hostSelect.value;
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
        if (box.checked && hostSelect.value === "") {
          hostSelect.value = choice.dataset.hostId;
          hostSelect.dispatchEvent(new Event("change"));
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

  const wireNewVm = (form) => {
    const review = (key) => document.querySelector(`[data-review="${key}"]`);
    const setReview = (key, value) => {
      const element = review(key);
      if (element) element.textContent = value;
    };
    const field = (id) => form.querySelector(`#${id}`);
    const custom = form.querySelector("[data-size-custom]");
    const presets = Array.from(form.querySelectorAll("[data-size-preset]"));

    const showSize = () => {
      const memory = field("vm_ram").value.trim();
      const disk = field("vm_disk").value.trim();
      setReview("size", `${field("vm_vcpus").value} vCPU, ${memory}, ${disk}`);
    };

    const pickSize = () => {
      const chosen = presets.find((radio) => radio.checked);
      if (!chosen) return;
      const isCustom = chosen.value === "custom";
      if (custom) custom.classList.toggle("d-none", !isCustom);
      if (!isCustom) {
        field("vm_vcpus").value = chosen.dataset.vcpus;
        field("vm_ram").value = chosen.dataset.ram;
        field("vm_disk").value = chosen.dataset.disk;
      }
      showSize();
    };

    const showSystem = () => {
      const select = field("vm_os");
      const option = select && select.options[select.selectedIndex];
      if (option) setReview("os", option.textContent);
    };

    const showHost = () => {
      const select = field("vm_host");
      if (!select) return;
      const option = select.options[select.selectedIndex];
      setReview("host", select.value === "" ? "Best fit" : option.textContent);
    };

    const showAddress = () => {
      const pick = form.querySelector("[data-ip-mode][value=pick]");
      const select = form.querySelector("[data-ip-select]");
      const next = form.querySelector("[data-ip-next]");
      if (pick && pick.checked && select) setReview("address", select.value);
      else setReview("address", capitalize(next && next.textContent.trim() ? next.textContent.trim() : "none free"));
    };

    presets.forEach((radio) => radio.addEventListener("change", pickSize));
    ["vm_vcpus", "vm_ram", "vm_disk"].forEach((id) => field(id).addEventListener("input", showSize));
    const system = field("vm_os");
    if (system) system.addEventListener("change", showSystem);
    const host = field("vm_host");
    if (host) host.addEventListener("change", () => {
      showHost();
      showAddress();
    });
    form.addEventListener("change", (event) => {
      if (event.target.matches && event.target.matches("[data-ip-mode], [data-ip-select]")) showAddress();
    });
    showSize();
    showSystem();
    showHost();
    showAddress();
  };

  const init = () => {
    document.querySelectorAll("[data-password-choice]").forEach(wirePasswordChoice);
    document.querySelectorAll("[data-ip-picker]").forEach(wireIpPicker);
    document.querySelectorAll("[data-host-select]").forEach(wireHostFilter);
    document.querySelectorAll("[data-host-select]").forEach(wirePrivateNetworks);
    document.querySelectorAll("[data-job-id][data-reload-on-finish]").forEach(wireJobReload);
    document.querySelectorAll("[data-vm-charts]").forEach(wireCharts);
    document.querySelectorAll("[data-bandwidth-chart]").forEach(wireBandwidth);
    document.querySelectorAll("[data-console]").forEach(wireConsole);
    document.querySelectorAll("[data-vm-state]").forEach(wireVmState);
    document.querySelectorAll("[data-run-form]").forEach(wireRun);
    document.querySelectorAll("[data-new-vm]").forEach(wireNewVm);
    wireSparks();
    wireSubmitOnChange();
    wireProtectSwitch();
  };

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
