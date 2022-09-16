(function () {
  "use strict";

  var CSS_ID = "hotdish-uplot-css";
  var CSS_HREF = "/assets/vendor/uplot/uPlot.min.css";
  var DEFAULT_HEIGHT = 180;
  var registry = [];

  function ensureCss() {
    if (document.getElementById(CSS_ID)) return;
    var link = document.createElement("link");
    link.id = CSS_ID;
    link.rel = "stylesheet";
    link.href = CSS_HREF;
    document.head.appendChild(link);
  }

  function cssVar(name, fallback) {
    var value = getComputedStyle(document.documentElement).getPropertyValue(name).trim();
    return value || fallback;
  }

  function theme() {
    return {
      body: cssVar("--bs-body-color", "#212529"),
      muted: cssVar("--bs-secondary-color", "#6c757d"),
      grid: cssVar("--bs-border-color", "#dee2e6"),
      series: [
        cssVar("--bs-primary", "#0d6efd"),
        cssVar("--bs-success", "#198754"),
        cssVar("--bs-warning", "#ffc107"),
        cssVar("--bs-info", "#0dcaf0")
      ]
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

  var UNITS = {
    percent: {
      format: function (value) { return round(value, 1) + "%"; },
      range: function (min, max) { return [0, Math.max(100, max)]; }
    },
    bytes_per_second: {
      format: function (value) { return formatBytes(value) + "/s"; },
      range: function (min, max) { return [0, max > 0 ? max * 1.1 : 1]; }
    },
    number: {
      format: function (value) { return String(round(value, 2)); },
      range: function (min, max) { return [0, max > 0 ? max * 1.1 : 1]; }
    }
  };

  var ALIASES = { "%": "percent", "bytes/s": "bytes_per_second", "bps": "bytes_per_second", "": "number" };

  function unitFor(name) {
    var key = ALIASES.hasOwnProperty(name || "") ? ALIASES[name || ""] : name;
    return UNITS[key] || UNITS.number;
  }

  function sparkSeries(points) {
    var xs = [];
    var ys = [];
    points.forEach(function (point, index) {
      if (Array.isArray(point)) {
        xs.push(point[0]);
        ys.push(point[1]);
      } else {
        xs.push(index);
        ys.push(point);
      }
    });
    return [xs, ys];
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
      return xs.map(function (x) { return lookup.hasOwnProperty(x) ? lookup[x] : null; });
    });
    return [xs].concat(columns);
  }

  function message(el, text) {
    el.textContent = "";
    var note = document.createElement("p");
    note.className = "text-body-secondary small mb-0";
    note.textContent = text;
    el.appendChild(note);
  }

  function observeResize(el, callback) {
    if (typeof ResizeObserver === "undefined") return;
    var frame = null;
    new ResizeObserver(function () {
      if (frame) cancelAnimationFrame(frame);
      frame = requestAnimationFrame(callback);
    }).observe(el);
  }

  function timeseries(el, options) {
    ensureCss();
    var series = options.series || [{ url: options.url, label: options.label || "" }];
    var unit = unitFor(options.unit);
    var height = options.height || DEFAULT_HEIGHT;
    var state = { data: null, plot: null, windowSeconds: options.windowSeconds || null };

    function destroy() {
      if (state.plot) {
        state.plot.destroy();
        state.plot = null;
      }
    }

    function plotOptions() {
      var colors = theme();
      var axis = {
        stroke: colors.muted,
        grid: { stroke: colors.grid, width: 1 },
        ticks: { stroke: colors.grid, width: 1 }
      };
      return {
        width: Math.max(el.clientWidth, 200),
        height: height,
        cursor: { drag: { x: false, y: false } },
        legend: { show: series.length > 1 || !!options.label },
        scales: { x: { time: true }, y: { range: function (u, min, max) { return unit.range(min, max); } } },
        axes: [
          axis,
          Object.assign({}, axis, {
            size: 70,
            values: function (u, ticks) { return ticks.map(unit.format); }
          })
        ],
        series: [{}].concat(series.map(function (entry, index) {
          return {
            label: entry.label || "",
            stroke: colors.series[index % colors.series.length],
            width: 1.5,
            points: { show: false },
            value: function (u, value) { return value === null || value === undefined ? "-" : unit.format(value); }
          };
        }))
      };
    }

    function draw() {
      destroy();
      el.textContent = "";
      if (!state.data || state.data[0].length === 0) {
        message(el, "No data in this range.");
        return;
      }
      state.plot = new uPlot(plotOptions(), state.data, el);
    }

    function fetchPoints(entry) {
      return fetch(entry.url, { credentials: "same-origin", headers: { Accept: "application/json" } })
        .then(function (response) {
          if (!response.ok) throw new Error("request failed with " + response.status);
          return response.json();
        })
        .then(function (body) { return body.points || []; });
    }

    function update() {
      return Promise.all(series.map(fetchPoints))
        .then(function (all) {
          state.data = align(all);
          draw();
        })
        .catch(function () { message(el, "Couldn't load this chart."); });
    }

    function append(ts, values) {
      if (!state.data) state.data = [[]].concat(series.map(function () { return []; }));
      var xs = state.data[0];
      if (xs.length && ts <= xs[xs.length - 1]) return;
      xs.push(ts);
      series.forEach(function (entry, index) {
        var value = values[index];
        state.data[index + 1].push(value === undefined ? null : value);
      });
      if (state.windowSeconds) {
        var cutoff = ts - state.windowSeconds;
        while (xs.length > 1 && xs[0] < cutoff) {
          state.data.forEach(function (column) { column.shift(); });
        }
      }
      if (state.plot) {
        state.plot.setData(state.data);
      } else {
        draw();
      }
    }

    var handle = { update: update, append: append, redraw: draw, destroy: destroy, el: el };
    registry.push(handle);
    observeResize(el, function () {
      if (state.plot) state.plot.setSize({ width: Math.max(el.clientWidth, 200), height: height });
    });
    update();
    return handle;
  }

  function sparkline(el, points, options) {
    ensureCss();
    options = options || {};
    var height = options.height || 32;
    var state = { data: sparkSeries(points || []), plot: null };

    function draw() {
      if (state.plot) {
        state.plot.destroy();
        state.plot = null;
      }
      el.textContent = "";
      if (state.data[0].length < 2) return;
      state.plot = new uPlot({
        width: Math.max(el.clientWidth, 60),
        height: height,
        pxAlign: false,
        cursor: { show: false },
        select: { show: false },
        legend: { show: false },
        padding: [2, 0, 2, 0],
        scales: { x: { time: false } },
        axes: [{ show: false }, { show: false }],
        series: [{}, { stroke: theme().series[0], width: 1.5, points: { show: false } }]
      }, state.data, el);
    }

    function setPoints(next) {
      state.data = sparkSeries(next || []);
      draw();
    }

    function appendValue(value) {
      var xs = state.data[0];
      xs.push(xs.length ? xs[xs.length - 1] + 1 : 0);
      state.data[1].push(value);
      if (options.max && xs.length > options.max) {
        xs.shift();
        state.data[1].shift();
      }
      draw();
    }

    var handle = { update: setPoints, append: appendValue, redraw: draw, destroy: function () { if (state.plot) state.plot.destroy(); }, el: el };
    registry.push(handle);
    observeResize(el, function () {
      if (state.plot) state.plot.setSize({ width: Math.max(el.clientWidth, 60), height: height });
    });
    draw();
    return handle;
  }

  function live(handle, topic, pick) {
    if (!window.Hotdish || typeof window.Hotdish.subscribe !== "function") return function () {};
    var listener = function (event) {
      var data = event && event.data !== undefined && event.type !== undefined ? event.data : event;
      var values = pick(data);
      if (values) handle.append(Math.floor(Date.now() / 1000), values);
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
    sparkline: sparkline,
    live: live,
    formatBytes: formatBytes,
    unit: unitFor
  };
}());
