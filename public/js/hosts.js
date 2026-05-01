(() => {
  "use strict";

  const failed = (box) => {
    const checking = box.querySelector("[data-host-live-checking]");
    const note = document.createElement("span");
    note.className = "text-danger-emphasis";
    note.textContent = "Couldn't check. Reload the page to try again.";
    if (checking) {
      checking.replaceWith(note);
    } else {
      const status = box.querySelector("[data-host-live-status]");
      if (status) status.append(note);
    }
  };

  const load = (box) => {
    const url = box.dataset.hostLiveUrl;
    if (!url || box.dataset.hostLiveBound === "1") return;
    box.dataset.hostLiveBound = "1";
    fetch(url, { credentials: "same-origin", headers: { Accept: "text/html" } })
      .then((response) => {
        if (!response.ok) throw new Error(`status ${response.status}`);
        return response.text();
      })
      .then((html) => {
        const template = document.createElement("template");
        template.innerHTML = html;
        const next = template.content.querySelector("[data-host-live]");
        if (!next || next.hasAttribute("data-host-live-url")) throw new Error("no fresh section");
        box.replaceWith(next);
        if (window.Hotdish && typeof window.Hotdish.scan === "function") window.Hotdish.scan(next);
      })
      .catch(() => failed(box));
  };

  const start = () => document.querySelectorAll("[data-host-live-url]").forEach(load);

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", start);
  } else {
    start();
  }
})();
