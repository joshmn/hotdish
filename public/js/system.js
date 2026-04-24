(() => {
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
    const copy = event.target.closest("[data-copy]");
    if (copy) {
      const source = document.querySelector(copy.dataset.copy);
      if (source && navigator.clipboard) {
        navigator.clipboard.writeText(source.value).then(() => {
          const label = copy.textContent;
          copy.textContent = "Copied";
          setTimeout(() => { copy.textContent = label; }, 1500);
        });
      }
      return;
    }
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
      .then(response => response.json())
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

  document.addEventListener("change", event => {
    const target = event.target;
    if (!target.matches || !target.matches("[data-submit-on-change]")) return;
    const form = target.closest("form");
    if (form) form.requestSubmit();
  });

  document.addEventListener("hidden.bs.modal", event => {
    const input = event.target.querySelector("[data-confirm-input]");
    if (!input) return;
    input.value = "";
    const submit = document.querySelector(input.dataset.confirmSubmit);
    if (submit) submit.disabled = true;
  });
})();
