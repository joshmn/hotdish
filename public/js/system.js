(() => {
  const origin = document.querySelector("[data-panel-origin]");
  if (origin) origin.textContent = location.origin;

  document.querySelectorAll("[data-speed-test]").forEach(panel => {
    const result = panel.querySelector("[data-speed-result]");
    const start = panel.querySelector("[data-speed-start]");
    const url = new URL(start.action);
    url.searchParams.set("speed_status", panel.dataset.speedTest);
    const refresh = async () => {
      try {
        const response = await fetch(url, { cache: "no-store" });
        if (!response.ok) throw new Error();
        const page = new DOMParser().parseFromString(await response.text(), "text/html");
        const status = page.querySelector("[data-speed-state]");
        if (!status) throw new Error();
        if (result.firstElementChild.outerHTML !== status.outerHTML) result.replaceChildren(status);
        start.hidden = status.dataset.speedState === "running";
        if (start.hidden) setTimeout(refresh, 1000);
      } catch {
        const message = document.createElement("p");
        message.className = "text-danger small";
        message.textContent = "Couldn't refresh the speed test. Reload this page to check its status.";
        result.append(message);
      }
    };
    if (start.hidden) setTimeout(refresh, 1000);
  });

  const toggleSecret = (field, editing) => {
    const shown = field.querySelector("[data-secret-set]");
    const edit = field.querySelector("[data-secret-edit]");
    const input = field.querySelector("[data-secret-input]");
    if (!shown || !edit || !input) return;
    shown.classList.toggle("d-none", editing);
    edit.classList.toggle("d-none", !editing);
    input.disabled = !editing;
    if (editing) {
      input.focus();
    } else {
      input.value = "";
    }
  };

  document.addEventListener("click", event => {
    const replace = event.target.closest("[data-secret-replace]");
    if (replace) {
      toggleSecret(replace.closest("[data-secret]"), true);
      return;
    }
    const cancel = event.target.closest("[data-secret-cancel]");
    if (cancel) toggleSecret(cancel.closest("[data-secret]"), false);
  });

  document.addEventListener("click", event => {
    const button = event.target.closest("[data-integration-test]");
    if (!button || !window.fetch) return;
    const form = button.closest("[data-integration-form]");
    const result = form && form.querySelector("[data-integration-result]");
    if (!form || !result) return;
    event.preventDefault();
    const label = button.textContent;
    button.disabled = true;
    button.textContent = "Testing";
    result.replaceChildren();
    const show = (ok, message) => {
      const alert = document.createElement("div");
      alert.className = ok ? "alert alert-success" : "alert alert-danger";
      alert.setAttribute("role", "alert");
      alert.textContent = message;
      result.replaceChildren(alert);
    };
    fetch(button.formAction, {
      method: "POST",
      headers: { "Accept": "application/json" },
      body: new URLSearchParams(new FormData(form)),
      credentials: "same-origin"
    })
      .then(response => response.text().then(text => {
        try {
          return JSON.parse(text);
        } catch (error) {
          const reason = text.trim() || `the panel answered ${response.status}`;
          return { ok: false, message: `The test didn't run: ${reason}.` };
        }
      }))
      .then(data => show(data.ok, data.message))
      .catch(() => show(false, "The test didn't finish. Check your connection, then try again."))
      .finally(() => {
        button.disabled = false;
        button.textContent = label;
      });
  });

  document.addEventListener("input", event => {
    const input = event.target.closest("[data-confirm-input]");
    if (!input) return;
    const submit = document.querySelector(input.dataset.confirmSubmit);
    if (submit) submit.disabled = input.value !== input.dataset.confirmValue;
  });

  document.addEventListener("hidden.bs.modal", event => {
    const input = event.target.querySelector("[data-confirm-input]");
    if (!input) return;
    input.value = "";
    const submit = document.querySelector(input.dataset.confirmSubmit);
    if (submit) submit.disabled = true;
  });
})();
