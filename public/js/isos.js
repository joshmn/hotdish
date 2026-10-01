(() => {
  const csrf = () => {
    const meta = document.querySelector('meta[name="csrf-token"]');
    return meta ? meta.getAttribute("content") || "" : "";
  };

  const send = async (url, options) => {
    const headers = Object.assign({ "X-CSRF-Token": csrf(), Accept: "application/json" }, options.headers || {});
    const response = await fetch(url, Object.assign({ credentials: "same-origin" }, options, { headers }));
    let body = {};
    try {
      body = await response.json();
    } catch (error) {
      body = {};
    }
    if (!response.ok) throw new Error(body.error || "The panel answered " + response.status);
    return body;
  };

  const json = (url, data) => send(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(data),
  });

  const megabytes = bytes => (bytes / (1024 * 1024)).toFixed(0) + " MB";

  document.querySelectorAll("form[data-iso-confirm]").forEach(form => {
    form.addEventListener("submit", event => {
      if (!window.confirm(form.dataset.isoConfirm)) event.preventDefault();
    });
  });

  document.querySelectorAll("[data-iso-upload]").forEach(root => {
    const hostId = root.dataset.hostId;
    const fileInput = root.querySelector("[data-iso-file]");
    const checksum = root.querySelector("[data-iso-checksum]");
    const start = root.querySelector("[data-iso-start]");
    const stop = root.querySelector("[data-iso-cancel]");
    const progress = root.querySelector("[data-iso-progress]");
    const bar = root.querySelector("[data-iso-bar]");
    const status = root.querySelector("[data-iso-status]");
    let stopping = false;

    const show = (done, total) => {
      const percent = total > 0 ? Math.floor((done / total) * 100) : 0;
      progress.classList.remove("d-none");
      progress.setAttribute("aria-valuenow", String(percent));
      bar.style.width = percent + "%";
      status.textContent = megabytes(done) + " of " + megabytes(total) + " uploaded";
    };

    const finish = message => {
      start.disabled = false;
      stop.classList.add("d-none");
      status.textContent = message;
    };

    stop.addEventListener("click", () => {
      stopping = true;
      stop.disabled = true;
    });

    start.addEventListener("click", async () => {
      const file = fileInput.files && fileInput.files[0];
      if (!file) {
        status.textContent = "Pick an ISO file first.";
        return;
      }
      stopping = false;
      start.disabled = true;
      stop.disabled = false;
      stop.classList.remove("d-none");
      try {
        const begun = await json("/api/v1/hosts/" + hostId + "/isos/uploads", { name: file.name, size_bytes: file.size });
        const iso = begun.iso;
        const chunk = begun.chunk_bytes || 4 * 1024 * 1024;
        let offset = begun.offset || 0;
        if (offset > 0) status.textContent = "Resuming at " + megabytes(offset);
        while (offset < file.size) {
          if (stopping) {
            finish("Stopped at " + megabytes(offset) + ". Pick the same file and press Upload to resume.");
            return;
          }
          const piece = file.slice(offset, Math.min(offset + chunk, file.size));
          let attempt = 0;
          for (;;) {
            try {
              const answer = await send("/api/v1/isos/" + iso.id + "/upload?offset=" + offset, {
                method: "PUT",
                headers: { "Content-Type": "application/octet-stream" },
                body: piece,
              });
              offset = answer.offset;
              break;
            } catch (error) {
              attempt += 1;
              if (attempt >= 3) throw error;
              await new Promise(resolve => setTimeout(resolve, 2000 * attempt));
            }
          }
          show(offset, file.size);
        }
        status.textContent = "Checking the file on the host";
        await json("/api/v1/isos/" + iso.id + "/upload/finish", { sha256: checksum.value.trim() });
        finish("Uploaded " + file.name + ".");
        window.location.reload();
      } catch (error) {
        finish("The upload stopped: " + error.message + " Pick the same file and press Upload to resume.");
      }
    });
  });
})();
