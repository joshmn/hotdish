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

  const connect = () => {
    if (rfb) {
      rfb.disconnect();
      rfb = null;
    }
    screen.replaceChildren();
    reconnect.classList.add("d-none");
    cad.disabled = true;
    setStatus("Connecting");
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
      setStatus("The VNC server asked for a password");
    });
    current.addEventListener("securityfailure", (event) => {
      const reason = event.detail && event.detail.reason ? `: ${event.detail.reason}` : "";
      setStatus(`Security failure${reason}`);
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

  window.addEventListener("beforeunload", () => {
    if (rfb) rfb.disconnect();
  });

  connect();
}
