(function () {
  "use strict";

  var DEFAULT_HEIGHT = 200;
  var GAP_STEPS = 3;
  var AXIS_SIZE = 72;
  var DAY = 86400;
  var SELECT_MIN_PX = 8;
  var MARKER_HIT_PX = 6;
  var DEFAULT_RANGE = "1h";
  var LIVE_MAX = 3600;
  var MIN_SPAN = 60;
  var MAX_SPAN = 90 * DAY;
  var PRESETS = { "5m": 300, "15m": 900, "30m": 1800, "1h": 3600, "3h": 10800, "6h": 21600, "12h": 43200, "24h": DAY, "3d": 3 * DAY, "7d": 7 * DAY, "14d": 14 * DAY, "30d": 30 * DAY, "90d": 90 * DAY };
  var registry = [];
  var probe = null;

  function ChartError(text) {
    this.name = "ChartError";
    this.message = text;
  }
  ChartError.prototype = Object.create(Error.prototype);

  function sentence(text) {
    var value = String(text || "").trim();
    if (!value) return value;
    value = value.charAt(0).toUpperCase() + value.slice(1);
    return /[.?!]$/.test(value) ? value : value + ".";
  }

  function periodView(period) {
    if (period.range === "custom") return { windowSeconds: null, spanSeconds: null, fixed: [period.from, period.to] };
    var span = PRESETS[period.range] || PRESETS[DEFAULT_RANGE];
    return { windowSeconds: span <= LIVE_MAX ? span : null, spanSeconds: span, fixed: null };
  }

  function writePeriod(params, period) {
    params.delete("range");
    params.delete("from");
    params.delete("to");
    if (period.range === "custom") {
      params.set("from", String(period.from));
      params.set("to", String(period.to));
    } else {
      params.set("range", period.range);
    }
  }

  function cssVar(name, fallback) {
    var value = getComputedStyle(document.documentElement).getPropertyValue(name).trim();
    return value || fallback;
  }

  function hexColor(value) {
    if (!probe) probe = document.createElement("canvas").getContext("2d");
    probe.fillStyle = "#000000";
    probe.fillStyle = value;
    return probe.fillStyle;
  }

  function withAlpha(value, alpha) {
    var hex = hexColor(value);
    var match = /^#([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})$/i.exec(hex);
    if (!match) return hex;
    return "rgba(" + parseInt(match[1], 16) + ", " + parseInt(match[2], 16) + ", " + parseInt(match[3], 16) + ", " + alpha + ")";
  }

  function theme() {
    var body = getComputedStyle(document.body);
    return {
      body: cssVar("--bs-body-color", "#212529"),
      muted: cssVar("--bs-secondary-color", "#6c757d"),
      grid: cssVar("--bs-border-color", "#dee2e6"),
      font: "12px " + (body.fontFamily || "system-ui, sans-serif"),
      series: [1, 2, 3, 4, 5, 6].map(function (index) {
        return cssVar("--app-series-" + index, cssVar("--bs-body-color", "#212529"));
      })
    };
  }

  function round(value, places) {
    var factor = Math.pow(10, places);
    return Math.round(value * factor) / factor;
  }

  function formatBytes(value) {
    var units = ["B", "KB", "MB", "GB", "TB"];
    var size = Math.abs(value);
    var index = 0;
    while (size >= 1024 && index < units.length - 1) {
      size /= 1024;
      index += 1;
    }
    var text = index === 0 ? String(Math.round(size)) : String(round(size, size < 10 ? 1 : 0));
    return (value < 0 ? "-" : "") + text + " " + units[index];
  }

  function niceStep(raw, base) {
    var mults = base === 1024 ? [1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024] : [1, 2, 2.5, 5, 10];
    var power = base === 1024 ? Math.max(0, Math.floor(Math.log(raw) / Math.log(1024))) : Math.floor(Math.log10(raw));
    var magnitude = Math.pow(base === 1024 ? 1024 : 10, power);
    var scaled = raw / magnitude;
    for (var i = 0; i < mults.length; i++) {
      if (mults[i] >= scaled - 1e-9) return mults[i] * magnitude;
    }
    return mults[mults.length - 1] * magnitude;
  }

  function niceScale(max, base, fallback) {
    if (!(max > 0)) return { top: fallback, step: fallback / 4 };
    var step = niceStep(max / 4, base);
    return { top: Math.ceil(max / step - 1e-9) * step, step: step };
  }

  var UNITS = {
    percent: {
      format: function (value) { return Math.round(value) + "%"; },
      tick: function (value) { return round(value, 1) + "%"; },
      scale: function (max) {
        if (max > 100) return niceScale(max, 10, 100);
        var target = Math.max(5, Math.ceil(max * 1.4 / 5) * 5);
        if (target >= 100) return { top: 100, step: 25 };
        return niceScale(target, 10, 100);
      }
    },
    bytes_per_second: {
      format: function (value) { return formatBytes(value) + "/s"; },
      tick: function (value) { return formatBytes(value) + "/s"; },
      scale: function (max) { return niceScale(max, 1024, 1024); }
    },
    bytes: {
      format: function (value) { return formatBytes(value); },
      tick: function (value) { return formatBytes(value); },
      scale: function (max) { return niceScale(max, 1024, 1024); }
    },
    celsius: {
      format: function (value) { return round(value, 1) + " C"; },
      tick: function (value) { return round(value, 0) + " C"; },
      scale: function (max, min) {
        if (!(max > 0)) return { bottom: 0, top: 100, step: 25 };
        var bottom = Math.max(0, Math.floor(((min === undefined ? 0 : min) - 2) / 10) * 10);
        var span = Math.max(max + 2 - bottom, 10);
        var step = span <= 20 ? 5 : span <= 50 ? 10 : 20;
        return { bottom: bottom, top: bottom + Math.ceil(span / step) * step, step: step };
      }
    },
    number: {
      format: function (value) { return String(round(value, 2)); },
      tick: function (value) { return String(round(value, 2)); },
      scale: function (max) { return niceScale(max, 10, 1); }
    }
  };

  var ALIASES = { "%": "percent", "bytes/s": "bytes_per_second", "bps": "bytes_per_second", "rate": "bytes_per_second", "": "number" };

  function unitFor(name) {
    var key = ALIASES.hasOwnProperty(name || "") ? ALIASES[name || ""] : name;
    return UNITS[key] || UNITS.number;
  }

  var formatTime = null;
  var formatSeconds = null;
  var formatHour = null;
  var formatDay = null;

  function timeLabels(u, splits, axisIdx, space, incr) {
    if (!formatTime) {
      formatTime = uPlot.fmtDate("{h}:{mm}{aa}");
      formatSeconds = uPlot.fmtDate("{h}:{mm}:{ss}{aa}");
      formatHour = uPlot.fmtDate("{h}{aa}");
      formatDay = uPlot.fmtDate("{MMM} {D}");
    }
    var span = u.scales.x.max - u.scales.x.min;
    return splits.map(function (value) {
      var date = new Date(value * 1000);
      var midnight = date.getHours() === 0 && date.getMinutes() === 0;
      if (incr >= DAY || (span > 1.5 * DAY && midnight)) return formatDay(date);
      if (incr < 60) return formatSeconds(date);
      if (date.getMinutes() === 0) return formatHour(date);
      return formatTime(date);
    });
  }

  function withGaps(points, step) {
    var out = [];
    var limit = step * GAP_STEPS;
    var previous = null;
    points.slice().sort(function (a, b) { return a[0] - b[0]; }).forEach(function (point) {
      var ts = point[0];
      var value = point[1];
      if (typeof ts !== "number" || !isFinite(ts)) return;
      if (previous !== null && ts <= previous) return;
      if (previous !== null && ts - previous > limit) out.push([previous + step, null]);
      out.push([ts, typeof value === "number" && isFinite(value) ? Math.max(value, 0) : null]);
      previous = ts;
    });
    return out;
  }

  function align(all) {
    var seen = {};
    all.forEach(function (points) {
      points.forEach(function (point) { seen[point[0]] = true; });
    });
    var xs = Object.keys(seen).map(Number).sort(function (a, b) { return a - b; });
    var columns = all.map(function (points) {
      var lookup = {};
      points.forEach(function (point) { lookup[point[0]] = point[1]; });
      return xs.map(function (x) { return lookup.hasOwnProperty(x) ? lookup[x] : undefined; });
    });
    return [xs].concat(columns);
  }

  function message(el, text) {
    el.textContent = "";
    var note = document.createElement("p");
    note.className = "chart__empty text-body-secondary small mb-0";
    note.textContent = text;
    el.appendChild(note);
  }

  function observeResize(el, callback) {
    if (typeof ResizeObserver === "undefined") {
      window.addEventListener("resize", callback);
      return;
    }
    var frame = null;
    var lastWidth = el.clientWidth;
    var lastHeight = el.clientHeight;
    new ResizeObserver(function () {
      if (el.clientWidth === lastWidth && el.clientHeight === lastHeight) return;
      lastWidth = el.clientWidth;
      lastHeight = el.clientHeight;
      if (frame) cancelAnimationFrame(frame);
      frame = requestAnimationFrame(callback);
    }).observe(el);
  }

  function lastValue(column) {
    for (var i = column.length - 1; i >= 0; i--) {
      if (typeof column[i] === "number") return column[i];
    }
    return null;
  }

  function measure(font, texts) {
    if (!probe) probe = document.createElement("canvas").getContext("2d");
    probe.font = font;
    return texts.reduce(function (widest, text) { return Math.max(widest, probe.measureText(String(text)).width); }, 0);
  }

  function timeseries(el, options) {
    var series = options.series || [{ url: options.url, label: options.label || "" }];
    var unit = unitFor(options.unit);
    var legend = options.legend || null;
    var summary = options.summary || null;
    var totals = options.totals || null;
    var capacity = Number(options.capacity) || 0;
    var capacityUnit = options.capacityUnit || "";
    var offset = Number(options.seriesOffset) || 0;
    var markersUrl = options.markersUrl || null;
    var state = { data: null, plot: null, windowSeconds: options.windowSeconds || null, spanSeconds: options.spanSeconds || null, fixed: options.fixed || null, step: 60, scale: unit.scale(0), cursor: null, markers: [] };
    var tip = null;

    function destroy() {
      if (state.plot) {
        state.plot.destroy();
        state.plot = null;
      }
      if (tip) tip.classList.add("d-none");
    }

    function width() {
      return Math.max(el.clientWidth, 120);
    }

    function height() {
      if (el.matches("[data-grid] [data-grid-plot]")) return Math.max(el.clientHeight, 70);
      return options.height || DEFAULT_HEIGHT;
    }

    function legendItems() {
      if (!legend) return [];
      if (legend.childElementCount !== series.length) {
        legend.textContent = "";
        var colors = theme().series;
        series.forEach(function (entry, index) {
          var item = document.createElement("span");
          item.className = "d-inline-flex align-items-center gap-2";
          if (series.length > 1) {
            var swatch = document.createElement("span");
            swatch.className = "chart__swatch";
            swatch.style.backgroundColor = colors[index % colors.length];
            item.appendChild(swatch);
            var label = document.createElement("span");
            label.textContent = entry.label || "";
            label.className = "text-body-secondary";
            item.appendChild(label);
          }
          var value = document.createElement("span");
          value.className = "fw-medium text-body";
          value.setAttribute("data-chart-value", "");
          item.appendChild(value);
          legend.appendChild(item);
        });
      }
      return Array.prototype.map.call(legend.children, function (item) { return item.querySelector("[data-chart-value]"); });
    }

    function paintStats() {
      var stats = options.stats || null;
      if (!stats) return;
      var column = state.data && series.length === 1 ? state.data[1] : null;
      var values = column ? column.filter(function (value) { return typeof value === "number"; }) : [];
      if (!values.length) {
        stats.textContent = "";
        stats.classList.add("d-none");
        return;
      }
      var total = values.reduce(function (sum, value) { return sum + value; }, 0);
      var peak = values.reduce(function (top, value) { return Math.max(top, value); }, 0);
      if (options.statsAverageOnly) {
        var span = spanLabel();
        stats.textContent = ", " + (span ? span + " average " : "average ") + unit.format(total / values.length);
      } else {
        stats.textContent = "average " + unit.format(total / values.length) + ", peak " + unit.format(peak);
      }
      stats.classList.remove("d-none");
    }

    function seriesTotals(column) {
      var xs = state.data[0];
      var limit = state.step * GAP_STEPS;
      var sum = 0;
      var count = 0;
      var peak = null;
      var area = 0;
      column.forEach(function (value, index) {
        if (typeof value !== "number") return;
        sum += value;
        count += 1;
        if (peak === null || value > peak) peak = value;
        var next = index + 1 < xs.length ? xs[index + 1] - xs[index] : state.step;
        area += value * Math.min(next, limit);
      });
      return count ? { average: sum / count, peak: peak, total: area } : null;
    }

    function formatCapacity(value) {
      if (capacityUnit === "bytes") return formatBytes(value);
      return String(round(value, value < 10 ? 1 : 0)) + " " + capacityUnit;
    }

    function withShare(value) {
      if (!capacity) return unit.format(value);
      return unit.format(value) + " (" + formatCapacity(value / 100 * capacity) + ")";
    }

    function totalsCell(tag, text, className) {
      var cell = document.createElement(tag);
      cell.textContent = text;
      if (className) cell.className = className;
      return cell;
    }

    function paintTotals() {
      if (!totals) return;
      var rows = state.data ? series.map(function (entry, index) { return { entry: entry, index: index, figures: seriesTotals(state.data[index + 1]) }; }).filter(function (row) { return row.figures; }) : [];
      totals.textContent = "";
      if (!rows.length) {
        totals.classList.add("d-none");
        return;
      }
      var rate = unit === UNITS.bytes_per_second;
      var labelled = series.length > 1;
      var columns = [];
      if (rate) columns.push({ title: "Total", value: function (figures) { return formatBytes(figures.total); } });
      columns.push({ title: "Average", value: function (figures) { return withShare(figures.average); } });
      columns.push({ title: "Peak", value: function (figures) { return withShare(figures.peak); } });
      if (capacity) columns.push({ title: "Size", value: function () { return formatCapacity(capacity); } });
      var head = document.createElement("thead");
      var headRow = document.createElement("tr");
      if (labelled) headRow.appendChild(totalsCell("th", "", "ps-0"));
      columns.forEach(function (column, index) {
        headRow.appendChild(totalsCell("th", column.title, "fw-normal text-body-secondary" + (!labelled && index === 0 ? " ps-0" : "")));
      });
      head.appendChild(headRow);
      var body = document.createElement("tbody");
      var colors = theme().series;
      rows.forEach(function (row) {
        var tr = document.createElement("tr");
        if (labelled) {
          var name = document.createElement("th");
          name.className = "fw-normal text-body-secondary ps-0";
          name.scope = "row";
          var label = document.createElement("span");
          label.className = "d-inline-flex align-items-center gap-2";
          var swatch = document.createElement("span");
          swatch.className = "chart__swatch";
          swatch.style.backgroundColor = colors[(row.index + offset) % colors.length];
          label.appendChild(swatch);
          label.appendChild(document.createTextNode(row.entry.label || ""));
          name.appendChild(label);
          tr.appendChild(name);
        }
        columns.forEach(function (column, index) {
          tr.appendChild(totalsCell("td", column.value(row.figures), "fw-medium" + (!labelled && index === 0 ? " ps-0" : "")));
        });
        body.appendChild(tr);
      });
      totals.appendChild(head);
      totals.appendChild(body);
      totals.classList.remove("d-none");
    }

    function spanLabel() {
      var seconds = state.fixed ? null : state.spanSeconds || state.windowSeconds;
      if (!seconds) return "";
      if (seconds % 86400 === 0) return seconds / 86400 + " d";
      if (seconds % 3600 === 0) return seconds / 3600 + " h";
      return "";
    }

    function paintLegend() {
      var cells = legendItems();
      if (!cells.length) return;
      var colors = theme().series;
      Array.prototype.forEach.call(legend.querySelectorAll(".chart__swatch"), function (swatch, index) {
        swatch.style.backgroundColor = colors[(index + offset) % colors.length];
      });
      cells.forEach(function (cell, index) {
        var column = state.data ? state.data[index + 1] : [];
        var value = state.cursor === null ? lastValue(column) : column[state.cursor];
        cell.textContent = typeof value === "number" ? unit.format(value) : "-";
      });
    }

    function stamp(ts) {
      return new Date(ts * 1000).toLocaleString([], { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
    }

    function paintSummary() {
      if (!summary) return;
      if (!state.data || state.data[0].length === 0) {
        summary.textContent = "";
        return;
      }
      if (summary.childElementCount !== series.length + 1) {
        summary.textContent = "";
        var lead = document.createElement("span");
        summary.appendChild(lead);
        series.forEach(function () {
          var item = document.createElement("span");
          item.className = "d-inline-flex align-items-center gap-1 ms-2";
          if (series.length > 1) {
            var swatch = document.createElement("span");
            swatch.className = "chart__swatch";
            item.appendChild(swatch);
            var name = document.createElement("span");
            item.appendChild(name);
          }
          var value = document.createElement("span");
          value.className = "text-body";
          item.appendChild(value);
          summary.appendChild(item);
        });
      }
      var colors = theme().series;
      summary.children[0].textContent = state.cursor === null ? (series.length > 1 ? "" : "now") : stamp(state.data[0][state.cursor]);
      series.forEach(function (entry, index) {
        var item = summary.children[index + 1];
        var column = state.data[index + 1];
        var value = state.cursor === null ? lastValue(column) : column[state.cursor];
        var text = typeof value === "number" ? unit.format(value) : "-";
        if (series.length > 1) {
          item.children[0].style.backgroundColor = colors[(index + offset) % colors.length];
          item.children[1].textContent = entry.label || "";
          item.children[2].textContent = text;
        } else {
          item.children[0].textContent = text;
        }
      });
    }

    function markerBounds() {
      if (state.fixed) return [state.fixed[0], state.fixed[1]];
      var now = Math.floor(Date.now() / 1000);
      return [now - (state.spanSeconds || state.windowSeconds || DAY), now];
    }

    function fetchMarkers() {
      if (!markersUrl) return Promise.resolve([]);
      var bounds = markerBounds();
      var url = new URL(markersUrl, window.location.href);
      url.searchParams.set("from", String(Math.floor(bounds[0])));
      url.searchParams.set("to", String(Math.ceil(bounds[1])));
      return fetch(url.pathname + url.search, { credentials: "same-origin", headers: { Accept: "application/json" } })
        .then(function (response) { return response.ok ? response.json() : []; })
        .then(function (body) {
          var list = Array.isArray(body) ? body : (body && body.events) || [];
          return list.filter(function (item) { return item && typeof item.ts === "number" && isFinite(item.ts); });
        })
        .catch(function () { return []; });
    }

    function refreshMarkers() {
      if (!markersUrl) return Promise.resolve();
      return fetchMarkers().then(function (list) {
        state.markers = list;
        if (state.plot) state.plot.redraw();
      });
    }

    function nearMarker(u) {
      var left = u.cursor.left;
      if (left === undefined || left === null || left < 0 || !state.markers.length) return null;
      var found = null;
      var best = MARKER_HIT_PX + 1;
      state.markers.forEach(function (marker) {
        if (marker.ts < u.scales.x.min || marker.ts > u.scales.x.max) return;
        var distance = Math.abs(u.valToPos(marker.ts, "x") - left);
        if (distance < best) {
          best = distance;
          found = marker;
        }
      });
      return found;
    }

    function ensureTip() {
      if (!tip) {
        tip = document.createElement("div");
        tip.className = "chart-marker position-absolute z-3 pe-none text-nowrap rounded border bg-body px-2 py-1 small shadow-sm d-none";
        tip.setAttribute("role", "tooltip");
        var label = document.createElement("div");
        label.className = "chart-marker__label fw-medium";
        var time = document.createElement("div");
        time.className = "text-body-secondary";
        tip.appendChild(label);
        tip.appendChild(time);
      }
      if (tip.parentNode !== el) el.appendChild(tip);
      return tip;
    }

    function paintMarker(u) {
      var marker = nearMarker(u);
      u.over.style.cursor = marker && marker.href ? "pointer" : "";
      if (!marker) {
        if (tip) tip.classList.add("d-none");
        return;
      }
      var box = ensureTip();
      box.children[0].textContent = marker.label || marker.kind || "";
      box.children[1].textContent = stamp(marker.ts);
      box.classList.remove("d-none");
      var over = u.over.getBoundingClientRect();
      var root = el.getBoundingClientRect();
      var x = over.left - root.left + u.valToPos(marker.ts, "x");
      var left = Math.max(0, Math.min(x - box.offsetWidth / 2, el.clientWidth - box.offsetWidth));
      box.style.left = left + "px";
      box.style.top = Math.max(0, over.top - root.top + 4) + "px";
    }

    var MARKER_WORDS = { backup: "Backup", resize: "Resize", disk: "Disk", snapshot: "Snapshot", move: "Move", restore: "Restore", crash: "Crash" };

    function markerWord(marker) {
      if (marker.kind === "power") return String(marker.label || "Power").split(" ")[0];
      return MARKER_WORDS[marker.kind] || String(marker.label || "").split(" ")[0];
    }

    function drawMarkers(u, color, text, font) {
      if (!state.markers.length) return;
      var ctx = u.ctx;
      var ratio = window.devicePixelRatio || 1;
      ctx.save();
      ctx.beginPath();
      ctx.rect(u.bbox.left, u.bbox.top, u.bbox.width, u.bbox.height);
      ctx.clip();
      ctx.strokeStyle = color;
      ctx.lineWidth = Math.max(1, Math.round(ratio));
      ctx.setLineDash([4 * ratio, 4 * ratio]);
      state.markers.forEach(function (marker) {
        if (marker.ts < u.scales.x.min || marker.ts > u.scales.x.max) return;
        var x = Math.round(u.valToPos(marker.ts, "x", true));
        ctx.beginPath();
        ctx.moveTo(x, u.bbox.top);
        ctx.lineTo(x, u.bbox.top + u.bbox.height);
        ctx.stroke();
      });
      ctx.setLineDash([]);
      ctx.fillStyle = text;
      ctx.font = font.replace(/^(\d+)px/, function (all, size) { return Math.round(Number(size) * ratio) + "px"; });
      ctx.textBaseline = "top";
      var lastRight = -Infinity;
      state.markers
        .filter(function (marker) { return marker.ts >= u.scales.x.min && marker.ts <= u.scales.x.max; })
        .map(function (marker) { return { x: Math.round(u.valToPos(marker.ts, "x", true)), word: markerWord(marker) }; })
        .sort(function (a, b) { return a.x - b.x; })
        .forEach(function (entry) {
          var labelWidth = ctx.measureText(entry.word).width;
          var left = entry.x + 4 * ratio;
          if (left + labelWidth > u.bbox.left + u.bbox.width) left = entry.x - 4 * ratio - labelWidth;
          if (left < lastRight + 6 * ratio || left < u.bbox.left) return;
          ctx.fillText(entry.word, left, u.bbox.top + 2 * ratio);
          lastRight = left + labelWidth;
        });
      ctx.restore();
    }

    function seriesMin() {
      var min;
      if (!state.data) return min;
      for (var s = 1; s < state.data.length; s++) {
        var column = state.data[s];
        for (var i = 0; i < column.length; i++) {
          if (typeof column[i] === "number" && (min === undefined || column[i] < min)) min = column[i];
        }
      }
      return min;
    }

    function seriesMax() {
      var max = 0;
      if (!state.data) return max;
      for (var s = 1; s < state.data.length; s++) {
        var column = state.data[s];
        for (var i = 0; i < column.length; i++) {
          if (typeof column[i] === "number" && column[i] > max) max = column[i];
        }
      }
      return max;
    }

    function plotOptions() {
      var colors = theme();
      var axis = {
        stroke: colors.muted,
        font: colors.font,
        ticks: { show: false },
        gap: 6
      };
      return {
        width: width(),
        height: height(),
        padding: [markersUrl ? 20 : 8, 8, 0, 0],
        legend: { show: false },
        cursor: {
          drag: { x: !!options.onSelect, y: false, setScale: false },
          points: { size: 6 }
        },
        hooks: {
          setCursor: [function (u) {
            state.cursor = u.cursor.idx === null || u.cursor.idx === undefined ? null : u.cursor.idx;
            paintLegend();
            paintSummary();
            if (markersUrl) paintMarker(u);
          }],
          draw: [function (u) { drawMarkers(u, colors.muted, colors.body, colors.font); }],
          setSelect: [function (u) {
            if (!options.onSelect) return;
            var left = u.select.left;
            var span = u.select.width;
            u.setSelect({ left: 0, top: 0, width: 0, height: 0 }, false);
            if (span < SELECT_MIN_PX) return;
            options.onSelect(u.posToVal(left, "x"), u.posToVal(left + span, "x"));
          }]
        },
        scales: {
          x: {
            time: true,
            range: function (u, min, max) {
              if (state.fixed) return [state.fixed[0], state.fixed[1]];
              if (!state.spanSeconds) return [min, max];
              var end = Math.max(Date.now() / 1000, max);
              return [end - state.spanSeconds, end];
            }
          },
          y: {
            range: function () {
              state.scale = unit.scale(seriesMax(), seriesMin());
              return [state.scale.bottom || 0, state.scale.top];
            }
          }
        },
        axes: [
          Object.assign({}, axis, {
            space: 90,
            grid: { show: false },
            values: timeLabels
          }),
          Object.assign({}, axis, {
            grid: { stroke: colors.grid, width: 1 },
            splits: function () {
              var out = [];
              for (var value = state.scale.bottom || 0; value <= state.scale.top + 1e-9; value += state.scale.step) out.push(value);
              return out;
            },
            values: function (u, ticks) { return ticks.map(unit.tick); },
            size: function (u, values) {
              if (!values) return AXIS_SIZE;
              return Math.max(AXIS_SIZE, Math.ceil(measure(colors.font, values)) + 16);
            }
          })
        ],
        series: [{}].concat(series.map(function (entry, index) {
          var color = colors.series[(index + offset) % colors.series.length];
          return {
            label: entry.label || "",
            stroke: color,
            width: 1.5,
            spanGaps: false,
            points: { show: !!options.showPoints, size: 5 }
          };
        }))
      };
    }

    function draw() {
      destroy();
      el.textContent = "";
      paintLegend();
      paintStats();
      paintSummary();
      paintTotals();
      if (!state.data || state.data[0].length === 0) {
        message(el, "No data in this range.");
        return;
      }
      state.plot = new uPlot(plotOptions(), state.data, el);
      if (options.onReset) state.plot.over.addEventListener("dblclick", options.onReset);
      if (markersUrl) {
        var plot = state.plot;
        plot.over.addEventListener("click", function () {
          var marker = nearMarker(plot);
          if (marker && typeof marker.href === "string" && /^\/(?!\/)/.test(marker.href)) window.location.assign(marker.href);
        });
      }
    }

    function fetchSeries(entry) {
      if (Array.isArray(entry.points)) return Promise.resolve(entry);
      return fetch(entry.url, { credentials: "same-origin", headers: { Accept: "application/json" } })
        .then(function (response) {
          if (response.ok) return response.json();
          return response.json()
            .catch(function () { return {}; })
            .then(function (body) { throw new ChartError(body.error ? sentence(body.error) : "Couldn't load this chart."); });
        })
        .then(function (body) { return { points: body.points || [], step: body.step || 60 }; });
    }

    var requested = 0;

    function update() {
      var ticket = ++requested;
      return Promise.all([Promise.all(series.map(fetchSeries)), fetchMarkers()])
        .then(function (result) {
          if (ticket !== requested) return;
          var all = result[0];
          state.markers = result[1];
          state.step = all.reduce(function (step, entry) { return Math.max(step, entry.step); }, 1);
          state.data = align(all.map(function (entry) { return withGaps(entry.points, state.step); }));
          state.cursor = null;
          draw();
        })
        .catch(function (error) {
          if (ticket !== requested) return;
          destroy();
          state.data = null;
          message(el, error instanceof ChartError ? error.message : "Couldn't load this chart.");
        });
    }

    function append(ts, values) {
      if (!state.data) state.data = [[]].concat(series.map(function () { return []; }));
      var xs = state.data[0];
      var last = xs.length ? xs[xs.length - 1] : null;
      if (last !== null && ts <= last) return;
      if (last !== null && ts - last > state.step * GAP_STEPS) {
        xs.push(last + state.step);
        series.forEach(function (entry, index) { state.data[index + 1].push(null); });
      }
      xs.push(ts);
      series.forEach(function (entry, index) {
        var value = values[index];
        state.data[index + 1].push(typeof value === "number" && isFinite(value) ? Math.max(value, 0) : null);
      });
      if (state.windowSeconds) {
        var cutoff = ts - state.windowSeconds;
        while (xs.length > 1 && xs[0] < cutoff) {
          state.data.forEach(function (column) { column.shift(); });
        }
      }
      if (state.plot) {
        state.plot.setData(state.data);
        paintLegend();
        paintStats();
        paintSummary();
        paintTotals();
      } else {
        draw();
      }
    }

    function setPeriod(period) {
      var view = periodView(period);
      series.forEach(function (entry) {
        var url = new URL(entry.url, window.location.href);
        writePeriod(url.searchParams, period);
        entry.url = url.pathname + url.search;
      });
      state.windowSeconds = view.windowSeconds;
      state.spanSeconds = view.spanSeconds;
      state.fixed = view.fixed;
      state.data = null;
      state.cursor = null;
      return update();
    }

    function csvCell(value) {
      var text = String(value);
      if (/^[=+@-]/.test(text)) text = "'" + text;
      return /[",\n\r]/.test(text) ? '"' + text.replace(/"/g, '""') + '"' : text;
    }

    function exportCsv() {
      if (!state.data || state.data[0].length === 0) return null;
      var unitName = options.unit || "number";
      var header = ["time_utc", "unix"].concat(series.map(function (entry) { return (entry.label || "value") + " (" + unitName + ")"; }));
      var rows = [header.map(csvCell).join(",")];
      state.data[0].forEach(function (ts, row) {
        var values = series.map(function (entry, index) {
          var value = state.data[index + 1][row];
          return typeof value === "number" && isFinite(value) ? String(value) : "";
        });
        if (values.every(function (value) { return value === ""; })) return;
        rows.push([new Date(ts * 1000).toISOString(), String(ts)].concat(values).join(","));
      });
      return rows.join("\r\n") + "\r\n";
    }

    function table() {
      if (!state.data || state.data[0].length === 0) return null;
      return {
        title: options.title || "",
        unit: options.unit || "number",
        labels: series.map(function (entry) { return entry.label || "value"; }),
        xs: state.data[0],
        columns: state.data.slice(1)
      };
    }

    var handle = {
      update: update,
      exportCsv: exportCsv,
      table: table,
      append: append,
      redraw: draw,
      destroy: destroy,
      setPeriod: setPeriod,
      refreshMarkers: refreshMarkers,
      title: options.title || "",
      live: function () { return !!state.windowSeconds; },
      fixed: function () { return !!state.fixed; },
      el: el
    };
    registry.push(handle);
    observeResize(el, function () {
      if (state.plot) state.plot.setSize({ width: width(), height: height() });
    });
    update();
    return handle;
  }

  var REFRESH_MS = 60000;

  function readPeriod(root) {
    var range = root.getAttribute("data-range") || DEFAULT_RANGE;
    var from = Number(root.getAttribute("data-from"));
    var to = Number(root.getAttribute("data-to"));
    if (range === "custom" && from > 0 && to > from) return { range: "custom", from: from, to: to };
    return { range: PRESETS.hasOwnProperty(range) ? range : DEFAULT_RANGE };
  }

  function pad(value) {
    return value < 10 ? "0" + value : String(value);
  }

  function toLocalInput(seconds) {
    var date = new Date(seconds * 1000);
    return date.getFullYear() + "-" + pad(date.getMonth() + 1) + "-" + pad(date.getDate()) + "T" + pad(date.getHours()) + ":" + pad(date.getMinutes());
  }

  function fromLocalInput(value) {
    if (!value) return null;
    var time = new Date(value).getTime();
    return isFinite(time) ? Math.floor(time / 1000) : null;
  }

  function nowSeconds() {
    return Math.floor(Date.now() / 1000);
  }

  function checkCustom(from, to) {
    var now = nowSeconds();
    if (from === null || to === null) return "Pick a start and an end.";
    if (to <= from) return "The end has to be after the start.";
    if (from >= now) return "The start can't be in the future.";
    to = Math.min(to, now);
    if (to - from < MIN_SPAN) return "A custom range has to cover at least a minute.";
    if (to - from > MAX_SPAN) return "A custom range can cover at most 90 days.";
    if (from < now - MAX_SPAN) return "History only goes back 90 days.";
    return null;
  }

  function stampNow() {
    return new Date().toISOString().slice(0, 16).replace(/[-:]/g, "").replace("T", "-");
  }

  function fileSlug(parts) {
    return parts.filter(Boolean).join("-").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "");
  }

  function downloadCsv(name, csv) {
    var link = document.createElement("a");
    link.href = URL.createObjectURL(new Blob([csv], { type: "text/csv;charset=utf-8" }));
    link.download = name + ".csv";
    document.body.appendChild(link);
    link.click();
    link.remove();
    setTimeout(function () { URL.revokeObjectURL(link.href); }, 1000);
  }

  function combinedCsv(tables) {
    var header = ["time_utc", "unix"];
    var lookups = [];
    var seen = {};
    tables.forEach(function (table) {
      table.labels.forEach(function (label, index) {
        header.push(table.title + (table.labels.length > 1 ? " - " + label : "") + " (" + table.unit + ")");
        var lookup = {};
        table.xs.forEach(function (ts, row) { lookup[ts] = table.columns[index][row]; });
        lookups.push(lookup);
      });
      table.xs.forEach(function (ts) { seen[ts] = true; });
    });
    var rows = [header.map(csvText).join(",")];
    Object.keys(seen).map(Number).sort(function (a, b) { return a - b; }).forEach(function (ts) {
      var values = lookups.map(function (lookup) {
        var value = lookup[ts];
        return typeof value === "number" && isFinite(value) ? String(value) : "";
      });
      if (values.every(function (value) { return value === ""; })) return;
      rows.push([new Date(ts * 1000).toISOString(), String(ts)].concat(values.map(csvText)).join(","));
    });
    return rows.join("\r\n") + "\r\n";
  }

  function csvText(value) {
    var text = String(value);
    if (/^[=+@-]/.test(text)) text = "'" + text;
    return /[",\n\r]/.test(text) ? '"' + text.replace(/"/g, '""') + '"' : text;
  }

  function panel(root, options) {
    var period = readPeriod(root);
    var zoomBase = null;
    var pendingCustom = false;
    var handles = [];
    var form = document.querySelector("[data-chart-period-form]");
    var rangeButtons = form ? Array.prototype.slice.call(form.querySelectorAll("[data-chart-range]")) : [];
    var moreButton = form ? form.querySelector("[data-chart-more]") : null;
    var applyButton = form ? form.querySelector("[data-chart-apply]") : null;
    var fromInput = form ? form.querySelector("[data-chart-from]") : null;
    var toInput = form ? form.querySelector("[data-chart-to]") : null;
    var customPart = form ? form.querySelector("[data-chart-custom]") : null;
    var resetWrap = form ? form.querySelector("[data-chart-reset-wrap]") : null;
    var resetButton = form ? form.querySelector("[data-chart-reset]") : null;
    var errorEl = document.querySelector("[data-chart-period-error]");
    var subject = root.getAttribute("data-vm") || (root.getAttribute("data-host-id") ? "host-" + root.getAttribute("data-host-id") : "");

    function showError(text) {
      if (!errorEl) return;
      errorEl.textContent = text || "";
      errorEl.classList.toggle("d-none", !text);
    }

    function earliest() {
      return nowSeconds() - MAX_SPAN + 60;
    }

    function showCustom(visible) {
      if (customPart) customPart.classList.toggle("d-none", !visible);
      if (!visible || !fromInput || !toInput) return;
      var low = toLocalInput(earliest());
      var high = toLocalInput(nowSeconds() + 60);
      fromInput.min = low;
      toInput.min = low;
      fromInput.max = high;
      toInput.max = high;
    }

    function fillInputs(current) {
      if (!fromInput || !toInput) return;
      var now = nowSeconds();
      var from = current.range === "custom" ? current.from : now - PRESETS[current.range];
      var to = current.range === "custom" ? current.to : now;
      fromInput.value = toLocalInput(Math.max(from, earliest()));
      toInput.value = toLocalInput(Math.min(to, now));
    }

    function markRange(current) {
      var moreItem = null;
      rangeButtons.forEach(function (button) {
        var on = button.getAttribute("data-chart-range") === current;
        button.classList.toggle("active", on);
        if (button.hasAttribute("aria-pressed")) button.setAttribute("aria-pressed", String(on));
        if (button.classList.contains("dropdown-item")) {
          if (on) {
            button.setAttribute("aria-current", "true");
            moreItem = button;
          } else {
            button.removeAttribute("aria-current");
          }
        }
      });
      if (moreButton) {
        moreButton.classList.toggle("active", !!moreItem);
        moreButton.textContent = moreItem ? moreItem.textContent : "More";
      }
    }

    function syncControls() {
      var custom = period.range === "custom" || pendingCustom;
      markRange(pendingCustom ? "custom" : period.range);
      showCustom(custom);
      if (period.range === "custom") fillInputs(period);
      if (resetWrap) resetWrap.classList.toggle("d-none", !zoomBase);
    }

    function writeUrl() {
      var url = new URL(window.location.href);
      writePeriod(url.searchParams, period);
      window.history.replaceState(null, "", url.pathname + url.search + url.hash);
    }

    function apply(next) {
      period = next;
      pendingCustom = false;
      root.setAttribute("data-range", next.range);
      if (next.range === "custom") {
        root.setAttribute("data-from", String(next.from));
        root.setAttribute("data-to", String(next.to));
      } else {
        root.removeAttribute("data-from");
        root.removeAttribute("data-to");
      }
      showError("");
      syncControls();
      writeUrl();
      root.dispatchEvent(new CustomEvent("chart-period", { detail: next }));
      handles.forEach(function (handle) { handle.setPeriod(next); });
    }

    function zoom(from, to) {
      from = Math.floor(from);
      to = Math.ceil(to);
      if (to - from < MIN_SPAN) {
        from = Math.floor((from + to) / 2 - MIN_SPAN / 2);
        to = from + MIN_SPAN;
      }
      if (!zoomBase) zoomBase = period;
      apply({ range: "custom", from: from, to: to });
    }

    function resetZoom() {
      if (!zoomBase) return;
      var base = zoomBase;
      zoomBase = null;
      apply(base);
    }

    function applyCustom() {
      var now = nowSeconds();
      var from = fromLocalInput(fromInput ? fromInput.value : "");
      var to = fromLocalInput(toInput ? toInput.value : "");
      if (from !== null && from < now - MAX_SPAN && from >= now - MAX_SPAN - 3600) from = earliest();
      var problem = checkCustom(from, to);
      if (problem) {
        showError(problem);
        return;
      }
      zoomBase = null;
      apply({ range: "custom", from: from, to: Math.min(to, now) });
    }

    var view = periodView(period);
    root.querySelectorAll("[data-chart]").forEach(function (el) {
      var series = [];
      try {
        series = JSON.parse(el.getAttribute("data-series") || "[]");
      } catch (error) {
        series = [];
      }
      var handle = timeseries(el, {
        series: series,
        title: el.getAttribute("data-chart-title") || "",
        unit: el.getAttribute("data-unit"),
        legend: el.parentElement.querySelector("[data-chart-legend]"),
        stats: el.parentElement.querySelector("[data-chart-stats]"),
        summary: el.parentElement.querySelector("[data-chart-summary]"),
        totals: el.parentElement.querySelector("[data-chart-totals]"),
        capacity: el.getAttribute("data-capacity"),
        capacityUnit: el.getAttribute("data-capacity-unit"),
        markersUrl: el.getAttribute("data-markers-url"),
        seriesOffset: Number(el.getAttribute("data-series-offset")) || 0,
        statsAverageOnly: el.hasAttribute("data-stats-average"),
        height: Number(el.getAttribute("data-height")) || options.height || 190,
        windowSeconds: view.windowSeconds,
        spanSeconds: view.spanSeconds,
        fixed: view.fixed,
        onSelect: zoom,
        onReset: resetZoom
      });
      handles.push(handle);
      if (options.topic) {
        live(handle, options.topic, function (stats) {
          if (!handle.live()) return null;
          if (options.accept && !options.accept(stats)) return null;
          return series.map(function (entry) {
            var read = typeof options.read === "function" ? options.read(entry.metric) : options.read[entry.metric];
            return read ? read(stats) : null;
          });
        });
      }
    });

    function exportTables(list, name) {
      var tables = list.map(function (handle) { return handle.table(); }).filter(Boolean);
      if (!tables.length) return;
      downloadCsv(fileSlug([subject, name, stampNow()]), combinedCsv(tables));
    }

    if (form) {
      Array.prototype.forEach.call(form.querySelectorAll("[data-chart-export]"), function (item) {
        item.addEventListener("click", function () {
          var title = item.getAttribute("data-chart-export");
          var handle = handles.filter(function (candidate) { return candidate.title === title; })[0];
          if (!handle) return;
          var csv = handle.exportCsv();
          if (csv !== null) downloadCsv(fileSlug([subject, title, stampNow()]), csv);
        });
      });
      Array.prototype.forEach.call(form.querySelectorAll("[data-chart-export-all]"), function (item) {
        item.addEventListener("click", function () { exportTables(handles, "all charts"); });
      });
      Array.prototype.forEach.call(form.querySelectorAll("[data-chart-export-detail]"), function (item) {
        item.addEventListener("click", function () {
          exportTables(handles.filter(function (handle) { return handle.el.hasAttribute("data-chart-detail"); }), "temperature sensors");
        });
      });
    }

    setInterval(function () {
      handles.forEach(function (handle) {
        if (!handle.live() && !handle.fixed()) handle.update();
        else if (handle.live()) handle.refreshMarkers();
      });
    }, REFRESH_MS);

    if (window.Hotdish && typeof window.Hotdish.onReconnect === "function") {
      window.Hotdish.onReconnect(function () { handles.forEach(function (handle) { handle.update(); }); });
    }

    if (form && rangeButtons.length) {
      syncControls();
      form.addEventListener("submit", function (event) {
        event.preventDefault();
        var submitter = event.submitter || null;
        var typing = document.activeElement && customPart && customPart.contains(document.activeElement);
        if (submitter === applyButton || typing) {
          applyCustom();
          return;
        }
        var key = submitter ? submitter.getAttribute("data-chart-range") : null;
        if (!key) return;
        if (key === "custom") {
          pendingCustom = true;
          syncControls();
          fillInputs(period);
          if (fromInput) fromInput.focus();
          return;
        }
        zoomBase = null;
        apply({ range: key });
      });
    }
    if (resetButton) resetButton.addEventListener("click", resetZoom);
    root.addEventListener("chart-zoom", function (e) { e.detail ? zoom(e.detail.from, e.detail.to) : resetZoom(); });
    return handles;
  }

  function bars(el, rows, options) {
    options = options || {};
    var height = options.height || 220;
    var unit = unitFor("bytes");
    var legend = options.legend || null;
    var state = { plot: null, scale: unit.scale(0) };
    var data = [
      rows.map(function (row) { return row[0]; }),
      rows.map(function (row) { return row[1]; }),
      rows.map(function (row) { return row[2]; })
    ];

    function width() {
      return Math.max(el.clientWidth, 120);
    }

    function maxValue() {
      var max = 0;
      [data[1], data[2]].forEach(function (column) {
        column.forEach(function (value) { if (typeof value === "number" && value > max) max = value; });
      });
      return max;
    }

    function legendParts() {
      if (!legend) return null;
      return {
        label: legend.querySelector("[data-bandwidth-label]"),
        values: Array.prototype.slice.call(legend.querySelectorAll("[data-bandwidth-value]")),
        swatches: Array.prototype.slice.call(legend.querySelectorAll("[data-swatch]"))
      };
    }

    function showDay(idx) {
      var parts = legendParts();
      if (!parts) return;
      var hovering = idx !== null && idx !== undefined && data[1][idx] !== null && data[1][idx] !== undefined;
      if (parts.label) {
        parts.label.textContent = hovering ? parts.label.getAttribute("data-day-prefix") + " " + data[0][idx] : parts.label.getAttribute("data-total-label");
      }
      parts.values.forEach(function (cell) {
        var column = Number(cell.getAttribute("data-bandwidth-value"));
        cell.textContent = hovering ? unit.format(data[column][idx] || 0) : cell.getAttribute("data-total");
      });
    }

    function draw() {
      if (state.plot) {
        state.plot.destroy();
        state.plot = null;
      }
      el.textContent = "";
      if (data[0].length === 0) {
        message(el, "No traffic recorded.");
        return;
      }
      var colors = theme();
      var parts = legendParts();
      if (parts) {
        parts.swatches.forEach(function (swatch) {
          swatch.style.backgroundColor = colors.series[Number(swatch.getAttribute("data-swatch")) % colors.series.length];
        });
      }
      var axis = { stroke: colors.muted, font: colors.font, ticks: { show: false }, gap: 6 };
      var barPaths = uPlot.paths.bars;
      state.plot = new uPlot({
        width: width(),
        height: height,
        padding: [8, 8, 0, 0],
        legend: { show: false },
        cursor: { drag: { x: false, y: false, setScale: false }, points: { show: false } },
        select: { show: false },
        hooks: { setCursor: [function (u) { showDay(u.cursor.idx); }] },
        scales: {
          x: { time: false, range: function () { return [data[0][0] - 0.5, data[0][data[0].length - 1] + 0.5]; } },
          y: {
            range: function () {
              state.scale = unit.scale(maxValue());
              return [0, state.scale.top];
            }
          }
        },
        axes: [
          Object.assign({}, axis, {
            grid: { show: false },
            space: 28,
            incrs: [1, 2, 5, 7, 10, 15],
            values: function (u, ticks) { return ticks.map(function (tick) { return String(tick); }); }
          }),
          Object.assign({}, axis, {
            grid: { stroke: colors.grid, width: 1 },
            splits: function () {
              var out = [];
              for (var value = 0; value <= state.scale.top + 1e-9; value += state.scale.step) out.push(value);
              return out;
            },
            values: function (u, ticks) { return ticks.map(unit.tick); },
            size: function (u, values) {
              if (!values) return AXIS_SIZE;
              return Math.max(AXIS_SIZE, Math.ceil(measure(colors.font, values)) + 16);
            }
          })
        ],
        series: [
          {},
          { label: "In", stroke: colors.series[0], fill: withAlpha(colors.series[0], 0.85), width: 0, paths: barPaths({ size: [0.4, 24], align: -1 }), points: { show: false } },
          { label: "Out", stroke: colors.series[1], fill: withAlpha(colors.series[1], 0.85), width: 0, paths: barPaths({ size: [0.4, 24], align: 1 }), points: { show: false } }
        ]
      }, data, el);
    }

    var handle = { update: function () {}, redraw: draw, destroy: function () { if (state.plot) state.plot.destroy(); }, el: el };
    registry.push(handle);
    observeResize(el, function () {
      if (state.plot) state.plot.setSize({ width: width(), height: height });
    });
    draw();
    return handle;
  }

  function sparkline(el, points, options) {
    options = options || {};
    var height = options.height || 40;
    var state = { values: (points || []).map(function (point) { return Array.isArray(point) ? point[1] : point; }), plot: null };

    function data() {
      return [state.values.map(function (value, index) { return index; }), state.values];
    }

    function width() {
      return Math.max(el.clientWidth, 40);
    }

    function draw() {
      if (state.plot) {
        state.plot.destroy();
        state.plot = null;
      }
      el.textContent = "";
      if (state.values.length < 2) return;
      var color = theme().series[0];
      state.plot = new uPlot({
        width: width(),
        height: height,
        pxAlign: false,
        cursor: { show: false },
        select: { show: false },
        legend: { show: false },
        padding: [2, 0, 2, 0],
        scales: {
          x: { time: false },
          y: { range: function (u, min, max) { return options.unit === "percent" ? [0, Math.max(100, max)] : [0, max > 0 ? max * 1.1 : 1]; } }
        },
        axes: [{ show: false }, { show: false }],
        series: [{}, { stroke: color, fill: withAlpha(color, 0.12), width: 1.5, points: { show: false } }]
      }, data(), el);
    }

    function setPoints(next) {
      state.values = (next || []).map(function (point) { return Array.isArray(point) ? point[1] : point; });
      draw();
    }

    function appendValue(value) {
      state.values.push(value);
      if (options.max && state.values.length > options.max) state.values.shift();
      if (state.plot) {
        state.plot.setData(data());
      } else {
        draw();
      }
    }

    var handle = { update: setPoints, append: appendValue, redraw: draw, destroy: function () { if (state.plot) state.plot.destroy(); }, el: el };
    registry.push(handle);
    observeResize(el, function () {
      if (state.plot) state.plot.setSize({ width: width(), height: height });
    });
    draw();
    return handle;
  }

  function live(handle, topic, pick) {
    if (!window.Hotdish || typeof window.Hotdish.subscribe !== "function") return function () {};
    var listener = function (event) {
      var data = event;
      if (event && event.type !== undefined && event.data !== undefined) {
        if (event.type !== "stats") return;
        data = event.data;
      }
      if (!data) return;
      var values = pick(data);
      if (values) handle.append(data.ts || Math.floor(Date.now() / 1000), values);
    };
    window.Hotdish.subscribe(topic, listener);
    return function () {
      if (typeof window.Hotdish.unsubscribe === "function") window.Hotdish.unsubscribe(topic, listener);
    };
  }

  function refreshAll() {
    registry = registry.filter(function (handle) { return document.body.contains(handle.el); });
    registry.forEach(function (handle) { handle.redraw(); });
  }

  new MutationObserver(refreshAll).observe(document.documentElement, { attributes: true, attributeFilter: ["data-bs-theme"] });

  window.HotdishCharts = {
    timeseries: timeseries,
    panel: panel,
    bars: bars,
    sparkline: sparkline,
    live: live,
    align: align,
    theme: theme,
    timeLabels: timeLabels,
    formatBytes: formatBytes,
    unit: unitFor
  };
}());
