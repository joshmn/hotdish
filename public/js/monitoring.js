(function () {
  "use strict";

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
    var hostId = page.getAttribute("data-host-id");
    var range = page.getAttribute("data-range");
    var handles = [];
    page.querySelectorAll("[data-chart]").forEach(function (el) {
      var series = JSON.parse(el.getAttribute("data-series") || "[]");
      var handle = window.HotdishCharts.timeseries(el, {
        series: series,
        unit: el.getAttribute("data-unit"),
        legend: el.parentElement.querySelector("[data-chart-legend]"),
        windowSeconds: range === "1h" ? 3600 : null
      });
      handles.push(handle);
      if (range === "1h") {
        window.HotdishCharts.live(handle, "host:" + hostId, function (stats) {
          return series.map(function (entry) {
            var read = LIVE[entry.metric];
            return read ? read(stats) : null;
          });
        });
      }
    });
    if (range !== "1h") {
      setInterval(function () { handles.forEach(function (handle) { handle.update(); }); }, 60000);
    }
    if (window.Hotdish && typeof window.Hotdish.onReconnect === "function") {
      window.Hotdish.onReconnect(function () { handles.forEach(function (handle) { handle.update(); }); });
    }
  }

  if (kind === "alerts") alertsPage();
  if (kind === "host") hostPage();
}());
