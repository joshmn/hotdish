import RFB from "/assets/vendor/novnc/core/rfb.js";

const root = document.querySelector("[data-vnc]");

if (root) {
  const name = root.dataset.vmName;
  const screen = root.querySelector("[data-vnc-screen]");
  const status = root.querySelector("[data-vnc-status]");
  const scale = root.querySelector("[data-vnc-scale]");
  const cad = root.querySelector("[data-vnc-cad]");
  const reconnect = root.querySelector("[data-vnc-reconnect]");
  const shell = root.querySelector("[data-vnc-shell]");
  const fullButton = root.querySelector("[data-vnc-fullscreen]");
  let rfb = null;

  const setStatus = (text, kind) => {
    const wrap = document.createElement("span");
    wrap.className = "d-inline-flex align-items-center gap-2";
    const dot = document.createElement("span");
    dot.className = `dot bg-${kind || "danger"}`;
    wrap.appendChild(dot);
    wrap.appendChild(document.createTextNode(text));
    status.replaceChildren(wrap);
  };

  const sizeScreen = () => {
    if (document.fullscreenElement === shell) {
      screen.style.height = "";
      return;
    }
    const top = screen.getBoundingClientRect().top + window.scrollY;
    screen.style.height = `${Math.max(384, window.innerHeight - top - 96)}px`;
  };

  const preflight = async () => {
    try {
      const response = await fetch(`/api/v1/vms/${encodeURIComponent(name)}/vnc`, { credentials: "same-origin", headers: { Accept: "application/json" } });
      if (response.ok) return null;
      const body = await response.json().catch(() => ({}));
      return body.error || `Couldn't open the console (status ${response.status})`;
    } catch (_error) {
      return "Couldn't reach the panel";
    }
  };

  const connect = async () => {
    if (rfb) {
      rfb.disconnect();
      rfb = null;
    }
    screen.replaceChildren();
    reconnect.classList.add("d-none");
    cad.disabled = true;
    setStatus("Connecting", "warning");
    sizeScreen();
    const problem = await preflight();
    if (problem) {
      setStatus(problem, "danger");
      reconnect.classList.remove("d-none");
      return;
    }
    const protocol = location.protocol === "https:" ? "wss:" : "ws:";
    const current = new RFB(screen, `${protocol}//${location.host}/ws/vnc/${encodeURIComponent(name)}`, {});
    rfb = current;
    current.scaleViewport = scale.checked;
    current.resizeSession = false;
    current.focusOnClick = true;
    current.addEventListener("connect", () => {
      if (rfb !== current) return;
      setStatus("Connected", "success");
      cad.disabled = false;
      current.focus();
    });
    current.addEventListener("disconnect", (event) => {
      if (rfb !== current) return;
      rfb = null;
      cad.disabled = true;
      if (event.detail && event.detail.clean) setStatus("Disconnected", "secondary");
      else setStatus("Connection lost", "danger");
      reconnect.classList.remove("d-none");
    });
    current.addEventListener("credentialsrequired", () => {
      setStatus("The console is asking for a password, and Hot Dish can't send one", "warning");
    });
    current.addEventListener("securityfailure", (event) => {
      const reason = event.detail && event.detail.reason ? `: ${event.detail.reason}` : "";
      setStatus(`The console refused the connection${reason}`, "danger");
    });
  };

  scale.addEventListener("change", () => {
    if (rfb) rfb.scaleViewport = scale.checked;
  });

  cad.addEventListener("click", () => {
    if (rfb) {
      rfb.sendCtrlAltDel();
      rfb.focus();
    }
  });

  reconnect.addEventListener("click", connect);
  window.addEventListener("resize", sizeScreen);

  if (shell && fullButton) {
    fullButton.addEventListener("click", () => {
      if (document.fullscreenElement) document.exitFullscreen();
      else if (shell.requestFullscreen) shell.requestFullscreen().catch(() => {});
    });
    document.addEventListener("fullscreenchange", () => {
      const on = document.fullscreenElement === shell;
      shell.classList.toggle("p-3", on);
      fullButton.textContent = on ? "Exit full screen" : "Full screen";
      if (navigator.keyboard) {
        if (on && navigator.keyboard.lock) Promise.resolve(navigator.keyboard.lock(["Escape"])).catch(() => {});
        else if (!on && navigator.keyboard.unlock) navigator.keyboard.unlock();
      }
      sizeScreen();
      if (on && rfb) rfb.focus();
    });
  }

  window.addEventListener("beforeunload", () => {
    if (rfb) rfb.disconnect();
  });

  connect();
}
