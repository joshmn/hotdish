(() => {
  "use strict";

  const BACKOFF_START = 1000;
  const BACKOFF_MAX = 30000;
  const handlers = new Map();
  const reconnectHandlers = new Set();
  let socket = null;
  let attempt = 0;
  let timer = null;
  let everConnected = false;
  let stopped = false;

  const socketUrl = () => `${location.protocol === "https:" ? "wss:" : "ws:"}//${location.host}/ws`;

  const send = (payload) => {
    if (socket && socket.readyState === WebSocket.OPEN) {
      socket.send(JSON.stringify(payload));
    }
  };

  const dispatch = (message) => {
    const set = handlers.get(message.topic);
    if (!set) return;
    Array.from(set).forEach((fn) => {
      try {
        fn(message);
      } catch (error) {
        console.error("hotdish handler failed", error);
      }
    });
  };

  const delay = () => {
    const base = Math.min(BACKOFF_MAX, BACKOFF_START * 2 ** attempt);
    return base + Math.random() * base * 0.3;
  };

  const scheduleReconnect = () => {
    if (stopped || timer || handlers.size === 0) return;
    timer = setTimeout(() => {
      timer = null;
      connect();
    }, delay());
    attempt += 1;
  };

  const connect = () => {
    if (stopped || socket || handlers.size === 0) return;
    const ws = new WebSocket(socketUrl());
    socket = ws;
    ws.addEventListener("open", () => {
      if (socket !== ws) return;
      attempt = 0;
      handlers.forEach((_set, topic) => send({ op: "subscribe", topic }));
      if (everConnected) {
        reconnectHandlers.forEach((fn) => {
          try {
            fn();
          } catch (error) {
            console.error("hotdish reconnect handler failed", error);
          }
        });
      }
      everConnected = true;
    });
    ws.addEventListener("message", (event) => {
      let message;
      try {
        message = JSON.parse(event.data);
      } catch (_error) {
        return;
      }
      if (message && typeof message.topic === "string") dispatch(message);
    });
    ws.addEventListener("close", (event) => {
      if (socket === ws) socket = null;
      if (event.code === 1008) {
        stopped = true;
        return;
      }
      scheduleReconnect();
    });
    ws.addEventListener("error", () => {});
  };

  const subscribe = (topic, fn) => {
    let set = handlers.get(topic);
    const isNew = !set;
    if (!set) {
      set = new Set();
      handlers.set(topic, set);
    }
    if (typeof fn === "function") set.add(fn);
    if (isNew) send({ op: "subscribe", topic });
    connect();
    return () => unsubscribe(topic, fn);
  };

  const unsubscribe = (topic, fn) => {
    const set = handlers.get(topic);
    if (!set) return;
    if (typeof fn === "function") set.delete(fn);
    else set.clear();
    if (set.size === 0) {
      handlers.delete(topic);
      send({ op: "unsubscribe", topic });
    }
  };

  const onReconnect = (fn) => {
    reconnectHandlers.add(fn);
    return () => reconnectHandlers.delete(fn);
  };

  const csrf = () => {
    const meta = document.querySelector('meta[name="csrf-token"]');
    return meta ? meta.getAttribute("content") || "" : "";
  };

  const post = (url, body) => {
    const headers = { "X-CSRF-Token": csrf(), Accept: "application/json" };
    const options = { method: "POST", headers, credentials: "same-origin" };
    if (body instanceof FormData || typeof body === "string") {
      options.body = body;
    } else if (body !== undefined && body !== null) {
      headers["Content-Type"] = "application/json";
      options.body = JSON.stringify(body);
    }
    return fetch(url, options);
  };

  const dig = (value, path) =>
    path.split(".").reduce((current, key) => (current === null || current === undefined ? undefined : current[key]), value);

  const formatBytes = (value) => {
    let size = Number(value);
    if (!Number.isFinite(size)) return "-";
    const units = ["B", "KB", "MB", "GB", "TB", "PB"];
    let unit = 0;
    while (size >= 1024 && unit < units.length - 1) {
      size /= 1024;
      unit += 1;
    }
    if (unit === 0) return `${Math.round(size)} B`;
    const digits = size < 10 ? 1 : 0;
    return `${String(Number(size.toFixed(digits)))} ${units[unit]}`;
  };

  const formatValue = (value, format) => {
    if (value === null || value === undefined || value === "") return "-";
    const number = Number(value);
    switch (format) {
      case "percent":
        return Number.isFinite(number) ? `${Math.round(number)}%` : "-";
      case "bytes":
        return formatBytes(number);
      case "rate":
        return Number.isFinite(number) ? `${formatBytes(number)}/s` : "-";
      case "number":
        return Number.isFinite(number) ? number.toLocaleString() : "-";
      default:
        return String(value);
    }
  };

  const wireLive = (element) => {
    if (element.dataset.liveBound === "1") return;
    const [topic, path, format] = (element.dataset.live || "").split("|").map((part) => part.trim());
    if (!topic || !path) return;
    element.dataset.liveBound = "1";
    subscribe(topic, (message) => {
      if (message.type !== "stats") return;
      element.textContent = formatValue(dig(message.data, path), format);
    });
  };

  const appendLog = (log, line) => {
    const nearBottom = log.scrollHeight - log.scrollTop - log.clientHeight < 40;
    log.appendChild(document.createTextNode(`${line}\n`));
    if (nearBottom) log.scrollTop = log.scrollHeight;
  };

  const setProgress = (container, percent) => {
    const bar = container.classList.contains("progress-bar") ? container : container.querySelector(".progress-bar");
    if (!bar) return;
    const value = Math.max(0, Math.min(100, Number(percent) || 0));
    bar.classList.remove("progress-bar-striped", "progress-bar-animated");
    bar.style.width = `${value}%`;
    bar.setAttribute("aria-valuenow", String(Math.round(value)));
    if (bar.parentElement && bar.parentElement.classList.contains("progress")) {
      bar.parentElement.setAttribute("aria-valuenow", String(Math.round(value)));
    }
  };

  const formatDuration = (value) => {
    const total = Math.max(0, Math.floor(Number(value)));
    if (total < 60) return `${total}s`;
    if (total < 3600) return total % 60 === 0 ? `${Math.floor(total / 60)}m` : `${Math.floor(total / 60)}m ${total % 60}s`;
    const minutes = Math.floor((total % 3600) / 60);
    return minutes === 0 ? `${Math.floor(total / 3600)}h` : `${Math.floor(total / 3600)}h ${minutes}m`;
  };

  const known = (value) => value !== null && value !== undefined && Number.isFinite(Number(value));

  const jobDetail = (data) => {
    if (!known(data.bytes_total)) return "";
    let text = `. ${formatBytes(known(data.bytes_done) ? data.bytes_done : 0)} of ${formatBytes(data.bytes_total)}`;
    if (known(data.rate)) text += ` at ${formatBytes(data.rate)}/s`;
    if (known(data.eta_seconds)) text += `. About ${formatDuration(data.eta_seconds)} left`;
    return `${text}.`;
  };

  const FINISHED = new Set(["succeeded", "failed", "cancelled", "canceled"]);

  const wireJob = (element) => {
    if (element.dataset.jobBound === "1") return;
    const id = element.dataset.jobId;
    if (!id) return;
    element.dataset.jobBound = "1";
    const topic = `job:${id}`;
    const log = element.querySelector("[data-job-log]");
    const progress = element.querySelector("[data-job-progress]");
    const status = element.querySelector("[data-job-status]");
    const phase = element.querySelector("[data-job-phase]");
    const percentText = element.querySelector("[data-job-percent]");
    const detail = element.querySelector("[data-job-detail]");
    const handler = (message) => {
      const data = message.data || {};
      if (message.type === "log" && log && typeof data.line === "string") {
        appendLog(log, data.line);
      } else if (message.type === "progress") {
        const hasPercent = known(data.percent);
        if (progress && hasPercent) setProgress(progress, data.percent);
        if (percentText && hasPercent) percentText.textContent = formatValue(Math.max(0, Math.min(100, Number(data.percent))), "percent");
        if (phase && data.phase) phase.textContent = data.phase;
        if (detail) detail.textContent = jobDetail(data);
      } else if (message.type === "status") {
        const value = String(data.status || "");
        if (status) status.textContent = value.replace(/_/g, " ");
        if (value === "succeeded" && progress) setProgress(progress, 100);
        if (value === "succeeded" && element.hasAttribute("data-reload-on-success")) {
          location.reload();
          return;
        }
        if (FINISHED.has(value)) unsubscribe(topic, handler);
      }
    };
    subscribe(topic, handler);
  };

  const confirmMatches = (form) => {
    const input = form.querySelector('[name="confirm_name"]');
    return !!input && input.value === form.dataset.confirmName;
  };

  const syncConfirm = (form) => {
    const matches = confirmMatches(form);
    form.querySelectorAll('[type="submit"]').forEach((button) => {
      button.disabled = !matches;
    });
  };

  const wireConfirm = (form) => {
    if (form.dataset.confirmBound === "1") return;
    form.dataset.confirmBound = "1";
    syncConfirm(form);
  };

  const scan = (root = document) => {
    root.querySelectorAll("[data-job-id]").forEach(wireJob);
    root.querySelectorAll("[data-live]").forEach(wireLive);
    root.querySelectorAll("form[data-confirm-name]").forEach(wireConfirm);
  };

  document.addEventListener("input", (event) => {
    const form = event.target.closest ? event.target.closest("form[data-confirm-name]") : null;
    if (form) syncConfirm(form);
  });

  document.addEventListener("submit", (event) => {
    const form = event.target;
    if (form.matches && form.matches("form[data-confirm-name]") && !confirmMatches(form)) {
      event.preventDefault();
      syncConfirm(form);
    }
  });

  document.addEventListener("change", (event) => {
    const target = event.target;
    if (!target.matches || !target.matches("[data-submit-on-change]")) return;
    const form = target.closest("form");
    if (form) form.requestSubmit();
  });

  document.addEventListener("hidden.bs.modal", (event) => {
    event.target.querySelectorAll("form[data-confirm-name]").forEach((form) => {
      form.reset();
      syncConfirm(form);
    });
  });

  document.addEventListener("click", (event) => {
    const button = event.target.closest ? event.target.closest("[data-copy]") : null;
    if (!button) return;
    const source = document.querySelector(button.dataset.copy);
    if (!source || !navigator.clipboard) return;
    const text = source.matches("input, textarea") ? source.value : source.textContent.trim();
    if (!button.dataset.copyLabel) button.dataset.copyLabel = button.textContent;
    navigator.clipboard.writeText(text).then(() => {
      button.textContent = "Copied";
      clearTimeout(button.copyTimer);
      button.copyTimer = setTimeout(() => { button.textContent = button.dataset.copyLabel; }, 1500);
    });
  });

  document.addEventListener("click", (event) => {
    const button = event.target.closest ? event.target.closest("[data-suggest-name]") : null;
    if (!button) return;
    const field = document.querySelector(button.dataset.suggestName);
    if (!field) return;
    button.disabled = true;
    fetch("/vms/new/name", { credentials: "same-origin", headers: { Accept: "text/plain" } })
      .then((response) => (response.ok ? response.text() : Promise.reject(response.status)))
      .then((name) => {
        field.value = name.trim();
        field.dispatchEvent(new Event("input", { bubbles: true }));
      })
      .catch(() => {})
      .finally(() => { button.disabled = false; });
  });

  window.addEventListener("online", () => {
    if (!socket && !stopped && handlers.size > 0) {
      if (timer) {
        clearTimeout(timer);
        timer = null;
      }
      attempt = 0;
      connect();
    }
  });

  window.Hotdish = { subscribe, unsubscribe, onReconnect, csrf, post, scan };

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", () => scan());
  } else {
    scan();
  }
})();
(() => {
  "use strict";
  const reveal = () => {
    document.querySelectorAll("[data-tabs-scroll]").forEach(list => {
      const active = list.querySelector(".nav-link.active");
      if (!active || list.scrollWidth <= list.clientWidth) return;
      const box = list.getBoundingClientRect();
      const tab = active.getBoundingClientRect();
      list.scrollLeft = Math.max(0, list.scrollLeft + tab.left - box.left - (box.width - tab.width) / 2);
    });
  };
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", reveal);
  } else {
    reveal();
  }
})();
