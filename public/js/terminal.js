(() => {
  "use strict";

  const terminalRoot = document.querySelector("[data-terminal]");
  const playerRoot = document.querySelector("[data-player]");
  if (!terminalRoot && !playerRoot) return;

  const FONT = 'ui-monospace, SFMono-Regular, Menlo, Consolas, "Liberation Mono", monospace';
  const THEME = { background: "#000000", foreground: "#e8e8e5", cursor: "#e8e8e5" };

  const wsUrl = (path) => `${location.protocol === "https:" ? "wss:" : "ws:"}//${location.host}${path}`;

  const CAPTURE_LIMIT = 25 * 1024 * 1024;
  const CAPTURE_SCROLLBACK = 200000;

  const downloadText = (filename, text) => {
    const link = document.createElement("a");
    link.href = URL.createObjectURL(new Blob([text], { type: "text/plain;charset=utf-8" }));
    link.download = filename;
    document.body.appendChild(link);
    link.click();
    link.remove();
    setTimeout(() => URL.revokeObjectURL(link.href), 1000);
  };

  const bufferText = (buffer) => {
    const lines = [];
    for (let index = 0; index < buffer.length; index += 1) {
      const line = buffer.getLine(index);
      if (!line) continue;
      const next = buffer.getLine(index + 1);
      const text = line.translateToString(!(next && next.isWrapped));
      if (line.isWrapped && lines.length > 0) lines[lines.length - 1] += text;
      else lines.push(text);
    }
    while (lines.length > 0 && lines[lines.length - 1].trim() === "") lines.pop();
    return lines.map((line) => line.replace(/\s+$/, "")).join("\n") + (lines.length > 0 ? "\n" : "");
  };

  const startTerminal = (root) => {
    const name = root.dataset.vmName;
    const socketPath = root.dataset.socketPath || "";
    const oneShot = socketPath !== "";
    const again = root.querySelector("[data-terminal-again]");
    const screen = root.querySelector("[data-terminal-screen]");
    const status = root.querySelector("[data-terminal-status]");
    const reconnect = root.querySelector("[data-terminal-reconnect]");
    const captureButton = root.querySelector("[data-terminal-capture]");
    const capturing = root.querySelector("[data-terminal-capturing]");
    const capturingText = root.querySelector("[data-terminal-capturing-text]");
    const shell = root.querySelector("[data-term-shell]");
    const frame = root.querySelector("[data-term-frame]");
    const expandButton = root.querySelector("[data-term-expand]");
    const fullButton = root.querySelector("[data-term-fullscreen]");
    const popout = root.querySelector("[data-term-popout]");
    const radios = Array.from(root.querySelectorAll('input[name="mode"]'));
    const encoder = new TextEncoder();
    const term = new Terminal({ cursorBlink: true, fontSize: 14, fontFamily: FONT, scrollback: 5000, theme: THEME });
    const fit = new FitAddon.FitAddon();
    term.loadAddon(fit);
    term.open(screen);

    let capture = null;
    let captured = 0;
    let socket = null;
    let mode = root.dataset.mode || "ssh";
    let closing = false;
    let lastError = "";

    const setStatus = (text) => {
      let kind = "danger";
      if (/^Connected/.test(text)) kind = "success";
      else if (/^(Connecting|Switched)/.test(text)) kind = "warning";
      else if (/^Session closed/.test(text)) kind = "secondary";
      const wrap = document.createElement("span");
      wrap.className = "d-inline-flex align-items-center gap-2";
      const dot = document.createElement("span");
      dot.className = `dot bg-${kind}`;
      wrap.appendChild(dot);
      wrap.appendChild(document.createTextNode(text));
      status.replaceChildren(wrap);
    };

    const via = () => (mode === "root" ? "" : ` over ${mode}`);

    const setMode = (value) => {
      mode = value;
      radios.forEach((radio) => {
        radio.checked = radio.value === value;
      });
      if (popout && root.dataset.vmName) {
        const url = new URL(popout.getAttribute("href"), location.href);
        url.searchParams.set("mode", value);
        popout.setAttribute("href", `${url.pathname}${url.search}`);
      }
    };

    const captureLabel = () => {
      if (!captureButton) return;
      if (!capture) {
        captureButton.textContent = "Capture output";
        if (capturing) capturing.classList.add("d-none");
        return;
      }
      const kilobytes = Math.max(1, Math.round(captured / 1024));
      captureButton.textContent = "Stop and download";
      if (capturingText) capturingText.textContent = `Capturing, ${kilobytes} KB`;
      if (capturing) capturing.classList.remove("d-none");
    };

    const stamp = () => new Date().toISOString().slice(0, 16).replace(/[-:]/g, "").replace("T", "-");

    const startCapture = () => {
      capture = new Terminal({ cols: term.cols, rows: term.rows, scrollback: CAPTURE_SCROLLBACK, allowProposedApi: true });
      captured = 0;
      captureLabel();
    };

    const stopCapture = (note) => {
      if (!capture) return;
      const finished = capture;
      capture = null;
      captureLabel();
      finished.write("", () => {
        const text = bufferText(finished.buffer.normal);
        finished.dispose();
        if (text === "") {
          setStatus("Nothing was captured, so there's nothing to download");
          return;
        }
        const label = (root.dataset.captureName || name || "terminal").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "");
        downloadText(`${label}-terminal-${stamp()}.txt`, text);
        if (note) setStatus(note);
      });
    };

    const feedCapture = (bytes) => {
      if (!capture) return;
      captured += bytes.length;
      capture.write(bytes);
      captureLabel();
      if (captured >= CAPTURE_LIMIT) stopCapture("Capture hit the 25 MB limit, stopped and downloaded");
    };

    const sendResize = () => {
      if (socket && socket.readyState === WebSocket.OPEN) {
        socket.send(JSON.stringify({ type: "resize", cols: term.cols, rows: term.rows }));
      }
    };

    const refit = () => {
      try {
        fit.fit();
      } catch (_error) {
        return;
      }
    };

    const expanded = () => !!expandButton && expandButton.getAttribute("aria-pressed") === "true";
    const fullscreen = () => !!shell && document.fullscreenElement === shell;

    const sizeFrame = () => {
      if (!frame) return;
      if (expanded() || fullscreen()) {
        frame.style.height = "";
        return;
      }
      const top = frame.getBoundingClientRect().top + window.scrollY;
      frame.style.height = `${Math.max(384, window.innerHeight - top - 96)}px`;
    };

    const relayout = () => {
      sizeFrame();
      requestAnimationFrame(() => {
        refit();
        sendResize();
      });
    };

    const handleControl = (raw) => {
      let message;
      try {
        message = JSON.parse(raw);
      } catch (_error) {
        return;
      }
      if (message.type === "mode") {
        setMode(message.mode);
        setStatus(`Switched to ${message.mode}: ${message.reason}`);
      } else if (message.type === "error") {
        lastError = message.message || "The terminal reported an error";
        setStatus(lastError);
      }
    };

    const socketUrl = () => {
      const size = new URLSearchParams({ cols: String(term.cols), rows: String(term.rows) });
      if (oneShot) return wsUrl(`${socketPath}${socketPath.includes("?") ? "&" : "?"}${size}`);
      const query = new URLSearchParams({ mode, cols: String(term.cols), rows: String(term.rows) });
      return wsUrl(`/ws/terminal/${encodeURIComponent(name)}?${query}`);
    };

    const connect = () => {
      if (socket) {
        closing = true;
        socket.close();
        socket = null;
      }
      if (reconnect) reconnect.classList.add("d-none");
      lastError = "";
      refit();
      setStatus(`Connecting${via()}`);
      const ws = new WebSocket(socketUrl());
      ws.binaryType = "arraybuffer";
      socket = ws;
      closing = false;
      ws.addEventListener("open", () => {
        if (socket !== ws) return;
        setStatus(`Connected${via()}`);
        term.focus();
        sendResize();
      });
      ws.addEventListener("message", (event) => {
        if (socket !== ws) return;
        if (typeof event.data === "string") handleControl(event.data);
        else {
          const bytes = new Uint8Array(event.data);
          term.write(bytes);
          feedCapture(bytes);
        }
      });
      ws.addEventListener("close", (event) => {
        if (socket !== ws) return;
        socket = null;
        if (closing) return;
        const reason = event.reason || lastError;
        if (event.code === 1000 || event.code === 1001) setStatus(reason ? `Session closed: ${reason}` : "Session closed");
        else setStatus(reason ? `Disconnected: ${reason}` : "Disconnected");
        if (oneShot) {
          if (again) again.classList.remove("d-none");
        } else if (reconnect) {
          reconnect.classList.remove("d-none");
        }
      });
    };

    term.onData((data) => {
      if (socket && socket.readyState === WebSocket.OPEN) socket.send(encoder.encode(data));
    });

    term.onBinary((data) => {
      if (socket && socket.readyState === WebSocket.OPEN) {
        socket.send(Uint8Array.from(data, (char) => char.charCodeAt(0)));
      }
    });

    term.onResize(sendResize);
    term.onResize(({ cols, rows }) => {
      if (capture) capture.resize(cols, rows);
    });

    if (captureButton) {
      captureButton.addEventListener("click", () => {
        if (capture) stopCapture();
        else startCapture();
        term.focus();
      });
      window.addEventListener("beforeunload", (event) => {
        if (!capture) return;
        event.preventDefault();
        event.returnValue = "";
      });
    }

    new ResizeObserver(refit).observe(screen);
    window.addEventListener("resize", relayout);

    const GROW = ["fixed-top", "vh-100", "p-3"];

    if (shell && expandButton) {
      expandButton.addEventListener("click", () => {
        const on = !expanded();
        GROW.forEach((name) => shell.classList.toggle(name, on));
        expandButton.setAttribute("aria-pressed", String(on));
        expandButton.classList.toggle("active", on);
        expandButton.textContent = on ? "Shrink" : "Expand";
        relayout();
        term.focus();
      });
    }

    if (shell && fullButton) {
      fullButton.addEventListener("click", () => {
        if (document.fullscreenElement) {
          document.exitFullscreen();
        } else if (shell.requestFullscreen) {
          shell.requestFullscreen().catch(() => {});
        }
      });
      document.addEventListener("fullscreenchange", () => {
        const on = fullscreen();
        shell.classList.toggle("p-3", on || expanded());
        fullButton.textContent = on ? "Exit full screen" : "Full screen";
        if (navigator.keyboard) {
          if (on && navigator.keyboard.lock) Promise.resolve(navigator.keyboard.lock(["Escape"])).catch(() => {});
          else if (!on && navigator.keyboard.unlock) navigator.keyboard.unlock();
        }
        relayout();
        if (on) term.focus();
      });
    }

    sizeFrame();

    radios.forEach((radio) => {
      radio.addEventListener("change", () => {
        if (!radio.checked) return;
        setMode(radio.value);
        term.reset();
        connect();
      });
    });

    if (reconnect) {
      reconnect.addEventListener("click", () => {
        term.reset();
        connect();
      });
    }

    window.addEventListener("beforeunload", () => {
      closing = true;
      if (socket) socket.close();
    });

    setMode(mode);
    connect();
  };

  const formatClock = (seconds) => {
    const total = Math.max(0, Math.floor(seconds));
    const minutes = Math.floor(total / 60);
    return `${minutes}:${String(total % 60).padStart(2, "0")}`;
  };

  const startPlayer = async (root) => {
    const screen = root.querySelector("[data-player-screen]");
    const toggle = root.querySelector("[data-player-toggle]");
    const time = root.querySelector("[data-player-time]");
    const speedSelect = root.querySelector("[data-player-speed]");
    const seek = root.querySelector("[data-player-seek]");
    const MAX_GAP = 2;

    const limit = Number(root.dataset.maxBytes) || 0;
    let events = [];
    let header = null;
    try {
      const response = await fetch(root.dataset.castUrl, { credentials: "same-origin" });
      if (!response.ok) throw new Error(String(response.status));
      const declared = Number(response.headers.get("Content-Length"));
      if (limit > 0 && declared > limit) {
        if (response.body) await response.body.cancel();
        time.textContent = "This recording is too big to play in the browser. Download it instead.";
        return;
      }
      const chunks = [];
      let received = 0;
      const reader = response.body.getReader();
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        received += value.length;
        if (limit > 0 && received > limit) {
          await reader.cancel();
          time.textContent = "This recording is too big to play in the browser. Download it instead.";
          return;
        }
        chunks.push(value);
      }
      const lines = (await new Blob(chunks).text()).split("\n").filter((line) => line.length > 0);
      header = JSON.parse(lines[0]);
      events = lines.slice(1).map((line) => JSON.parse(line));
    } catch (_error) {
      time.textContent = "Couldn't load the recording.";
      return;
    }

    const term = new Terminal({
      cols: header.width || 80,
      rows: header.height || 24,
      fontSize: 14,
      fontFamily: FONT,
      disableStdin: true,
      cursorBlink: false,
      scrollback: 5000,
      theme: THEME,
    });
    term.open(screen);

    const total = events.length ? events[events.length - 1][0] : 0;
    let index = 0;
    let clock = 0;
    let speed = 1;
    let playing = false;
    let timer = null;

    const show = () => {
      time.textContent = `${formatClock(clock)} / ${formatClock(total)}`;
      seek.value = String(total > 0 ? Math.min(100, (clock / total) * 100) : 100);
    };

    const apply = (event) => {
      if (event[1] === "o") {
        term.write(event[2]);
      } else if (event[1] === "m") {
        time.dataset.marker = String(event[2]);
      } else if (event[1] === "r") {
        const [cols, rows] = String(event[2]).split("x").map(Number);
        if (cols > 0 && rows > 0) term.resize(cols, rows);
      }
    };

    const pause = () => {
      playing = false;
      if (timer) clearTimeout(timer);
      timer = null;
      toggle.textContent = index >= events.length ? "Replay" : "Play";
    };

    const step = () => {
      if (!playing) return;
      if (index >= events.length) {
        clock = total;
        show();
        pause();
        return;
      }
      const event = events[index];
      const wait = Math.min(MAX_GAP, Math.max(0, event[0] - clock));
      timer = setTimeout(() => {
        apply(event);
        clock = event[0];
        index += 1;
        show();
        step();
      }, (wait * 1000) / speed);
    };

    const play = () => {
      if (index >= events.length) {
        term.reset();
        term.resize(header.width || 80, header.height || 24);
        index = 0;
        clock = 0;
      }
      playing = true;
      toggle.textContent = "Pause";
      step();
    };

    toggle.addEventListener("click", () => (playing ? pause() : play()));
    speedSelect.addEventListener("change", () => {
      speed = Number(speedSelect.value) || 1;
    });

    seek.addEventListener("input", () => {
      pause();
      const target = (Number(seek.value) / 100) * total;
      term.reset();
      term.resize(header.width || 80, header.height || 24);
      index = 0;
      while (index < events.length && events[index][0] <= target) {
        apply(events[index]);
        index += 1;
      }
      clock = target;
      time.textContent = `${formatClock(clock)} / ${formatClock(total)}`;
      toggle.textContent = index >= events.length ? "Replay" : "Play";
    });

    toggle.disabled = events.length === 0;
    seek.disabled = events.length === 0;
    show();
  };

  if (terminalRoot) startTerminal(terminalRoot);
  if (playerRoot) startPlayer(playerRoot);
})();
