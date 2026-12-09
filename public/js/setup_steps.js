(() => {
  "use strict";

  const FINISHED = new Set(["succeeded", "failed", "cancelled", "canceled"]);
  const FAILED = new Set(["failed", "cancelled", "canceled"]);
  const STOPPED = "Stopped here.";

  const formatDuration = (value) => {
    const total = Math.max(0, Math.floor(value));
    if (total < 60) return `${total} s`;
    if (total < 3600) return total % 60 === 0 ? `${total / 60} min` : `${Math.floor(total / 60)} min ${total % 60} s`;
    const minutes = Math.floor((total % 3600) / 60);
    return minutes === 0 ? `${Math.floor(total / 3600)} h` : `${Math.floor(total / 3600)} h ${minutes} min`;
  };

  const sentenceCase = (text) => {
    const clean = String(text || "").trim();
    return clean ? clean.charAt(0).toUpperCase() + clean.slice(1) : clean;
  };

  const failedText = (error) => {
    const text = sentenceCase(error);
    if (!text) return STOPPED;
    return /[.?]$/.test(text) ? text : `${text}.`;
  };

  const wireSteps = (root) => {
    const hd = window.Hotdish;
    const list = root.querySelector("[data-setup-steps]");
    if (!hd || !list || list.dataset.setupBound === "1") return;
    list.dataset.setupBound = "1";
    const alert = root.querySelector("[data-setup-error]");
    const topic = `job:${root.dataset.jobId}`;
    let config = null;
    let rules = [];
    let index = {};
    let rows = [];
    let current = -1;
    let high = -1;
    let started = 0;
    let finished = false;
    let lastPhase = "";
    let timer = null;

    const load = () => {
      config = JSON.parse(list.dataset.setupSteps);
      rules = config.rules.map((rule) => ({ ...rule, regex: rule.r ? new RegExp(rule.r) : null }));
      index = {};
      config.steps.forEach((step, position) => {
        index[step.k] = position;
      });
      rows = Array.from(list.querySelectorAll("[data-step]")).map((element, position) => ({
        element,
        optional: config.steps[position].optional,
        status: element.dataset.status,
        acc: Number(element.dataset.seconds) || 0,
        seen: element.dataset.seen === "1",
        idle: element.dataset.idle || "",
        raw: ""
      }));
      current = rows.findIndex((row) => row.status === "running" || row.status === "failed");
      high = Number(list.dataset.high);
      if (!Number.isFinite(high)) high = -1;
      started = performance.now();
      lastPhase = "";
      finished = rows.some((row) => row.status === "failed");
    };

    const hidden = (row) => row.element.classList.contains("d-none");

    const timeText = (row, position) => {
      if (position === current && !finished && row.status === "running") {
        return formatDuration(row.acc + (performance.now() - started) / 1000);
      }
      return row.status !== "waiting" && row.acc > 0 ? formatDuration(row.acc) : "";
    };

    const paint = (position, status) => {
      const row = rows[position];
      const style = config.statuses[status];
      row.status = status;
      row.element.dataset.status = status;
      row.element.className = `${config.base} ${style.row}${hidden(row) ? " d-none" : ""}`.trim();
      if (status === "running") row.element.setAttribute("aria-current", "step");
      else row.element.removeAttribute("aria-current");
      const icon = row.element.querySelector("[data-step-icon]");
      icon.className = `d-inline-flex flex-shrink-0 align-self-center ${style.icon}`;
      icon.innerHTML = style.svg;
      const text = document.createElement("span");
      text.className = "visually-hidden";
      text.dataset.stepStatusText = "";
      text.textContent = style.text;
      icon.appendChild(text);
      row.element.querySelector("[data-step-time]").textContent = timeText(row, position);
    };

    const setDetail = (position, text) => {
      rows[position].element.querySelector("[data-step-detail]").textContent = text;
    };

    const tick = () => {
      if (finished || current < 0) return;
      rows[current].element.querySelector("[data-step-time]").textContent = timeText(rows[current], current);
    };

    const startTimer = () => {
      if (!timer) timer = setInterval(tick, 1000);
    };

    const stopTimer = () => {
      if (timer) clearInterval(timer);
      timer = null;
    };

    const bank = () => {
      if (current < 0) return;
      const now = performance.now();
      rows[current].acc += (now - started) / 1000;
      started = now;
    };

    const passed = (row) => (row.seen || !row.optional ? "done" : "skipped");

    const advance = (target, early) => {
      if (target === current) return;
      bank();
      if (current >= 0) setDetail(current, rows[current].idle);
      rows[target].element.classList.remove("d-none");
      if (!early) rows[target].seen = true;
      current = target;
      rows.forEach((row, position) => {
        if (hidden(row)) return;
        if (position === target) paint(position, "running");
        else paint(position, position < target ? passed(row) : "waiting");
      });
    };

    const findRule = (phase) => {
      const text = phase.trim().toLowerCase();
      return rules.find((rule) => (rule.regex ? rule.regex.test(text) : text.startsWith(rule.p)));
    };

    const showLive = (position, rule, phase) => {
      const row = rows[position];
      const raw = phase.trim().toLowerCase();
      if (row.raw && row.raw.startsWith(raw)) return;
      row.raw = raw;
      setDetail(position, (rule && rule.s) || sentenceCase(phase));
    };

    const onPhase = (phase) => {
      if (finished || !phase || phase === lastPhase) return;
      lastPhase = phase;
      const rule = findRule(phase);
      if (!rule) {
        if (current >= 0) showLive(current, null, phase);
        return;
      }
      const position = index[rule.k];
      if (position === undefined) return;
      const early = rule.e && high < 0;
      if (!early) high = Math.max(high, position);
      const target = early ? position : high;
      advance(target, early);
      startTimer();
      showLive(target, rule, phase);
    };

    const close = (status, error) => {
      if (finished) return;
      finished = true;
      bank();
      stopTimer();
      if (FAILED.has(status)) {
        if (current >= 0) {
          paint(current, "failed");
          setDetail(current, failedText(error));
        }
        if (alert) {
          alert.textContent = failedText(error);
          alert.classList.remove("d-none");
        }
        return;
      }
      rows.forEach((row, position) => {
        if (hidden(row)) return;
        paint(position, passed(row));
        setDetail(position, row.idle);
      });
    };

    const handler = (message) => {
      const data = message.data || {};
      if (message.type === "progress") {
        onPhase(String(data.phase || ""));
      } else if (message.type === "status") {
        const value = String(data.status || "");
        if (FINISHED.has(value)) {
          close(value, data.error);
          hd.unsubscribe(topic, handler);
        }
      }
    };

    load();
    if (current >= 0 && !finished) startTimer();
    hd.subscribe(topic, handler);

    hd.onReconnect(async () => {
      if (finished) return;
      try {
        const response = await fetch(location.href, { credentials: "same-origin", headers: { Accept: "text/html" } });
        if (!response.ok) return;
        const doc = new DOMParser().parseFromString(await response.text(), "text/html");
        const fresh = doc.querySelector("[data-setup-steps]");
        if (!fresh) {
          location.reload();
          return;
        }
        list.dataset.setupSteps = fresh.dataset.setupSteps;
        list.dataset.high = fresh.dataset.high;
        list.replaceChildren(...Array.from(fresh.children).map((child) => document.importNode(child, true)));
        const log = root.querySelector("[data-job-log]");
        const freshLog = doc.querySelector("[data-job-log]");
        if (log && freshLog) log.textContent = freshLog.textContent;
        load();
        if (current >= 0) startTimer();
      } catch (_error) {
        return;
      }
    });
  };

  const wireFollow = (root) => {
    const toggle = root.querySelector("[data-log-follow]");
    const log = root.querySelector("[data-job-log]");
    if (!toggle || !log || toggle.dataset.followBound === "1") return;
    toggle.dataset.followBound = "1";
    const nearBottom = () => log.scrollHeight - log.scrollTop - log.clientHeight < 40;
    const bottom = () => {
      log.scrollTop = log.scrollHeight;
    };
    let pinned = 0;
    bottom();
    new MutationObserver(() => {
      if (toggle.checked) bottom();
      else log.scrollTop = pinned;
    }).observe(log, { childList: true, characterData: true, subtree: true });
    log.addEventListener("scroll", () => {
      if (!toggle.checked) {
        pinned = log.scrollTop;
      } else if (!nearBottom()) {
        toggle.checked = false;
        pinned = log.scrollTop;
      }
    });
    toggle.addEventListener("change", () => {
      if (toggle.checked) bottom();
      else pinned = log.scrollTop;
    });
  };

  const init = () => {
    document.querySelectorAll("[data-job-id]").forEach((root) => {
      wireSteps(root);
      wireFollow(root);
    });
  };

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
