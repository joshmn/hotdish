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
    hub.subscribe("job:" + id, function (message) {
      var data = message.data || {};
      if (message.type === "progress") {
        if (phase && data.phase) phase.textContent = data.phase;
        var percent = typeof data.percent === "number" ? Math.max(0, Math.min(100, data.percent)) : null;
        if (percent !== null) {
          if (bar) {
            bar.style.width = percent + "%";
            bar.setAttribute("aria-valuenow", String(Math.round(percent)));
          }
          if (detail) detail.textContent = (Math.round(percent * 10) / 10) + "%";
        }
      } else if (message.type === "status" && FINISHED[String(data.status || "")]) {
        reloadSoon();
      }
    });
  }

  function wireRestoreModal() {
    var modal = document.getElementById("restore-modal");
    if (!modal) return;
    var form = modal.querySelector("[data-restore-form]");
    var label = modal.querySelector("[data-restore-label]");
    var fresh = modal.querySelector("[data-restore-new]");
    var confirm = modal.querySelector("[data-restore-confirm]");
    var name = modal.querySelector("#restore_name");
    var typed = modal.querySelector("#restore_typed");
    var submit = modal.querySelector("[data-restore-submit]");
    var vmName = form.getAttribute("data-vm-name");

    function mode() {
      var checked = form.querySelector('input[name="mode"]:checked');
      return checked ? checked.value : "new";
    }

    function refresh() {
      var inPlace = mode() === "in_place";
      fresh.classList.toggle("d-none", inPlace);
      confirm.classList.toggle("d-none", !inPlace);
      if (inPlace) {
        submit.disabled = typed.value.trim() !== vmName;
      } else {
        submit.disabled = name.value.trim() === "";
      }
    }

    modal.addEventListener("show.bs.modal", function (event) {
      var trigger = event.relatedTarget;
      if (trigger) {
        form.setAttribute("action", trigger.getAttribute("data-restore-url"));
        label.textContent = trigger.getAttribute("data-restore-label") || "";
      }
      typed.value = "";
      name.value = "";
      var first = form.querySelector('input[name="mode"][value="new"]');
      if (first) first.checked = true;
      refresh();
    });

    form.addEventListener("input", refresh);
    form.addEventListener("change", refresh);
  }

  document.querySelectorAll("[data-backups-job]").forEach(wireJob);
  wireRestoreModal();

  if (hub && typeof hub.onReconnect === "function" && document.querySelector("[data-backups-job]")) {
    hub.onReconnect(reloadSoon);
  }
})();
