(() => {
  document.querySelectorAll("[data-images-switch]").forEach(input => {
    input.addEventListener("change", () => {
      const form = input.closest("form");
      if (form) form.requestSubmit();
    });
  });

  document.querySelectorAll("form[data-images-confirm]").forEach(form => {
    form.addEventListener("submit", event => {
      if (!window.confirm(form.dataset.imagesConfirm)) event.preventDefault();
    });
  });
})();
