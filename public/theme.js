(() => {
  const system = matchMedia("(prefers-color-scheme: dark)");
  const choice = () => { try { return localStorage.getItem("theme") || "auto"; } catch { return "auto"; } };
  const apply = () => {
    const value = choice();
    document.documentElement.dataset.bsTheme = value === "auto" ? (system.matches ? "dark" : "light") : value;
  };
  apply();
  system.addEventListener("change", apply);
  document.addEventListener("DOMContentLoaded", () => {
    document.querySelectorAll("[name=theme]").forEach(input => {
      input.checked = input.value === choice();
      input.addEventListener("change", () => {
        try { localStorage.setItem("theme", input.value); } catch {}
        apply();
      });
    });
  });
})();
