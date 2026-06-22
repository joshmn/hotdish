(() => {
  const root = document.querySelector("[data-s3-providers]");
  if (!root) return;
  let catalog;
  try {
    catalog = JSON.parse(root.dataset.s3Catalog || "[]");
  } catch (error) {
    return;
  }
  const picker = root.querySelector("[data-s3-provider]");
  const keys = root.querySelector("[data-s3-keys]");
  const note = root.querySelector("[data-s3-note]");
  const group = root.querySelector("[data-s3-value-group]");
  const label = root.querySelector("[data-s3-value-label]");
  const help = root.querySelector("[data-s3-value-help]");
  const advanced = root.querySelector("[data-s3-advanced]");
  const toggle = root.querySelector("[data-s3-advanced-toggle]");
  const intro = root.querySelector("[data-s3-advanced-intro]");
  const endpoint = document.getElementById("field_s3_endpoint");
  const region = document.getElementById("field_s3_region");
  const pathStyle = document.getElementById("field_s3_path_style");
  if (!picker || !group || !endpoint || !region || !pathStyle) return;

  const find = id => catalog.find(provider => provider.id === id);
  const valueInput = () => root.querySelector("[data-s3-value]");

  const normalizeUrl = raw => {
    let text = raw.trim();
    if (!text.includes("://")) text = "https://" + text;
    try {
      const url = new URL(text);
      return url.protocol + "//" + url.host;
    } catch (error) {
      return raw.trim();
    }
  };

  const hostOf = raw => {
    const text = raw.trim();
    if (!text) return "";
    try {
      return new URL(text.includes("://") ? text : "https://" + text).hostname.toLowerCase();
    } catch (error) {
      return "";
    }
  };

  const endpointFor = (provider, value) => {
    value = value.trim();
    if (provider.kind === "region") {
      return provider.endpoint && value ? provider.endpoint.replace("{value}", value) : "";
    }
    if (provider.kind === "account") {
      if (!value) return "";
      return value.includes(".") || value.includes("://") ? normalizeUrl(value) : provider.endpoint.replace("{value}", value);
    }
    if (provider.kind === "endpoint") return value ? normalizeUrl(value) : "";
    return "";
  };

  const regionFor = (provider, value, current) => {
    if (provider.region) return provider.region;
    if (provider.kind === "region" && value.trim()) return value.trim();
    if (provider.region_from_host && provider.host) {
      const match = hostOf(value).match(new RegExp(provider.host));
      if (match) return match[1];
    }
    return current.trim() ? current : "us-east-1";
  };

  const buildValueInput = (provider, keep) => {
    const current = valueInput();
    let next;
    if (provider.kind === "region") {
      next = document.createElement("select");
      next.className = "form-select";
      const blank = document.createElement("option");
      blank.value = "";
      blank.textContent = "Pick a region";
      next.append(blank);
      provider.regions.forEach(item => {
        const option = document.createElement("option");
        option.value = item.code;
        option.textContent = item.label;
        next.append(option);
      });
      next.value = provider.regions.some(item => item.code === keep) ? keep : "";
    } else {
      next = document.createElement("input");
      next.className = "form-control";
      next.type = "text";
      next.autocomplete = "off";
      next.spellcheck = false;
      next.placeholder = provider.placeholder || "";
      next.value = "";
    }
    next.id = "s3_provider_value";
    next.dataset.s3Value = "";
    next.required = provider.kind !== "none";
    if (current) current.replaceWith(next);
    return next;
  };

  const showAdvanced = open => {
    if (!advanced) return;
    if (window.bootstrap && window.bootstrap.Collapse) {
      const collapse = window.bootstrap.Collapse.getOrCreateInstance(advanced, { toggle: false });
      if (open) collapse.show();
    } else if (open) {
      advanced.classList.add("show");
    }
    if (open && toggle) toggle.setAttribute("aria-expanded", "true");
  };

  const apply = () => {
    const provider = find(picker.value);
    const input = valueInput();
    if (!provider || provider.kind === "none" || !input) return;
    const value = input.value;
    endpoint.value = endpointFor(provider, value);
    region.value = regionFor(provider, value, region.value);
    pathStyle.checked = provider.path_style;
  };

  const describe = provider => {
    if (keys) keys.textContent = provider.keys;
    if (note) {
      note.textContent = provider.note || "";
      note.classList.toggle("d-none", !provider.note);
    }
    if (label) label.textContent = provider.value_label || "";
    if (help) help.textContent = provider.value_help || "";
    if (intro) {
      intro.textContent = provider.id === "other"
        ? "Your provider's docs list these. Fill them in."
        : "Filled in for the provider you picked. Only change them if your provider says to.";
    }
    group.classList.toggle("d-none", provider.kind === "none");
  };

  picker.addEventListener("change", () => {
    const provider = find(picker.value);
    if (!provider) return;
    describe(provider);
    const keep = provider.id === "aws" ? region.value : "";
    buildValueInput(provider, keep);
    if (provider.kind === "none") {
      showAdvanced(true);
      return;
    }
    apply();
  });

  root.addEventListener("input", event => {
    if (event.target.matches("[data-s3-value]")) apply();
  });

  root.addEventListener("change", event => {
    if (event.target.matches("[data-s3-value]")) apply();
  });
})();
