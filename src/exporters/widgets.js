/* zmd widgets runtime: mounts every [data-widget] on the page.
   zmd.define(key, factory)  a widget module (factory returns the mount function)
   zmd.widget(name, mount)   a widget registered by name: mount(root, ctx)
   zmd.start()               mount them all (called once the page's scripts ran)
   ctx = { id, name, data, ui, asset(path), json(path), text(path) }
   A widget whose content is wider than its column is marked data-overflow, with the
   width it needs in --widget-need (a style can let it break out); .column opts out.
   docma.widget(name, (root, data, ui) => …) and docma.widgets(skeletons, ui => …) run as they are. */
(function () {
  "use strict";
  if (window.zmd && window.zmd.start) return;
  var NS = "http://www.w3.org/2000/svg";
  var modules = {}, named = {}, bundles = [], styled = {}, assets = null;

  var ui = {
    $: function (s, r) { return (r || document).querySelector(s); },
    $$: function (s, r) { return [].slice.call((r || document).querySelectorAll(s)); },
    /** HTML element: ui.h("div", {class: "kv"}, parent, "text") */
    h: function (tag, a, parent, text) {
      var e = document.createElement(tag);
      for (var k in a || {}) e.setAttribute(k, a[k]);
      if (text != null) e.textContent = text;
      if (parent) parent.appendChild(e);
      return e;
    },
    /** SVG element: ui.svg("rect", {x: 1}, parent, "text") */
    svg: function (tag, a, parent, text) {
      var e = document.createElementNS(NS, tag);
      for (var k in a || {}) e.setAttribute(k, a[k]);
      if (text != null) e.textContent = text;
      if (parent) parent.appendChild(e);
      return e;
    },
    /** A page colour token, e.g. ui.color("accent"). */
    color: function (name) { return getComputedStyle(document.documentElement).getPropertyValue("--" + name).trim(); },
    /** A stylesheet, added once (keyed by id). */
    css: function (id, text) {
      if (styled[id]) return;
      styled[id] = true;
      var s = document.createElement("style");
      s.textContent = text;
      document.head.appendChild(s);
    },
    /** A segmented switch: ui.seg(parent, ["A", "B"], i => …). */
    seg: function (parent, labels, onPick, initial) {
      var seg = ui.h("div", { class: "seg", role: "tablist" }, parent);
      var bs = labels.map(function (label, i) {
        var b = ui.h("button", { type: "button", role: "tab" }, seg, label);
        b.addEventListener("click", function () { pick(i); });
        return b;
      });
      function pick(i) { bs.forEach(function (b, k) { b.classList.toggle("on", k === i); }); onPick(i); }
      pick(initial || 0);
      return seg;
    }
  };

  /** A file's URL as this page has it (a data URL inline, a file beside the page split). */
  function asset(path) {
    if (assets === null) {
      var s = document.getElementById("zmd-assets");
      try { assets = s ? JSON.parse(s.textContent) : {}; } catch (e) { assets = {}; }
    }
    var p = String(path).replace(/^\.\//, "");
    return assets[p] || path;
  }
  function json(path) { return fetch(asset(path)).then(function (r) { return r.json(); }); }
  function text(path) { return fetch(asset(path)).then(function (r) { return r.text(); }); }

  function dataOf(root) {
    var s = root.querySelector(":scope > script[type='application/json']");
    if (!s) return null;
    try { return JSON.parse(s.textContent); } catch (e) { console.error("zmd: bad widget data", root.id, e); return null; }
  }

  /** The width a widget's content needs: its widest (in-flow) descendant's right edge. */
  function need(root) {
    var box = root.getBoundingClientRect(), w = root.scrollWidth;
    root.querySelectorAll("*").forEach(function (e) {
      var r = e.getBoundingClientRect();
      if (!r.width) return;
      var pos = getComputedStyle(e).position;
      if (pos === "absolute" || pos === "fixed") return; // tooltips, popovers
      w = Math.max(w, Math.ceil(r.right - box.left));
    });
    return w;
  }
  /** Mark a widget that overflows its column (once wide, it stays: no flapping). */
  function fit(root) {
    if (root.classList.contains("column") || root.classList.contains("wide") || root.classList.contains("wide-xl")) return;
    var n = need(root), have = root.clientWidth;
    if (n > have + 2) {
      var prev = parseFloat(root.style.getPropertyValue("--widget-need")) || 0;
      if (n > prev) root.style.setProperty("--widget-need", n + "px");
      root.setAttribute("data-overflow", "");
    }
  }
  // widgets draw now or later (data fetched, fonts loaded): measure a few times
  function fitLater(root) {
    requestAnimationFrame(function () { fit(root); });
    [300, 1200].forEach(function (ms) { setTimeout(function () { fit(root); }, ms); });
  }

  function mount(root, fn, name) {
    var ctx = { id: root.id, name: name, data: dataOf(root), ui: ui, asset: asset, json: json, text: text };
    root.textContent = "";
    root.setAttribute("data-mounted", "");
    root.style.minHeight = "";
    try {
      var r = fn(root, ctx);
      if (r && typeof r.catch === "function") r.catch(function (e) { console.error("zmd: widget " + name + " failed", e); });
      if (r && typeof r.then === "function") r.then(function () { fitLater(root); });
    } catch (e) { console.error("zmd: widget " + name + " failed", e); }
    fitLater(root);
  }

  function start() {
    // docma bundles: skeletons first, then the bundle's code, once
    bundles.forEach(function (b) {
      var used = false;
      Object.keys(b.skeletons).forEach(function (name) {
        ui.$$("[data-widget='" + name + "']:not([data-mounted])").forEach(function (root) {
          root.innerHTML = b.skeletons[name];
          root.setAttribute("data-mounted", "");
          root.style.minHeight = "";
          used = true;
        });
      });
      if (used) { try { b.run(ui); } catch (e) { console.error("zmd: widget bundle failed", e); } }
      Object.keys(b.skeletons).forEach(function (name) { ui.$$("[data-widget='" + name + "']").forEach(fitLater); });
    });
    ui.$$("[data-widget]:not([data-mounted])").forEach(function (root) {
      var name = root.getAttribute("data-widget"), key = root.getAttribute("data-module");
      var fn = null;
      if (key && modules[key]) {
        var m = modules[key];
        if (!m.fn) { try { m.fn = m.factory(); } catch (e) { console.error("zmd: widget " + key + " failed to load", e); m.fn = function () {}; } }
        fn = m.fn;
      } else if (named[name]) fn = named[name];
      if (typeof fn === "function") mount(root, fn, name);
      else console.warn("zmd: no code for widget " + name);
    });
  }

  window.zmd = {
    ui: ui, asset: asset, json: json, text: text, start: start,
    define: function (key, factory) { modules[key] = { factory: factory }; },
    widget: function (name, fn) { named[name] = fn; },
    /** Measure a widget again after it changes size itself. */
    fit: fit
  };
  // docma's API: its widgets take (root, data, ui)
  window.docma = window.docma || {
    ui: ui,
    widget: function (name, fn) { named[name] = function (root, ctx) { return fn(root, ctx.data, ui); }; },
    widgets: function (skeletons, run) { bundles.push({ skeletons: skeletons, run: run }); }
  };
})();
