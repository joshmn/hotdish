(() => {
  const element = id => document.getElementById("api-" + id);
  const list = element("list");
  const search = element("search");
  const method = element("method");
  const language = element("language");
  const code = element("code");
  const colors = {GET: "success", POST: "primary", PUT: "warning", PATCH: "info", HEAD: "secondary"};
  const endpoints = [];
  let current;

  function node(tag, classes, text) {
    const item = document.createElement(tag);
    item.className = classes;
    item.textContent = text;
    return item;
  }

  function badge(verb) {
    const color = colors[verb] || "secondary";
    return node("span", `badge font-monospace bg-${color}-subtle text-${color}-emphasis`, verb);
  }

  function requestUrl({path, operation}) {
    const url = new URL(location.origin);
    for (const param of operation.parameters || []) {
      if (param.example === undefined) continue;
      if (param.in === "path") path = path.replace("{" + param.name + "}", encodeURIComponent(param.example));
      if (param.in === "query") url.searchParams.set(param.name, param.example);
    }
    url.pathname = path;
    return url.href;
  }

  function pythonValue(value) {
    if (value === null) return "None";
    if (typeof value === "boolean") return value ? "True" : "False";
    if (Array.isArray(value)) return "[" + value.map(pythonValue).join(", ") + "]";
    if (typeof value === "object") {
      const fields = Object.entries(value).map(([key, val]) => JSON.stringify(key) + ": " + pythonValue(val));
      return "{" + fields.join(", ") + "}";
    }
    return JSON.stringify(value);
  }

  function curlCommand({verb, url, media, binary, body, head}) {
    const lines = [];
    const flag = head ? " --head" : verb === "GET" ? "" : " -X " + verb;
    lines.push("curl" + flag + ' -H "Authorization: Bearer $HOTDISH_TOKEN"');
    if (media) lines.push(`-H 'Content-Type: ${media}'`);
    if (binary) lines.push("--data-binary @chunk.bin");
    if (body) lines.push(`--data '${JSON.stringify(body).replaceAll("'", "'\\''")}'`);
    lines.push(`'${url}'`);
    return lines.join(" \\\n  ");
  }

  function pythonCommand({verb, url, binary, body, head}) {
    const lines = [];
    lines.push("import os", "import requests");
    if (binary) lines.push("from pathlib import Path");
    lines.push("", `response = requests.${verb.toLowerCase()}(`, `    "${url}",`,
      '    headers={', '        "Authorization": "Bearer " + os.environ["HOTDISH_TOKEN"],');
    if (binary) lines.push('        "Content-Type": "application/octet-stream",');
    lines.push("    },");
    if (binary) lines.push('    data=Path("chunk.bin").read_bytes(),');
    if (body) lines.push(`    json=${pythonValue(body)},`);
    lines.push(")", "response.raise_for_status()", head ? "print(response.headers)" : "print(response.json())");
    return lines.join("\n");
  }

  function rubyCommand({verb, url, media, binary, body, head}) {
    const method = verb[0] + verb.slice(1).toLowerCase();
    const lines = ['require "net/http"', "", `uri = URI("${url}")`,
      `request = Net::HTTP::${method}.new(uri)`,
      'request["Authorization"] = "Bearer " + ENV.fetch("HOTDISH_TOKEN")'];
    if (media) lines.push(`request["Content-Type"] = "${media}"`);
    if (binary) lines.push('request.body = File.binread("chunk.bin")');
    if (body) lines.push(`request.body = '${JSON.stringify(body).replace(/[\\']/g, char => "\\" + char)}'`);
    lines.push("", 'response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https") do |http|',
      "  http.request(request)", "end", "response.value", head ? "p response.to_hash" : "puts response.body");
    return lines.join("\n");
  }

  function javascriptCommand({verb, url, media, binary, body, head}) {
    const lines = [];
    if (binary) lines.push('const { readFileSync } = require("node:fs");', "");
    lines.push(`fetch("${url}", {`, `  method: "${verb}",`, "  headers: {",
      '    Authorization: "Bearer " + process.env.HOTDISH_TOKEN,');
    if (media) lines.push(`    "Content-Type": "${media}",`);
    lines.push("  },");
    if (binary) lines.push('  body: readFileSync("chunk.bin"),');
    if (body) lines.push(`  body: JSON.stringify(${JSON.stringify(body)}),`);
    lines.push("}).then(async response => {", '  if (!response.ok) throw new Error("HTTP " + response.status);',
      head ? "  console.log(response.headers);" : "  console.log(await response.json());", "});");
    return lines.join("\n");
  }

  const commands = {curl: curlCommand, Python: pythonCommand, Ruby: rubyCommand, JavaScript: javascriptCommand};

  function showCommand() {
    const {verb, operation} = current;
    const content = operation.requestBody?.content;
    const media = content && Object.keys(content)[0];
    element("command").textContent = commands[language.value]({
      verb, url: requestUrl(current), media, head: verb === "HEAD",
      binary: media === "application/octet-stream", body: content?.["application/json"]?.example
    });
  }

  function showParameters({parameters = [], requestBody}) {
    const fields = element("fields");
    fields.replaceChildren();
    function row(name, source, schema, required) {
      const type = schema.type === "array" ? schema.items.type + "[]" : schema.format || schema.type;
      const tr = document.createElement("tr");
      tr.append(node("td", "ps-0 font-monospace text-break", name), node("td", "", source),
        node("td", "text-body-secondary", type), node("td", "pe-0", required ? "Yes" : "No"));
      fields.append(tr);
    }
    for (const param of parameters) row(param.name, param.in, param.schema, param.required);
    const schema = requestBody?.content["application/json"]?.schema;
    for (const [name, type] of Object.entries(schema?.properties || {})) {
      row(name, "body", type, schema.required?.includes(name));
    }
    const upload = requestBody?.content["application/octet-stream"];
    if (upload) row("ISO chunk", "body", upload.schema, true);
    const count = fields.children.length;
    element("parameters").hidden = !count;
    element("parameters").open = count <= 6;
    element("param-count").textContent = "(" + count + ")";
  }

  function sample(schema, key) {
    if (schema.example !== undefined) return schema.example;
    if (schema.type === "object") {
      return Object.fromEntries(Object.entries(schema.properties || {}).map(([name, value]) => [name, sample(value, name)]));
    }
    if (schema.type === "array") return schema.items.properties ? [sample(schema.items)] : [];
    if (schema.type === "boolean") return key !== "timed_out";
    const values = {host: "rack01", job_id: 42, query: "web01", password: "<generated password>"};
    return values[key] ?? (schema.type === "string" ? "..." : 1);
  }

  function showResponse() {
    const selected = current.operation.responses[code.value];
    const media = selected.content?.["application/json"];
    let text = "No response body";
    if (media) {
      const data = code.value === "401" ? {error: "sign in or send an API token first"} :
        code.value === "default" ? {error: "The request failed."} : media.example ?? sample(media.schema);
      text = JSON.stringify(data, null, 2);
    }
    element("response").textContent = text;
  }

  function select(endpoint) {
    current = endpoint;
    element("detail").hidden = !endpoint;
    if (!endpoint) return;
    const {verb, path, operation} = endpoint;
    for (const item of endpoints) {
      const selected = item === endpoint;
      item.link.classList.toggle("bg-primary-subtle", selected);
      item.link.setAttribute("aria-current", selected ? "true" : "false");
    }
    element("title").textContent = operation.summary;
    element("verb").replaceChildren(badge(verb));
    element("path").textContent = path;
    element("scope").textContent = ["GET", "HEAD"].includes(verb) ? "Read-only or full token" : "Full token required";
    showCommand();
    showParameters(operation);
    code.replaceChildren();
    for (const [status, response] of Object.entries(operation.responses)) {
      code.add(new Option((status === "default" ? "Other" : status) + " " + response.description, status));
    }
    showResponse();
  }

  function filter() {
    const terms = search.value.toLowerCase().trim().split(/\s+/);
    const results = endpoints.filter(item => {
      const matches = (!method.value || item.verb === method.value) && terms.every(term => item.search.includes(term));
      item.link.hidden = !matches;
      return matches;
    });
    element("count").textContent = results.length === 1 ? "1 endpoint" : results.length + " endpoints";
    element("reset").hidden = !method.value && !search.value;
    if (!results.includes(current)) select(results[0]);
    list.scrollTop = 0;
    if (current) reveal(current.link);
  }

  function reveal(link) {
    const bounds = list.getBoundingClientRect();
    const row = link.getBoundingClientRect();
    if (row.top < bounds.top || row.bottom > bounds.bottom) list.scrollTop += row.top - bounds.top - 1;
  }

  function followLink() {
    const match = endpoints.find(item => item.link.hash === location.hash) || endpoints[0];
    if (match.link.hidden) clearFilters();
    select(match);
    reveal(match.link);
  }

  function clearFilters() {
    search.value = "";
    method.value = "";
    filter();
  }

  function display(doc) {
    for (const [path, methods] of Object.entries(doc.paths)) {
      for (const [key, operation] of Object.entries(methods)) {
        const verb = key.toUpperCase();
        const link = node("a", "list-group-item list-group-item-action px-3 py-2", "");
        link.href = "#" + operation.operationId;
        const title = node("div", "d-flex align-items-center gap-2 fw-medium", "");
        title.append(badge(verb), document.createTextNode(operation.summary));
        link.append(title, node("div", "small text-body-secondary font-monospace text-break mt-1", path));
        const search = [verb, path, operation.summary, ...operation.tags].join(" ").toLowerCase();
        endpoints.push({verb, path, operation, link, search});
      }
    }
    const order = item => (item.verb === "HEAD" ? "2" : item.path.startsWith("/api/v1/vms") ? "0" : "1") + item.path + " " + item.verb;
    endpoints.sort((a, b) => order(a).localeCompare(order(b)));
    for (const verb of new Set(endpoints.map(item => item.verb))) method.add(new Option(verb, verb));
    list.replaceChildren(...endpoints.map(item => item.link));
    element("status").hidden = true;
    element("reference").hidden = false;
    filter();
    followLink();
    list.addEventListener("click", event => {
      const link = event.target.closest("a");
      if (link && link.hash === location.hash) followLink();
    });
    search.addEventListener("input", filter);
    method.addEventListener("change", filter);
    language.addEventListener("change", showCommand);
    code.addEventListener("change", showResponse);
    element("reset").addEventListener("click", clearFilters);
    window.addEventListener("hashchange", followLink);
  }

  fetch(document.getElementById("openapi-download").href)
    .then(response => {
      if (!response.ok) throw new Error();
      return response.json();
    })
    .then(display)
    .catch(() => {
      element("reference").hidden = true;
      element("status").hidden = false;
      element("status").textContent = "Could not load the API reference. Refresh the page to try again.";
    });
})();
