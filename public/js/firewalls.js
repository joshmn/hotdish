(() => {
  "use strict";

  const PORT_PROTOCOLS = new Set(["tcp", "udp"]);

  const syncRow = (row) => {
    const protocol = row.querySelector("[data-firewall-protocol]");
    const ports = row.querySelector("[data-firewall-ports]");
    const source = row.querySelector("[data-firewall-source]");
    const cidr = row.querySelector("[data-firewall-cidr]");
    if (protocol && ports) {
      const usesPorts = PORT_PROTOCOLS.has(protocol.value);
      ports.readOnly = !usesPorts;
      ports.placeholder = usesPorts ? "All ports" : "";
      if (!usesPorts) ports.value = "";
    }
    if (source && cidr) {
      cidr.classList.toggle("d-none", source.value !== "custom");
    }
  };

  const nextIndex = (body) => {
    let highest = -1;
    body.querySelectorAll("[data-firewall-protocol]").forEach((select) => {
      const match = /_(\d+)$/.exec(select.name);
      if (match) highest = Math.max(highest, Number(match[1]));
    });
    return highest + 1;
  };

  const syncEmpty = (form, body) => {
    const empty = form.querySelector("[data-firewall-empty]");
    if (empty) empty.classList.toggle("d-none", body.querySelector("[data-firewall-rule]") !== null);
  };

  const wire = (form) => {
    const body = form.querySelector("[data-firewall-rules]");
    const template = document.querySelector("template[data-firewall-template]");
    if (!body) return;
    body.querySelectorAll("[data-firewall-rule]").forEach(syncRow);

    body.addEventListener("change", (event) => {
      const row = event.target.closest("[data-firewall-rule]");
      if (row) syncRow(row);
    });

    body.addEventListener("click", (event) => {
      const button = event.target.closest("[data-firewall-remove]");
      if (!button) return;
      const row = button.closest("[data-firewall-rule]");
      if (row) row.remove();
      syncEmpty(form, body);
    });

    const add = form.querySelector("[data-firewall-add]");
    if (add && template) {
      add.addEventListener("click", () => {
        const html = template.innerHTML.replaceAll("__INDEX__", String(nextIndex(body)));
        body.insertAdjacentHTML("beforeend", html.trim());
        const row = body.lastElementChild;
        if (row) {
          syncRow(row);
          const first = row.querySelector("select, input");
          if (first) first.focus();
        }
        syncEmpty(form, body);
      });
    }
  };

  document.addEventListener("DOMContentLoaded", () => {
    document.querySelectorAll("form[data-firewall-form]").forEach(wire);
  });
})();
