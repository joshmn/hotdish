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
