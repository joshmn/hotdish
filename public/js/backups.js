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
    var confirm = form.querySelector("[data-confirm-name]");
    var required = form.querySelector("[data-backup-required]");
    var blocked = submit ? submit.disabled && !confirm : false;

    function refresh() {
      if (!submit || blocked) return;
      var ok = true;
      if (confirm) ok = ok && confirm.value.trim() === confirm.getAttribute("data-confirm-name");
      if (required) ok = ok && required.value.trim() !== "";
      submit.disabled = !ok;
    }

    modal.addEventListener("show.bs.modal", function (event) {
      var trigger = event.relatedTarget;
      if (trigger) {
        form.setAttribute("action", trigger.getAttribute("data-backup-action") || "");
        modal.querySelectorAll("[data-backup-label]").forEach(function (label) {
          label.textContent = trigger.getAttribute("data-backup-label") || "";
        });
        var hostSelect = form.querySelector("[data-backup-host-select]");
        var hostId = trigger.getAttribute("data-backup-host");
        if (hostSelect && hostId) {
          var known = Array.from(hostSelect.options).some(function (option) { return option.value === hostId; });
          if (known) {
            hostSelect.value = hostId;
            hostSelect.dispatchEvent(new Event("change"));
          }
        }
      }
      if (confirm) confirm.value = "";
      if (required && required.hasAttribute("data-default")) required.value = required.getAttribute("data-default");
      refresh();
    });

    modal.addEventListener("shown.bs.modal", function () {
      var focus = confirm || required;
      if (focus) focus.focus();
    });

    form.addEventListener("input", refresh);
    form.addEventListener("submit", function () {
      if (submit) submit.disabled = true;
    });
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

  document.querySelectorAll("[data-schedule-group]").forEach(wireScheduleGroup);
  document.querySelectorAll("[data-backups-job]").forEach(wireJob);
  document.querySelectorAll("[data-backup-modal]").forEach(wireModal);

  if (hub && typeof hub.onReconnect === "function" && document.querySelector("[data-backups-job]")) {
    hub.onReconnect(reloadSoon);
  }
})();
