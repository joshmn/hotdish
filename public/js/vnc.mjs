import RFB from "/assets/vendor/novnc/core/rfb.js";

const root = document.querySelector("[data-vnc]");

if (root) {
  const name = root.dataset.vmName;
  const screen = root.querySelector("[data-vnc-screen]");
  const status = root.querySelector("[data-vnc-status]");
  const scale = root.querySelector("[data-vnc-scale]");
  const cad = root.querySelector("[data-vnc-cad]");
  const reconnect = root.querySelector("[data-vnc-reconnect]");
  let rfb = null;

  const setStatus = (text) => {
    status.textContent = text;
  };

  const sizeScreen = () => {
    const top = screen.getBoundingClientRect().top;
    screen.style.height = `${Math.max(240, window.innerHeight - top - 24)}px`;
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
    setStatus("Connecting");
    sizeScreen();
    const problem = await preflight();
    if (problem) {
      setStatus(problem);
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
      setStatus("Connected");
      cad.disabled = false;
      current.focus();
    });
    current.addEventListener("disconnect", (event) => {
      if (rfb !== current) return;
      rfb = null;
      cad.disabled = true;
      setStatus(event.detail && event.detail.clean ? "Disconnected" : "Connection lost");
      reconnect.classList.remove("d-none");
    });
    current.addEventListener("credentialsrequired", () => {
      setStatus("The console is asking for a password, and Hot Dish can't send one");
    });
    current.addEventListener("securityfailure", (event) => {
      const reason = event.detail && event.detail.reason ? `: ${event.detail.reason}` : "";
      setStatus(`The console refused the connection${reason}`);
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

  window.addEventListener("beforeunload", () => {
    if (rfb) rfb.disconnect();
  });

  connect();
}
