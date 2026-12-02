(() => {
  "use strict";

  const palette = document.querySelector("[data-palette]");
  if (!palette || !window.bootstrap) return;

  const DELAY_MS = 250;
  const MIN_LENGTH = 2;
  const RECENT_KEY = "hotdish:palette:recent";
  const RECENT_MAX = 5;
  const RECENT_SHOWN = 3;

  const modal = bootstrap.Modal.getOrCreateInstance(palette);
  const input = palette.querySelector("[data-palette-input]");
  const results = palette.querySelector("[data-palette-results]");
  const status = palette.querySelector("[data-palette-status]");
  const backButton = palette.querySelector("[data-palette-back]");
  const searchUrl = palette.dataset.paletteUrl;
  const placeholder = input.placeholder;
  const here = `${location.pathname}${location.search}`;

  const setTheme = (value) => () => {
    const radio = document.getElementById(`theme_${value}`);
    if (radio && !radio.checked) radio.click();
  };

  const commands = [
    { group: "Pages", title: "Dashboard", url: "/", keywords: "home overview" },
    { group: "Pages", title: "VMs", url: "/vms", keywords: "virtual machines servers list" },
    { group: "Pages", title: "Hosts", url: "/hosts", keywords: "servers machines" },
    { group: "Pages", title: "Jobs", url: "/jobs", keywords: "tasks progress queue" },
    { group: "Pages", title: "Backups", url: "/backups", keywords: "restore copies" },
    { group: "Pages", title: "Monitoring", url: "/monitoring", keywords: "alerts health" },
    { group: "Pages", title: "Startup scripts", url: "/scripts", keywords: "cloud init setup" },
    { group: "Pages", title: "Network", url: "/system/network", keywords: "ip addresses subnets pool" },
    { group: "Pages", title: "Private networks", url: "/network/private", keywords: "lan internal" },
    { group: "Pages", title: "SSH keys", url: "/system/ssh-keys", keywords: "login access" },
    { group: "Pages", title: "Integrations", url: "/system/integrations", keywords: "tailscale s3 email storage connect" },
    { group: "Pages", title: "S3 backups", url: "/system/integrations/s3", keywords: "integrations storage bucket r2 b2 wasabi minio backup" },
    { group: "Pages", title: "Email", url: "/system/integrations/smtp", keywords: "integrations smtp mail alerts" },
    { group: "Pages", title: "Tailscale", url: "/system/integrations/tailscale", keywords: "integrations oauth auth key tailnet" },
    { group: "Pages", title: "Updates", url: "/system/integrations/github", keywords: "integrations github token releases" },
    { group: "Pages", title: "Dead man's switch", url: "/system/integrations/deadman", keywords: "integrations ping heartbeat healthcheck" },
    { group: "Pages", title: "Defaults", url: "/system/defaults", keywords: "settings preferences new vm" },
    { group: "Pages", title: "Drift", url: "/system/drift", keywords: "changes differences check" },
    { group: "Pages", title: "Audit log", url: "/audit", keywords: "history who changed activity" },
    { group: "Pages", title: "Logs", url: "/system/logs", keywords: "journal errors" },
    { group: "Pages", title: "API tokens", url: "/system/tokens", keywords: "cli access keys" },
    { group: "Settings", title: "Account and 2FA", url: "/account", keywords: "password two factor recovery codes profile" },
    { group: "Settings", title: "Updates", url: "/system/updates", keywords: "upgrade packages version" },
    { group: "Settings", title: "Backup key", url: "/backups/key", keywords: "encryption save recovery" },
    { group: "Settings", title: "Alert rules", url: "/monitoring/rules", keywords: "monitoring thresholds" },
    { group: "Settings", title: "Alert channels", url: "/monitoring/channels", keywords: "monitoring notifications email webhook" },
    { group: "Settings", title: "Uptime checks", url: "/monitoring/checks", keywords: "monitoring http ping" },
    { group: "Actions", title: "Create VM", url: "/vms/new", keywords: "new add machine" },
    { group: "Actions", title: "Add host", url: "/hosts/new", keywords: "new host install" },
    { group: "Actions", title: "New startup script", url: "/scripts/new", keywords: "add create" },
    { group: "Theme", title: "Light theme", run: setTheme("light"), keywords: "appearance colors mode" },
    { group: "Theme", title: "Dark theme", run: setTheme("dark"), keywords: "appearance colors mode night" },
    { group: "Theme", title: "System theme", detail: "Follow your device setting", run: setTheme("auto"), keywords: "appearance colors mode auto" }
  ];

  const stack = [];
  const cache = new Map();
  const itemFor = new WeakMap();
  let visible = [];
  let active = null;
  let opener = null;
  let timer = null;
  let request = null;
  let topTerm = "";
  let failure = "";

  const safeUrl = (url) => typeof url === "string" && url.startsWith("/") && !url.startsWith("//");

  const readRecent = () => {
    try {
      const value = JSON.parse(localStorage.getItem(RECENT_KEY));
      return Array.isArray(value) ? value.filter((entry) => entry && typeof entry.title === "string" && safeUrl(entry.url)) : [];
    } catch (_error) {
      return [];
    }
  };

  const rememberVisit = () => {
    const title = document.title.replace(/ - Hot Dish$/, "");
    const others = readRecent().filter((entry) => entry.url !== here);
    try {
      localStorage.setItem(RECENT_KEY, JSON.stringify([{ title, url: here }, ...others].slice(0, RECENT_MAX)));
    } catch (_error) {}
  };

  const recent = readRecent().filter((entry) => entry.url !== here).slice(0, RECENT_SHOWN);
  rememberVisit();

  const words = (text) => text.toLowerCase().split(/\s+/).filter(Boolean);

  const matches = (terms, haystack) => {
    const text = haystack.toLowerCase();
    return terms.every((term) => text.includes(term));
  };

  const searchable = (term) => term.length >= MIN_LENGTH || /^\d+$/.test(term);

  const setStatus = (text) => {
    status.textContent = text;
    status.hidden = text === "";
  };

  const current = () => stack[stack.length - 1];

  const drillable = (item) => Boolean(item && ((item.actions && item.actions.length) || (item.related && item.related.length)));

  const activate = (link) => {
    if (active) {
      active.setAttribute("aria-selected", "false");
      active.removeAttribute("aria-current");
      active.parentElement.classList.remove("active");
    }
    active = link || null;
    if (!active) {
      input.removeAttribute("aria-activedescendant");
      return;
    }
    active.setAttribute("aria-selected", "true");
    active.setAttribute("aria-current", "true");
    active.parentElement.classList.add("active");
    input.setAttribute("aria-activedescendant", active.id);
    active.scrollIntoView({ block: "nearest" });
  };

  const buildRow = (item, position) => {
    const row = document.createElement("div");
    row.className = "list-group-item list-group-item-action d-flex align-items-center gap-3";
    row.setAttribute("role", "presentation");

    const link = document.createElement("a");
    link.className = "stretched-link d-flex gap-3 flex-grow-1 overflow-hidden text-reset text-decoration-none";
    link.id = `palette_option_${position}`;
    link.href = item.url || "#";
    link.setAttribute("role", "option");
    link.setAttribute("aria-selected", "false");
    link.dataset.paletteOption = "";

    const title = document.createElement("span");
    title.className = "fw-medium text-truncate";
    title.textContent = item.title;
    link.append(title);

    if (item.detail) {
      const detail = document.createElement("span");
      detail.className = "text-body-secondary text-truncate";
      detail.textContent = item.detail;
      link.append(detail);
    }
    row.append(link);

    (item.actions || []).filter((action) => action.label !== "Open").forEach((action) => {
      const button = document.createElement("a");
      button.className = "btn btn-sm btn-outline-secondary flex-shrink-0 position-relative z-1 d-none d-md-inline-block";
      button.href = action.url;
      button.tabIndex = -1;
      button.textContent = action.label;
      row.append(button);
    });

    if (drillable(item)) {
      const more = document.createElement("button");
      more.className = "btn btn-sm btn-link link-secondary flex-shrink-0 position-relative z-1";
      more.type = "button";
      more.tabIndex = -1;
      more.textContent = "More";
      more.setAttribute("aria-label", `More actions for ${item.title}`);
      more.dataset.paletteMore = "";
      row.append(more);
    }

    itemFor.set(link, item);
    return row;
  };

  const show = (groups) => {
    let position = 0;
    const nodes = [];
    groups.filter((group) => group.items.length).forEach((group) => {
      const heading = document.createElement("div");
      heading.className = nodes.length ? "small text-body-secondary px-2 py-1 mt-2" : "small text-body-secondary px-2 py-1";
      heading.textContent = group.label;
      const list = document.createElement("div");
      list.className = "list-group list-group-flush";
      list.setAttribute("role", "group");
      list.setAttribute("aria-label", group.label);
      group.items.forEach((item) => list.append(buildRow(item, position++)));
      nodes.push(heading, list);
    });
    results.replaceChildren(...nodes);
    visible = Array.from(results.querySelectorAll("[data-palette-option]"));
    activate(visible[0]);
  };

  const recordGroups = (data) =>
    (Array.isArray(data && data.groups) ? data.groups : []).map((group) => ({
      label: String(group.label),
      items: (group.results || [])
        .filter((result) => safeUrl(result.url))
        .map((result) => ({
          title: String(result.title),
          detail: result.detail ? String(result.detail) : "",
          url: result.url,
          actions: (result.actions || []).filter((action) => safeUrl(action.url)),
          related: (result.related || []).map((related) => ({
            heading: String(related.heading),
            rows: (related.rows || []).filter((row) => safeUrl(row.url))
          }))
        }))
    }));

  const commandGroups = (terms, pick) => {
    const groups = [];
    commands.forEach((command) => {
      if (terms.length && !pick(command)) return;
      let group = groups.find((entry) => entry.label === command.group);
      if (!group) {
        group = { label: command.group, items: [] };
        groups.push(group);
      }
      group.items.push(command);
    });
    return groups;
  };

  const fetchResults = (term) => {
    if (request) request.abort();
    request = new AbortController();
    const url = `${searchUrl}?q=${encodeURIComponent(term)}`;
    fetch(url, { headers: { Accept: "application/json" }, credentials: "same-origin", signal: request.signal })
      .then((response) => {
        if (response.status === 401) throw new Error("session");
        if (!response.ok) throw new Error(`search failed with ${response.status}`);
        return response.json();
      })
      .then((data) => {
        failure = "";
        cache.set(term, recordGroups(data));
        if (!current() && input.value.trim().replace(/\s+/g, " ") === term) renderTop();
      })
      .catch((error) => {
        if (error.name === "AbortError") return;
        failure = error.message === "session" ? "Your session ended. Reload the page to sign in again." : "Search failed. Try again in a moment.";
        if (!current()) renderTop();
      });
  };

  const renderTop = () => {
    const term = input.value.trim().replace(/\s+/g, " ");
    const terms = words(term);
    const groups = [];
    const named = (command) => matches(terms, `${command.title} ${command.group}`);
    const related = (command) => !named(command) && matches(terms, `${command.title} ${command.group} ${command.keywords || ""}`);
    if (!terms.length && recent.length) groups.push({ label: "Recent", items: recent });
    groups.push(...commandGroups(terms, named));

    let pending = false;
    if (searchable(term)) {
      if (cache.has(term)) {
        groups.push(...cache.get(term));
      } else {
        pending = true;
      }
    }
    if (terms.length) groups.push(...commandGroups(terms, related));

    show(groups);
    if (pending && failure === "") {
      setStatus("Searching");
    } else if (failure !== "" && searchable(term) && !cache.has(term)) {
      setStatus(failure);
    } else {
      setStatus(visible.length ? "" : "No matches.");
    }
  };

  const queueSearch = () => {
    clearTimeout(timer);
    const term = input.value.trim().replace(/\s+/g, " ");
    failure = "";
    renderTop();
    if (!searchable(term) || cache.has(term)) {
      if (request) request.abort();
      return;
    }
    timer = setTimeout(() => fetchResults(term), DELAY_MS);
  };

  const renderDrill = () => {
    const view = current();
    const terms = words(input.value);
    const keep = (row) => matches(terms, `${row.title} ${row.detail || ""}`);
    const groups = [];
    groups.push({ label: view.item.title, items: (view.item.actions || []).map((action) => ({ title: action.label, url: action.url })).filter(keep) });
    (view.item.related || []).forEach((related) => {
      groups.push({ label: related.heading, items: related.rows.map((row) => ({ title: row.title, detail: row.detail, url: row.url })).filter(keep) });
    });
    show(groups);
    setStatus(visible.length ? "" : "No matches.");
  };

  const render = () => {
    const view = current();
    backButton.hidden = !view;
    if (view) {
      input.placeholder = `Filter ${view.item.title}`;
      renderDrill();
    } else {
      input.placeholder = placeholder;
      renderTop();
    }
  };

  const drill = (link) => {
    const item = link && itemFor.get(link);
    if (!drillable(item)) return;
    if (!current()) topTerm = input.value;
    clearTimeout(timer);
    stack.push({ item });
    input.value = "";
    render();
    input.focus();
  };

  const back = () => {
    const view = stack.pop();
    if (!view) return;
    input.value = current() ? "" : topTerm;
    render();
    const origin = visible.find((link) => itemFor.get(link) === view.item);
    if (origin) activate(origin);
    input.focus();
  };

  const move = (step) => {
    if (!visible.length) return;
    const position = visible.indexOf(active);
    activate(visible[(position + step + visible.length) % visible.length]);
  };

  const clearSpinners = () => {
    palette.querySelectorAll("[data-palette-spinner]").forEach((spinner) => spinner.remove());
  };

  const showSpinner = (row) => {
    clearSpinners();
    const spinner = document.createElement("span");
    spinner.className = "spinner-border spinner-border-sm text-body-secondary flex-shrink-0";
    spinner.setAttribute("aria-hidden", "true");
    spinner.dataset.paletteSpinner = "";
    row.append(spinner);
  };

  const open = () => {
    if (palette.classList.contains("show")) return;
    if (document.querySelector(".modal.show")) return;
    const sidebar = document.querySelector(".offcanvas-lg.show, .offcanvas.show");
    if (sidebar) bootstrap.Offcanvas.getOrCreateInstance(sidebar).hide();
    opener = document.activeElement;
    stack.length = 0;
    topTerm = "";
    failure = "";
    input.value = "";
    clearSpinners();
    render();
    modal.show();
  };

  const close = () => modal.hide();

  if (/Mac|iPhone|iPad/.test(navigator.platform || navigator.userAgent)) {
    document.querySelectorAll("[data-palette-shortcut]").forEach((hint) => {
      hint.textContent = "Cmd K";
    });
  }

  document.addEventListener("keydown", (event) => {
    if (event.repeat || event.altKey || event.shiftKey) return;
    if (!(event.metaKey || event.ctrlKey) || event.key.toLowerCase() !== "k") return;
    event.preventDefault();
    if (palette.classList.contains("show")) {
      close();
    } else {
      open();
    }
  });

  document.addEventListener("click", (event) => {
    if (!event.target.closest("[data-palette-open]")) return;
    event.preventDefault();
    open();
  });

  palette.addEventListener("shown.bs.modal", () => input.focus());

  palette.addEventListener("hidden.bs.modal", () => {
    clearTimeout(timer);
    if (request) request.abort();
    stack.length = 0;
    if (opener && opener.isConnected && opener !== document.body) opener.focus({ preventScroll: true });
    opener = null;
  });

  window.addEventListener("pageshow", (event) => {
    if (!event.persisted) return;
    clearSpinners();
    close();
  });

  backButton.addEventListener("click", back);

  results.addEventListener("mousemove", (event) => {
    const row = event.target.closest(".list-group-item");
    const link = row && row.querySelector("[data-palette-option]");
    if (link && link !== active) activate(link);
  });

  results.addEventListener("click", (event) => {
    const more = event.target.closest("[data-palette-more]");
    if (more) {
      drill(more.parentElement.querySelector("[data-palette-option]"));
      return;
    }
    const link = event.target.closest("a[href]");
    if (!link) return;
    const item = itemFor.get(link);
    if (item && typeof item.run === "function") {
      event.preventDefault();
      item.run();
      close();
      return;
    }
    const plain = event.button === 0 && !event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey;
    if (plain) showSpinner(link.closest(".list-group-item"));
  });

  input.addEventListener("keydown", (event) => {
    switch (event.key) {
      case "ArrowDown":
        event.preventDefault();
        move(1);
        break;
      case "ArrowUp":
        event.preventDefault();
        move(-1);
        break;
      case "ArrowRight":
        if (!drillable(active && itemFor.get(active)) || input.selectionStart !== input.value.length) return;
        event.preventDefault();
        drill(active);
        break;
      case "ArrowLeft":
      case "Backspace":
        if (!current() || input.value !== "") return;
        event.preventDefault();
        back();
        break;
      case "Tab":
        event.preventDefault();
        if (event.shiftKey) {
          back();
        } else {
          drill(active);
        }
        break;
      case "Enter":
        if (!active || event.isComposing) return;
        event.preventDefault();
        active.click();
        break;
      case "Escape":
        if (!current()) return;
        event.preventDefault();
        event.stopPropagation();
        back();
        break;
    }
  });

  input.addEventListener("input", () => {
    if (current()) {
      renderDrill();
    } else {
      queueSearch();
    }
  });
})();
