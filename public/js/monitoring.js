(function () {
  "use strict";

  function bandwidthPage() {
    if (!window.HotdishCharts || typeof window.uPlot === "undefined") return;
    document.querySelectorAll("[data-bandwidth-chart]").forEach(function (el) {
      var rows = [];
      try {
        rows = JSON.parse(el.getAttribute("data-days") || "[]");
      } catch (error) {
        rows = [];
      }
      window.HotdishCharts.bars(el, rows, { legend: el.parentElement.querySelector("[data-bandwidth-legend]") });
    });
  }

  function healthPage() {
    var current = document.querySelector("[data-health-current]");
    if (!current) return;
    var pending = false;
    var error = document.querySelector("[data-health-error]");
    function refresh() {
      if (document.hidden || pending) return;
      pending = true;
      fetch(current.dataset.healthCurrent, { credentials: "same-origin", redirect: "error", cache: "no-store" })
        .then(function (response) {
          if (!response.ok) throw new Error("Health check unavailable");
          var due = response.headers.get("X-Health-Next");
          document.querySelector("[data-health-next]").textContent = due ? "Next check " + due : "";
          var last = response.headers.get("X-Health-Last") || "";
          document.querySelector("[data-health-new]").hidden = !last || last === current.dataset.healthLast;
          return response.text();
        })
        .then(function (html) {
          current.innerHTML = html;
          error.hidden = true;
        })
        .catch(function () { error.hidden = false; })
        .finally(function () { pending = false; });
    }
    document.addEventListener("visibilitychange", refresh);
    setInterval(refresh, 30000);

    var chart = document.querySelector("[data-health-trend]");
    if (!chart || !window.HotdishCharts || !window.uPlot) return;
    var points = JSON.parse(chart.dataset.healthTrend);
    var step = Number(chart.dataset.step) || 3600;
    window.HotdishCharts.timeseries(chart, {
      unit: "percent", height: 225, showPoints: points.length <= 180,
      legend: document.querySelector("[data-health-legend]"),
      fixed: [Number(chart.dataset.from), Number(chart.dataset.to)],
      series: ["RAM used", "Fullest disk"].map(function (label, index) {
        return { label: label, step: step, points: points.map(function (row) { return [row[0], row[index + 1]]; }) };
      })
    });
  }

  healthPage();
  bandwidthPage();

  var page = document.querySelector("[data-monitoring]");
  if (!page) return;
  var kind = page.getAttribute("data-monitoring");

  function sum(items, field) {
    return items.reduce(function (total, item) { return total + (item[field] || 0); }, 0);
  }

  function networkRows(stats) {
    return (stats.network || []).filter(function (row) { return row.interface !== "lo"; });
  }

  var LIVE = {
    cpu: function (stats) { return stats.cpu_percent; },
    mem: function (stats) {
      return stats.memory_total_kb > 0 ? Math.round(stats.memory_used_kb * 1000 / stats.memory_total_kb) / 10 : null;
    },
    load1: function (stats) { return stats.load1; },
    disk_read: function (stats) { return stats.disk_read_bps; },
    disk_write: function (stats) { return stats.disk_write_bps; },
    net_rx: function (stats) { return sum(networkRows(stats), "rx_bps"); },
    net_tx: function (stats) { return sum(networkRows(stats), "tx_bps"); }
  };

  function alertsPage() {
    if (!window.Hotdish || typeof window.Hotdish.subscribe !== "function") return;
    var timer = null;
    var reload = function () {
      if (timer) clearTimeout(timer);
      timer = setTimeout(function () { window.location.reload(); }, 750);
    };
    window.Hotdish.subscribe("alerts", reload);
    if (typeof window.Hotdish.onReconnect === "function") window.Hotdish.onReconnect(reload);
  }

  function hostPage() {
    if (!window.HotdishCharts || typeof window.uPlot === "undefined") return;
    var read = function (metric) {
      if (metric.indexOf("temphot:") === 0) {
        var chip = metric.slice(8);
        return function (stats) {
          var hottest = null;
          (stats.temperatures || []).forEach(function (sensor) {
            var name = sensor.chip || sensor.label.split(" ")[0];
            if (name === chip && (hottest === null || sensor.celsius > hottest)) hottest = sensor.celsius;
          });
          return hottest;
        };
      }
      if (metric.indexOf("temp:") !== 0) return LIVE[metric];
      return function (stats) {
        var counts = {};
        var sensors = stats.temperatures || [];
        for (var i = 0; i < sensors.length; i++) {
          var base = "temp:" + sensors[i].label;
          counts[base] = (counts[base] || 0) + 1;
          if ((counts[base] === 1 ? base : base + " " + counts[base]) === metric) return sensors[i].celsius;
        }
        return null;
      };
    };
    window.HotdishCharts.panel(page, { topic: "host:" + page.getAttribute("data-host-id"), read: read });
  }

  if (kind === "alerts") alertsPage();
  if (kind === "host") hostPage();
}());
