(() => {
  "use strict";

  const DEBOUNCE_MS = 250;
  const LINE_WIDTH = 30;
  const UNIT_MB = {
    k: 1 / 1024,
    kb: 1 / 1024,
    kib: 1 / 1024,
    m: 1,
    mb: 1,
    mib: 1,
    g: 1024,
    gb: 1024,
    gib: 1024,
    t: 1048576,
    tb: 1048576,
    tib: 1048576
  };
  const BAR_KEYS = ["vcpu", "ram", "disk"];
  const SETTINGS = ["ssh_keys", "addresses", "private_networks", "firewall", "startup", "password", "protection"];

  const sizeMb = (text, defaultUnit) => {
    const match = /^\s*(\d+(?:\.\d+)?)\s*([a-zA-Z]*)\s*$/.exec(text || "");
    if (!match) return null;
    const factor = UNIT_MB[(match[2] || defaultUnit).toLowerCase()];
    if (!factor) return null;
    const value = parseFloat(match[1]) * factor;
    return value > 0 ? value : null;
  };

  const ramMb = (text) => {
    const value = sizeMb(text, "m");
    return value === null ? null : Math.round(value);
  };

  const diskGb = (text) => {
    const value = sizeMb(text, "g");
    return value === null ? null : Math.ceil(value / 1024);
  };

  const ramLabel = (mb) => (mb > 0 && mb % 1024 === 0 ? `${mb / 1024}G` : `${mb}M`);

  const diskText = (gb) => (gb >= 1024 ? `${String(Math.round((gb / 1024) * 10) / 10)} TB` : `${gb} GB`);

  const memoryText = (mb) => (mb >= 1024 ? `${String(Math.round((mb / 1024) * 10) / 10)} GB` : `${mb} MB`);

  const quote = (value) => (/^[A-Za-z0-9_@%+=:,./-]+$/.test(value) ? value : `'${value.replace(/'/g, "'\\''")}'`);

  const wireNewVm = (form) => {
    const find = (selector) => form.querySelector(selector);
    const findAll = (selector) => Array.from(form.querySelectorAll(selector));
    const review = (key) => document.querySelector(`[data-review="${key}"]`);
    const setReview = (key, value) => {
      const element = review(key);
      if (element) element.textContent = value;
    };

    const vcpus = find("#vm_vcpus");
    const ram = find("#vm_ram");
    const disk = find("#vm_disk");
    const custom = find("[data-size-custom]");
    const sizeSelect = find("[data-size-preset]");
    const nameInput = find("[data-review-source=name]");
    let placement = null;
    let timer = null;
    let inflight = null;

    try {
      placement = form.dataset.placement ? JSON.parse(form.dataset.placement) : null;
    } catch (_error) {
      placement = null;
    }

    const checkedNames = (selector) => findAll(selector).filter((box) => box.checked).map((box) => box.dataset.name);

    const osChoice = () => {
      const radio = find("input[name=os]:checked");
      if (radio) return { value: radio.value, label: radio.dataset.label };
      const select = find("select[name=os]");
      const option = select && select.options[select.selectedIndex];
      return option ? { value: select.value, label: option.textContent } : { value: "", label: "" };
    };

    const hostRadios = () => findAll("input[name=host_id]");

    const chosenHost = () => {
      const radio = hostRadios().find((input) => input.checked);
      return radio && radio.value !== "" ? { id: radio.value, name: radio.dataset.hostName } : null;
    };

    const entryFor = (id) => (placement && id ? placement.hosts.find((host) => String(host.id) === String(id)) : null) || null;

    const afterEntry = () => {
      if (!placement) return null;
      const chosen = chosenHost();
      if (chosen) return entryFor(chosen.id);
      return entryFor(placement.pick) || (placement.hosts.length === 1 ? placement.hosts[0] : null);
    };

    const pickMode = () => {
      const pick = find("[data-ip-mode][value=pick]");
      const select = find("[data-ip-select]");
      return pick && pick.checked && select && select.value ? select.value : null;
    };

    const syncSliders = () => {
      const cpuSlider = find("[data-size-slider=vcpus]");
      const ramSlider = find("[data-size-slider=ram]");
      const diskSlider = find("[data-size-slider=disk]");
      if (cpuSlider && Number(vcpus.value) > 0) cpuSlider.value = String(Math.min(Number(vcpus.value), Number(cpuSlider.max)));
      const mb = ramMb(ram.value);
      if (ramSlider && mb) ramSlider.value = String(mb);
      const gb = diskGb(disk.value);
      if (diskSlider && gb) diskSlider.value = String(gb);
    };

    const slide = (slider) => {
      const kind = slider.dataset.sizeSlider;
      const value = Number(slider.value);
      if (kind === "vcpus") vcpus.value = String(value);
      if (kind === "ram") ram.value = ramLabel(value);
      if (kind === "disk") disk.value = `${value}G`;
      showSize();
      queueFetch();
    };

    const showSize = () => {
      setReview("size", `${vcpus.value} vCPU, ${ramMb(ram.value) ? memoryText(ramMb(ram.value)) : ram.value.trim()}, ${diskGb(disk.value) ? `${diskGb(disk.value)} GB` : disk.value.trim()}`);
    };

    const pickSize = () => {
      const chosen = sizeSelect ? sizeSelect.selectedOptions[0] : null;
      if (!chosen) return;
      const isCustom = chosen.value === "custom";
      if (custom) custom.classList.toggle("d-none", !isCustom);
      if (!isCustom) {
        vcpus.value = chosen.dataset.vcpus;
        ram.value = chosen.dataset.ram;
        disk.value = chosen.dataset.disk;
      }
      syncSliders();
      showSize();
    };

    const showName = () => {
      setReview("name", nameInput && nameInput.value.trim() ? nameInput.value.trim() : "Not named yet");
    };

    const parseJson = (text) => {
      try {
        return JSON.parse(text || "{}");
      } catch (error) {
        return {};
      }
    };
    const osCache = parseJson(form.dataset.osCache);
    const hostNames = parseJson(form.dataset.hostNames);

    const noteHost = () => {
      const chosen = chosenHost();
      if (chosen) return chosen;
      const pick = placement ? entryFor(placement.pick) : null;
      if (pick) return { id: String(pick.id), name: pick.name };
      const ids = Object.keys(hostNames);
      return ids.length === 1 ? { id: ids[0], name: hostNames[ids[0]] } : null;
    };

    const imageNote = () => {
      const choice = osChoice();
      const host = noteHost();
      const listed = host ? osCache[String(host.id)] : null;
      if (!host || !listed || !choice.value) return `The first VM to use ${choice.label} on a host waits while that host downloads it.`;
      if (listed.includes(choice.value)) return `${choice.label} is already on ${host.name}, so there's no download wait.`;
      return `The first VM using ${choice.label} on ${host.name} waits while the host downloads it.`;
    };

    const showSystem = () => {
      setReview("os", osChoice().label);
      const note = find("[data-os-note]");
      if (note) note.textContent = imageNote();
    };

    const showHost = () => {
      const chosen = chosenHost();
      if (chosen) {
        setReview("host", chosen.name);
        return;
      }
      const pick = placement ? entryFor(placement.pick) : null;
      setReview("host", pick ? `${pick.name}, best fit` : "Best fit");
    };

    const showAddress = () => {
      const picked = pickMode();
      const next = find("[data-ip-next]");
      if (picked) {
        setReview("address", picked);
        return;
      }
      const text = next && next.textContent.trim() ? next.textContent.trim() : "none free";
      setReview("address", text.charAt(0).toUpperCase() + text.slice(1));
    };

    const highlightHosts = () => {
      findAll("[data-host-row]").forEach((row) => {
        const input = row.querySelector("input[type=radio]");
        row.classList.toggle("bg-primary-subtle", Boolean(input && input.checked));
      });
    };

    const showAfter = () => {
      const block = document.querySelector("[data-after]");
      if (!block) return;
      const entry = afterEntry();
      const visible = Boolean(entry && entry.after && entry.now);
      block.classList.toggle("d-none", !visible);
      if (!visible) return;
      const host = block.querySelector("[data-after-host]");
      if (host) host.textContent = entry.name;
      const left = entry.left || {};
      const leftText = {
        vcpu: left.vcpus == null ? "" : String(left.vcpus),
        ram: left.ram_mb == null ? "" : memoryText(left.ram_mb),
        disk: left.disk_gb == null ? "" : diskText(left.disk_gb)
      };
      BAR_KEYS.forEach((key) => {
        const cell = block.querySelector(`[data-after-left="${key}"]`);
        if (cell) cell.textContent = leftText[key] || "";
      });
      const note = block.querySelector("[data-after-note]");
      if (note) {
        note.textContent = entry.fits ? "" : "This host doesn't have room for this size.";
      }
    };

    const hostInfo = (entry) => {
      const text = entry.reason || entry.summary || "";
      return entry.note ? `${text}. ${entry.note}` : text;
    };

    const showPlacement = () => {
      if (!placement) return;
      const pickText = find("[data-host-pick]");
      if (pickText) {
        const pick = entryFor(placement.pick);
        pickText.textContent = pick ? `goes to ${pick.name}, the one with the most room` : "no host has room for this size";
      }
      findAll("[data-host-row][data-host-id]").forEach((row) => {
        const entry = entryFor(row.dataset.hostId);
        if (!entry) return;
        const input = row.querySelector("input[type=radio]");
        const info = row.querySelector("[data-host-info]");
        const blocked = !entry.selectable;
        input.disabled = blocked;
        row.classList.toggle("disabled", blocked);
        if (blocked) row.setAttribute("aria-disabled", "true");
        else row.removeAttribute("aria-disabled");
        if (info) {
          info.textContent = hostInfo(entry);
          const warn = Boolean(entry.reason) && entry.selectable;
          info.classList.toggle("text-warning-emphasis", warn);
          info.classList.toggle("text-body-secondary", !warn);
        }
        if (blocked && input.checked) {
          const auto = find("input[name=host_id][value='']");
          if (auto) {
            auto.checked = true;
            auto.dispatchEvent(new Event("change", { bubbles: true }));
          }
        }
      });
      highlightHosts();
      showHost();
      showAfter();
      showSystem();
    };

    const placementQuery = () => {
      const params = new URLSearchParams();
      params.set("vcpus", vcpus.value.trim());
      params.set("ram", ram.value.trim());
      params.set("disk", disk.value.trim());
      const version = find("[name=ip_version]");
      if (version) params.set("ip_version", version.value);
      ["extra_ipv4", "extra_ipv6"].forEach((name) => {
        const input = find(`[name=${name}]`);
        if (input && input.value.trim() !== "") params.set(name, input.value.trim());
      });
      const address = pickMode();
      if (address) params.set("address", address);
      findAll("[name='private_network_ids[]']").forEach((box) => {
        if (box.checked) params.append("private_network_ids[]", box.value);
      });
      return params;
    };

    const fetchPlacement = () => {
      if (!window.fetch || !form.dataset.placementUrl) return;
      if (inflight) inflight.abort();
      const controller = new AbortController();
      inflight = controller;
      fetch(`${form.dataset.placementUrl}?${placementQuery().toString()}`, {
        headers: { Accept: "application/json" },
        credentials: "same-origin",
        signal: controller.signal
      })
        .then((response) => (response.ok ? response.json() : Promise.reject(response.status)))
        .then((data) => {
          placement = data;
          showPlacement();
          showCommand();
        })
        .catch(() => {});
    };

    const queueFetch = () => {
      clearTimeout(timer);
      timer = setTimeout(fetchPlacement, DEBOUNCE_MS);
    };

    const summaries = {
      ssh_keys: () => {
        if (findAll("[data-ssh-key]").length === 0) return "None saved yet";
        const names = checkedNames("[data-ssh-key]");
        return names.length ? names.join(", ") : "None";
      },
      addresses: () => {
        const version = find("[name=ip_version]").value;
        const element = find('[data-setting-summary="addresses"]');
        const address = pickMode() || (element && element.dataset.nextAddress) || "";
        const lead = address ? "" : "Next free IPv4";
        let rest;
        if (version === "ipv4") rest = " only, no IPv6";
        else if (version === "ipv6") rest = "An IPv6 from the host's block, no IPv4";
        else rest = " and an IPv6 from the host's block";
        const extras = (parseInt(find("[name=extra_ipv4]").value, 10) || 0) + (parseInt(find("[name=extra_ipv6]").value, 10) || 0);
        if (extras > 0) rest += `, plus ${extras} extra`;
        if (version === "ipv6") return { address: "", rest };
        return { address, rest: `${lead}${rest}` };
      },
      private_networks: () => {
        if (findAll("[name='private_network_ids[]']").length === 0) return "None yet";
        const names = checkedNames("[name='private_network_ids[]']");
        return names.length ? names.join(", ") : "None";
      },
      firewall: () => {
        const names = checkedNames("[name='firewall_ids[]']");
        return names.length ? names.join(", ") : "None, all incoming traffic";
      },
      startup: () => {
        const parts = [];
        const baseline = find("#vm_baseline");
        if (baseline && baseline.checked) parts.push("Guest baseline");
        parts.push(...checkedNames("[name='script_ids[]']"));
        return parts.length ? parts.join(", ") : "Nothing runs on first boot";
      },
      password: () => {
        const mode = find("[data-password-mode]:checked");
        const value = mode ? mode.value : "none";
        let text = "None, SSH keys only";
        if (value === "set") text = "Your own";
        else if (value === "generate") text = "Generated, shown once";
        const ssh = find("#vm_ssh_password");
        if (value !== "none" && ssh && ssh.checked) text += ", SSH logins allowed";
        return text;
      },
      protection: () => (find("#vm_protected").checked ? "On" : "Off")
    };

    const showSummaries = () => {
      SETTINGS.forEach((key) => {
        const element = find(`[data-setting-summary="${key}"]`);
        if (!element) return;
        const value = summaries[key]();
        if (typeof value === "string") {
          element.textContent = value;
          return;
        }
        const address = element.querySelector("[data-summary-address]");
        const rest = element.querySelector("[data-summary-rest]");
        if (address) address.textContent = value.address;
        if (rest) rest.textContent = value.rest;
      });
    };

    const command = () => {
      const name = nameInput ? nameInput.value.trim() : "";
      const head = `hotdish vm create ${name ? quote(name) : "NAME"}`;
      const flags = [];
      const system = osChoice().value;
      if (system) flags.push(`--os ${quote(system)}`);
      const cpus = parseInt(vcpus.value, 10);
      if (cpus > 0) flags.push(`--cpu ${cpus}`);
      const memory = ramMb(ram.value);
      if (memory !== null) flags.push(`--ram ${ramLabel(memory)}`);
      const storage = diskGb(disk.value);
      if (storage !== null) flags.push(`--disk ${storage}G`);
      const host = chosenHost();
      if (host) flags.push(`--host ${quote(host.name)}`);
      const address = pickMode();
      flags.push(`--ip ${address ? quote(address) : "auto"}`);
      const six = find("[name=address6]");
      if (six && six.value.trim()) flags.push(`--ipv6 ${quote(six.value.trim())}`);
      const version = find("[name=ip_version]").value;
      if (version === "ipv4") flags.push("--only-ipv4");
      if (version === "ipv6") flags.push("--only-ipv6");
      const extra4 = parseInt(find("[name=extra_ipv4]").value, 10) || 0;
      const extra6 = parseInt(find("[name=extra_ipv6]").value, 10) || 0;
      if (extra4 > 0) flags.push(`--extra-ipv4 ${extra4}`);
      if (extra6 > 0) flags.push(`--extra-ipv6 ${extra6}`);
      const keys = findAll("[data-ssh-key]");
      const picked = keys.filter((box) => box.checked);
      if (keys.length > 0 && picked.length === 0) flags.push("--no-ssh-keys");
      else if (picked.length !== keys.length) picked.forEach((box) => flags.push(`--ssh-key ${quote(box.dataset.name)}`));
      checkedNames("[name='firewall_ids[]']").forEach((value) => flags.push(`--firewall ${quote(value)}`));
      checkedNames("[name='private_network_ids[]']").forEach((value) => flags.push(`--private-network ${quote(value)}`));
      checkedNames("[name='script_ids[]']").forEach((value) => flags.push(`--script ${quote(value)}`));
      if (!find("#vm_baseline").checked) flags.push("--no-baseline");
      if (!find("#vm_protected").checked) flags.push("--unprotected");
      const mode = find("[data-password-mode]:checked");
      const passwordMode = mode ? mode.value : "none";
      if (passwordMode === "generate") flags.push("--generate-password");
      if (passwordMode === "set") flags.push("--password-prompt");
      const ssh = find("#vm_ssh_password");
      if (passwordMode !== "none" && ssh && ssh.checked) flags.push("--ssh-password");
      flags.push("--wait");
      const lines = [head];
      let line = "";
      flags.forEach((flag) => {
        if (line && `${line} ${flag}`.length > LINE_WIDTH) {
          lines.push(line);
          line = flag;
        } else {
          line = line ? `${line} ${flag}` : flag;
        }
      });
      if (line) lines.push(line);
      return lines.map((text, index) => (index === 0 ? text : `  ${text}`)).join(" \\\n");
    };

    const terminal = document.querySelector("[data-terminal]");
    const output = terminal && terminal.querySelector("[data-terminal-command]");
    const copy = terminal && terminal.querySelector("[data-terminal-copy]");

    const showCommand = () => {
      if (output) output.textContent = command();
    };

    const wireCopy = () => {
      if (!copy || !output) return;
      let reset = null;
      const said = (text) => {
        copy.textContent = text;
        clearTimeout(reset);
        reset = setTimeout(() => {
          copy.textContent = "Copy";
        }, 2000);
      };
      const selectText = () => {
        const range = document.createRange();
        range.selectNodeContents(output);
        const selection = window.getSelection();
        selection.removeAllRanges();
        selection.addRange(range);
        said("Selected");
      };
      copy.addEventListener("click", () => {
        if (navigator.clipboard && navigator.clipboard.writeText) {
          navigator.clipboard.writeText(output.textContent).then(() => said("Copied"), selectText);
        } else {
          selectText();
        }
      });
    };

    const refresh = () => {
      showSummaries();
      showCommand();
    };

    const wireNewKey = () => {
      const panel = find("[data-new-ssh-key]");
      if (!panel) return;
      const label = panel.querySelector("[data-new-ssh-key-name]");
      const text = panel.querySelector("[data-new-ssh-key-public]");
      const button = panel.querySelector("[data-new-ssh-key-add]");
      const alert = panel.querySelector("[data-new-ssh-key-error]");
      let saving = false;
      let submitAfter = false;

      const showError = (message) => {
        alert.textContent = message;
        alert.classList.toggle("d-none", !message);
      };

      const open = () => {
        [find("#setting_ssh_keys"), panel].forEach((element) => {
          window.bootstrap.Collapse.getOrCreateInstance(element, { toggle: false }).show();
        });
      };

      const append = (key) => {
        const row = find("[data-ssh-key-template]").content.cloneNode(true);
        const box = row.querySelector("[data-ssh-key]");
        box.id = `vm_key_${key.id}`;
        box.value = String(key.id);
        box.dataset.name = key.name;
        row.querySelector("label").htmlFor = box.id;
        row.querySelector("[data-ssh-key-name]").textContent = key.name;
        row.querySelector("[data-ssh-key-fingerprint]").textContent = key.fingerprint;
        find("[data-ssh-key-list]").append(row);
        const empty = find("[data-ssh-keys-empty]");
        if (empty) empty.remove();
      };

      const post = async (name, publicKey) => {
        const meta = document.querySelector('meta[name="csrf-token"]');
        const response = await fetch("/api/v1/ssh-keys", {
          method: "POST",
          credentials: "same-origin",
          headers: {
            Accept: "application/json",
            "Content-Type": "application/json",
            "X-CSRF-Token": meta ? meta.content : ""
          },
          body: JSON.stringify({ name, public_key: publicKey })
        });
        const body = await response.json().catch(() => ({}));
        if (!response.ok || !body.ssh_key) throw new Error(body.error || "Couldn't add that key. Reload the page and try again.");
        return body.ssh_key;
      };

      const add = async () => {
        if (saving) return;
        const name = label.value.trim();
        const publicKey = text.value.trim();
        if (!name || !publicKey) {
          submitAfter = false;
          showError("Name the key and paste its public key.");
          open();
          (name ? text : label).focus();
          return;
        }
        saving = true;
        button.disabled = true;
        label.readOnly = true;
        text.readOnly = true;
        showError("");
        try {
          append(await post(name, publicKey));
          label.value = "";
          text.value = "";
          refresh();
          window.bootstrap.Collapse.getOrCreateInstance(panel, { toggle: false }).hide();
        } catch (error) {
          submitAfter = false;
          showError(error instanceof TypeError ? "Couldn't reach the panel. Try again." : error.message);
          open();
        } finally {
          saving = false;
          button.disabled = false;
          label.readOnly = false;
          text.readOnly = false;
        }
        if (submitAfter) {
          submitAfter = false;
          form.requestSubmit();
        }
      };

      button.addEventListener("click", add);
      label.addEventListener("keydown", (event) => {
        if (event.key !== "Enter" || event.isComposing) return;
        event.preventDefault();
        add();
      });
      form.addEventListener("submit", (event) => {
        if (!label.value.trim() && !text.value.trim()) return;
        event.preventDefault();
        submitAfter = true;
        add();
      });
    };

    const PLACEMENT_INPUTS = [
      "[data-size-preset]",
      "#vm_vcpus",
      "#vm_ram",
      "#vm_disk",
      "[name=os]",
      "[name=ip_version]",
      "[data-ip-mode]",
      "[data-ip-select]",
      "[name=extra_ipv4]",
      "[name=extra_ipv6]",
      "[name='private_network_ids[]']"
    ].join(", ");

    form.addEventListener("input", (event) => {
      if (event.target.matches("[data-review-source=name]")) showName();
      if (event.target.matches("[data-size-slider]")) slide(event.target);
      if (event.target.matches("#vm_vcpus, #vm_ram, #vm_disk")) {
        showSize();
        syncSliders();
      }
      if (event.target.matches(PLACEMENT_INPUTS)) queueFetch();
      refresh();
    });

    form.addEventListener("change", (event) => {
      const target = event.target;
      if (target.matches("[data-size-preset]")) pickSize();
      if (target.matches("[name=os]")) showSystem();
      if (target.matches("[data-ip-mode], [data-ip-select], [name=ip_version]")) showAddress();
      if (target.matches(PLACEMENT_INPUTS)) queueFetch();
      refresh();
    });

    findAll("[data-host-select]").forEach((control) => {
      control.addEventListener("change", () => {
        highlightHosts();
        showHost();
        showAfter();
        showSystem();
        showAddress();
        refresh();
      });
    });

    if (terminal) terminal.classList.remove("d-none");
    wireCopy();
    wireNewKey();
    showName();
    syncSliders();
    showSize();
    showSystem();
    highlightHosts();
    showHost();
    showAddress();
    refresh();
    if (placement) showPlacement();
    else fetchPlacement();
  };

  const init = () => {
    document.querySelectorAll("[data-new-vm]").forEach(wireNewVm);
  };

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
