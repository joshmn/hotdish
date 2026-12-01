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

  document.addEventListener("change", (event) => {
    const input = event.target.closest ? event.target.closest("[data-ack-input]") : null;
    if (!input) return;
    const submit = document.querySelector(input.dataset.ackSubmit);
    if (submit) submit.disabled = !input.checked;
  });

  document.addEventListener("hidden.bs.modal", (event) => {
    const input = event.target.querySelector("[data-ack-input]");
    if (!input) return;
    input.checked = false;
    const submit = document.querySelector(input.dataset.ackSubmit);
    if (submit) submit.disabled = true;
  });

  const start = () => document.querySelectorAll("[data-host-live-url]").forEach(load);

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", start);
  } else {
    start();
  }
})();
