(function () {
  "use strict";

  var hub = window.Hotdish;
  var FINISHED = { succeeded: true, failed: true, cancelled: true, canceled: true };

  function reloadSoon() {
    setTimeout(function () { window.location.reload(); }, 750);
  }

  function wireJob(element) {
    var id = element.getAttribute("data-backups-job");
    if (!id || !hub || typeof hub.subscribe !== "function") return;
    var bar = element.querySelector("[data-backups-bar]");
    var phase = element.querySelector("[data-backups-phase]");
    var detail = element.querySelector("[data-backups-detail]");
    var meter = bar ? bar.parentElement : null;
    hub.subscribe("job:" + id, function (message) {
      var data = message.data || {};
      if (message.type === "progress") {
        if (phase && data.phase) phase.textContent = data.phase;
        var percent = typeof data.percent === "number" ? Math.max(0, Math.min(100, data.percent)) : null;
        if (percent !== null) {
          if (bar) bar.style.width = percent + "%";
          if (meter) meter.setAttribute("aria-valuenow", String(Math.round(percent)));
          if (detail) detail.textContent = (Math.round(percent * 10) / 10) + "%";
        }
      } else if (message.type === "status" && FINISHED[String(data.status || "")]) {
        reloadSoon();
      }
    });
  }

  function wireModal(modal) {
    var form = modal.querySelector("[data-backup-form]");
    if (!form) return;
    var submit = form.querySelector("[data-backup-submit]");

    modal.addEventListener("show.bs.modal", function (event) {
      var trigger = event.relatedTarget;
      if (trigger) {
        form.setAttribute("action", trigger.getAttribute("data-backup-action") || "");
        modal.querySelectorAll("[data-backup-label]").forEach(function (label) {
          label.textContent = trigger.getAttribute("data-backup-label") || "";
        });
      }
      if (submit) submit.disabled = false;
    });

    form.addEventListener("submit", function () {
      if (submit) submit.disabled = true;
    });
  }

  function currentUrl() {
    return new URL(window.location.href);
  }

  function replaceQuery(change) {
    if (!window.history || typeof window.history.replaceState !== "function") return;
    var url = currentUrl();
    change(url.searchParams);
    url.hash = "";
    window.history.replaceState(null, "", url.pathname + (url.search || ""));
  }

  function wireRestorePanel(panel) {
    var form = panel.querySelector("[data-restore-form]");
    if (!form) return;
    var modes = form.querySelectorAll("[data-restore-mode]");
    var fresh = form.querySelector("[data-restore-new]");
    var over = form.querySelector("[data-restore-over]");
    var name = form.querySelector("[data-restore-name]");
    var host = form.querySelector("[data-restore-host]");
    var typed = form.querySelector("[data-restore-typed]");
    var submit = form.querySelector("[data-restore-submit]");
    var estimate = form.querySelector("[data-restore-estimate]");
    var title = panel.querySelector("#restore_title");
    var vmName = form.getAttribute("data-restore-vm") || "";
    var vmHost = form.getAttribute("data-restore-vm-host");
    var ready = form.getAttribute("data-restore-ready") === "1";
    var canNew = form.getAttribute("data-restore-can-new") === "1";

    function mode() {
      var checked = form.querySelector("[data-restore-mode]:checked");
      return checked ? checked.value : "new";
    }

    function estimates() {
      try {
        return JSON.parse(form.getAttribute("data-restore-estimates") || "{}");
      } catch (error) {
        return {};
      }
    }

    function toggle(group, on) {
      if (!group) return;
      group.classList.toggle("d-none", !on);
      group.disabled = !on;
    }

    function refresh() {
      var replacing = mode() === "in_place";
      form.querySelectorAll("[data-restore-card]").forEach(function (card) {
        var radio = card.querySelector("[data-restore-mode]");
        card.classList.toggle("border-primary", !!radio && radio.checked);
      });
      toggle(fresh, !replacing);
      toggle(over, replacing);
      var ok = ready;
      if (replacing) {
        submit.textContent = "Restore over " + vmName;
        ok = ok && !!typed && typed.value.trim() === typed.getAttribute("data-confirm-name");
      } else {
        var chosen = name ? name.value.trim() : "";
        submit.textContent = chosen ? "Restore as " + chosen : "Restore as a new VM";
        ok = ok && canNew && chosen !== "";
      }
      submit.disabled = !ok;
      if (estimate) {
        var map = estimates();
        var key = replacing && vmHost ? vmHost : (host ? host.value : "");
        estimate.textContent = map[key] || estimate.getAttribute("data-restore-fallback") || "";
      }
    }

    function mark(id) {
      document.querySelectorAll("[data-restore-open]").forEach(function (link) {
        var on = id !== null && link.getAttribute("data-restore-id") === id;
        link.classList.toggle("btn-outline-primary", on);
        link.classList.toggle("btn-outline-secondary", !on);
        link.textContent = on ? "Selected" : "Restore";
        if (on) link.setAttribute("aria-current", "true");
        else link.removeAttribute("aria-current");
      });
      document.querySelectorAll("[data-restore-row]").forEach(function (row) {
        row.classList.toggle("bg-primary-subtle", id !== null && row.getAttribute("data-restore-id") === id);
      });
    }

    function open(link) {
      form.setAttribute("action", link.getAttribute("data-restore-action") || "");
      form.setAttribute("data-restore-estimates", link.getAttribute("data-restore-estimates") || "{}");
      if (estimate) estimate.setAttribute("data-restore-fallback", link.getAttribute("data-restore-fallback") || "");
      var label = panel.querySelector("[data-restore-label]");
      if (label) label.textContent = link.getAttribute("data-restore-label") || "";
      var age = panel.querySelector("[data-restore-age]");
      if (age) age.textContent = link.getAttribute("data-restore-age") || "";
      var wanted = link.getAttribute("data-restore-host");
      if (host && wanted) {
        var match = Array.from(host.options).some(function (option) { return option.value === wanted && !option.disabled; });
        if (match) {
          host.value = wanted;
          host.dispatchEvent(new Event("change"));
        }
      }
      if (typed) typed.value = "";
      panel.classList.remove("d-none");
      layout(true);
      mark(link.getAttribute("data-restore-id"));
      refresh();
      replaceQuery(function (params) { params.set("restore", link.getAttribute("data-restore-id")); });
      if (typeof panel.scrollIntoView === "function") panel.scrollIntoView({ block: "nearest" });
      if (title) title.focus({ preventScroll: true });
    }

    function layout(open) {
      var main = document.querySelector("[data-restore-main]");
      var side = document.querySelector("[data-restore-side]");
      if (main) {
        main.classList.toggle("col-lg-8", open);
        main.classList.toggle("col-12", !open);
      }
      if (side) side.classList.toggle("d-none", !open);
    }

    function close() {
      panel.classList.add("d-none");
      layout(false);
      mark(null);
      replaceQuery(function (params) { params.delete("restore"); });
    }

    document.querySelectorAll("[data-restore-open]").forEach(function (link) {
      link.addEventListener("click", function (event) {
        event.preventDefault();
        open(link);
      });
    });

    var closer = panel.querySelector("[data-restore-close]");
    if (closer) {
      closer.addEventListener("click", function (event) {
        event.preventDefault();
        close();
      });
    }

    form.addEventListener("input", refresh);
    form.addEventListener("change", refresh);
    form.addEventListener("submit", function () {
      submit.disabled = true;
    });
    refresh();
  }

  function wireRestoreList(list) {
    var filters = document.querySelectorAll("[data-restore-filter]");
    var older = list.querySelector("[data-restore-older]");
    var limit = parseInt(list.getAttribute("data-restore-limit"), 10) || 20;
    var show = "all";
    filters.forEach(function (link) {
      if (link.classList.contains("active")) show = link.getAttribute("data-restore-filter");
    });
    var expanded = currentUrl().searchParams.get("older") === "1";

    function apply() {
      var matched = 0;
      var visible = 0;
      list.querySelectorAll("[data-restore-row]").forEach(function (row) {
        var kind = row.getAttribute("data-restore-kind") + "s";
        var match = show === "all" || kind === show;
        if (match) matched += 1;
        var shown = match && (expanded || matched <= limit);
        if (shown) visible += 1;
        row.classList.toggle("d-none", !shown);
      });
      list.querySelectorAll("[data-restore-day]").forEach(function (day) {
        var any = day.querySelector("[data-restore-row]:not(.d-none)");
        day.classList.toggle("d-none", !any);
      });
      list.querySelectorAll("[data-restore-none]").forEach(function (message) {
        message.classList.toggle("d-none", !(visible === 0 && message.getAttribute("data-restore-none") === show));
      });
      filters.forEach(function (link) {
        var on = link.getAttribute("data-restore-filter") === show;
        link.classList.toggle("active", on);
        if (on) link.setAttribute("aria-current", "true");
        else link.removeAttribute("aria-current");
      });
      if (older) {
        var count = expanded ? 0 : Math.max(0, matched - limit);
        var number = older.querySelector("[data-restore-older-count]");
        if (number) number.textContent = String(count);
        older.classList.toggle("d-none", count === 0);
      }
    }

    filters.forEach(function (link) {
      link.addEventListener("click", function (event) {
        event.preventDefault();
        show = link.getAttribute("data-restore-filter");
        expanded = false;
        apply();
        replaceQuery(function (params) {
          if (show === "all") params.delete("show");
          else params.set("show", show);
          params.delete("older");
        });
      });
    });

    if (older) {
      older.addEventListener("click", function (event) {
        event.preventDefault();
        expanded = true;
        apply();
        replaceQuery(function (params) { params.set("older", "1"); });
      });
    }

    apply();
  }

  function wireScheduleGroup(group) {
    var modes = group.querySelectorAll("[data-schedule-mode]");
    var fields = group.querySelector("[data-schedule-fields]");
    if (!fields || modes.length === 0) return;

    function refresh() {
      var useDefaults = Array.from(modes).some(function (mode) { return mode.checked && mode.value === "defaults"; });
      fields.querySelectorAll("input, select").forEach(function (input) { input.disabled = useDefaults; });
    }

    modes.forEach(function (mode) { mode.addEventListener("change", refresh); });
    refresh();
  }

  function openSchedule() {
    var form = document.getElementById("schedule-form");
    if (!form) return;
    if (window.bootstrap && window.bootstrap.Collapse) {
      window.bootstrap.Collapse.getOrCreateInstance(form, { toggle: false }).show();
    } else {
      form.classList.add("show");
    }
    var section = document.getElementById("schedule");
    if (section) section.scrollIntoView({ block: "start" });
  }

  document.querySelectorAll("[data-schedule-open]").forEach(function (link) {
    link.addEventListener("click", function (event) {
      event.preventDefault();
      if (window.history && window.history.replaceState) window.history.replaceState(null, "", "#schedule");
      openSchedule();
    });
  });
  if (window.location.hash === "#schedule") openSchedule();

  document.querySelectorAll("[data-schedule-group]").forEach(wireScheduleGroup);
  document.querySelectorAll("[data-backups-job]").forEach(wireJob);
  document.querySelectorAll("[data-backup-modal]").forEach(wireModal);
  document.querySelectorAll("[data-restore-panel]").forEach(wireRestorePanel);
  document.querySelectorAll("[data-restore-list]").forEach(wireRestoreList);

  if (hub && typeof hub.onReconnect === "function" && document.querySelector("[data-backups-job]")) {
    hub.onReconnect(reloadSoon);
  }
})();
