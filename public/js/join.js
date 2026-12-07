(() => {
  "use strict";

  const POLL_MS = 15000;
  const box = document.querySelector("[data-join-watch]");
  if (!box || !window.Hotdish) return;

  const id = box.dataset.joinWatch;
  const url = `/hosts/joins/${encodeURIComponent(id)}`;
  const topic = `join:${id}`;
  let finished = false;
  let poller = null;
  let stopReconnect = null;

  const show = (state) => {
    box.querySelectorAll("[data-join-state]").forEach((element) => {
      element.hidden = element.dataset.joinState !== state;
    });
  };

  const stop = () => {
    finished = true;
    if (poller) clearInterval(poller);
    if (stopReconnect) stopReconnect();
    window.Hotdish.unsubscribe(topic, onMessage);
  };

  const expiry = (minutes) => {
    const element = box.querySelector("[data-join-expiry]");
    if (!element || !Number.isFinite(Number(minutes))) return;
    const left = Math.max(0, Number(minutes));
    element.textContent = left === 1 ? "It expires in a minute." : `It expires in ${left} minutes.`;
  };

  const apply = (view) => {
    if (finished || !view) return;
    const status = String(view.status || "");
    if ((status === "running" || status === "connected") && view.job_id) {
      const path = `/jobs/${encodeURIComponent(view.job_id)}`;
      const link = box.querySelector("[data-join-log]");
      if (link) link.setAttribute("href", path);
      show("running");
      stop();
      location.assign(path);
    } else if (status === "running") {
      show("running");
    } else if (status === "failed") {
      const error = box.querySelector("[data-join-error]");
      if (error) error.textContent = view.error || "The host's screen, or /var/log/hotdish-join.log on it, says why.";
      show("failed");
      stop();
    } else if (status === "expired" || status === "gone") {
      show(status);
      stop();
    } else {
      expiry(view.minutes_left);
      show("waiting");
    }
  };

  const refresh = () => {
    if (finished) return;
    fetch(url, { credentials: "same-origin", headers: { Accept: "application/json" }, cache: "no-store" })
      .then((response) => (response.ok ? response.json() : null))
      .then(apply)
      .catch(() => {});
  };

  function onMessage(message) {
    if (message.type === "status") apply(message.data);
  }

  window.Hotdish.subscribe(topic, onMessage);
  stopReconnect = window.Hotdish.onReconnect(refresh);
  poller = setInterval(refresh, POLL_MS);
  refresh();
})();
