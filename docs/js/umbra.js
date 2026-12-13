/* UMBRA documentation site — shared behaviour (no dependencies, no build step).
   Navigation, accessible tabs (synced Bash/PowerShell choice), copy buttons, table of contents with
   scroll-spy, reveal-on-scroll and the "glowing dots" particle canvas. Everything honours
   prefers-reduced-motion. */
(function () {
  "use strict";

  var root = document.documentElement;
  root.classList.remove("no-js");
  root.classList.add("js");

  var motionQuery = window.matchMedia ? window.matchMedia("(prefers-reduced-motion: reduce)") : null;
  function reducedMotion() { return !!(motionQuery && motionQuery.matches); }
  if (reducedMotion()) { root.classList.add("reduce-motion"); }
  window.UMBRA = window.UMBRA || {};
  window.UMBRA.reducedMotion = reducedMotion;
  window.UMBRA.onMotionChange = function (fn) {
    if (!motionQuery) { return; }
    var handler = function () { root.classList.toggle("reduce-motion", reducedMotion()); fn(reducedMotion()); };
    if (motionQuery.addEventListener) { motionQuery.addEventListener("change", handler); } else if (motionQuery.addListener) { motionQuery.addListener(handler); }
  };

  var store = {
    get: function (k) { try { return window.localStorage.getItem(k); } catch (e) { return null; } },
    set: function (k, v) { try { window.localStorage.setItem(k, v); } catch (e) { /* private mode */ } }
  };

  /* ------------------------------------------------------------------ header + mobile nav */
  function initNav() {
    var header = document.querySelector(".site-header");
    var toggle = document.querySelector(".nav-toggle");
    var nav = document.getElementById("site-nav");
    if (header) {
      var onScroll = function () { header.classList.toggle("is-scrolled", window.scrollY > 8); };
      window.addEventListener("scroll", onScroll, { passive: true });
      onScroll();
    }
    if (!toggle || !nav) { return; }
    function setOpen(open) {
      toggle.setAttribute("aria-expanded", open ? "true" : "false");
      toggle.setAttribute("aria-label", open ? "Close menu" : "Open menu");
      nav.classList.toggle("is-open", open);
      document.body.style.overflow = open ? "hidden" : "";
    }
    var container = header && header.querySelector(".container");
    var narrowQuery = window.matchMedia ? window.matchMedia("(max-width: 1240px)") : null;
    function isCompact() { return getComputedStyle(toggle).display !== "none"; }
    // Measure the inline menu and fall back to the hamburger whenever its links overflow the header.
    function updateCompact() {
      if (!container) { return; }
      header.classList.remove("nav-compact");
      if (!(narrowQuery && narrowQuery.matches)) {
        header.classList.toggle("nav-compact", container.scrollWidth > container.clientWidth);
      }
      if (!isCompact() && toggle.getAttribute("aria-expanded") === "true") { setOpen(false); }
    }
    var pending = false;
    function scheduleUpdate() {
      if (pending) { return; }
      pending = true;
      window.requestAnimationFrame(function () { pending = false; updateCompact(); });
    }
    toggle.addEventListener("click", function () { setOpen(toggle.getAttribute("aria-expanded") !== "true"); });
    document.addEventListener("keydown", function (e) {
      if (e.key === "Escape" && toggle.getAttribute("aria-expanded") === "true") { setOpen(false); toggle.focus(); }
    });
    nav.addEventListener("click", function (e) { if (e.target.closest("a")) { setOpen(false); } });
    window.addEventListener("resize", scheduleUpdate);
    if (document.fonts && document.fonts.ready) { document.fonts.ready.then(scheduleUpdate); }
    window.addEventListener("load", scheduleUpdate);
    updateCompact();
  }

  /* ------------------------------------------------------------------ tabs (WAI-ARIA tabs pattern) */
  var tabGroups = [];
  function initTabs() {
    var containers = document.querySelectorAll("[data-tabs]");
    Array.prototype.forEach.call(containers, function (container, ci) {
      var tablist = container.querySelector(".tablist");
      var panels = Array.prototype.slice.call(container.querySelectorAll(":scope > .tabpanel"));
      if (!tablist || !panels.length) { return; }
      tablist.setAttribute("role", "tablist");
      if (!tablist.hasAttribute("aria-label")) { tablist.setAttribute("aria-label", container.getAttribute("data-tabs-label") || "Code variants"); }
      tablist.innerHTML = "";
      var tabs = panels.map(function (panel, pi) {
        var id = container.id || ("tabs-" + ci);
        var tab = document.createElement("button");
        tab.type = "button";
        tab.setAttribute("role", "tab");
        tab.id = id + "-tab-" + pi;
        tab.textContent = panel.getAttribute("data-tab") || ("Tab " + (pi + 1));
        tab.setAttribute("data-key", panel.getAttribute("data-key") || tab.textContent.toLowerCase());
        if (!panel.id) { panel.id = id + "-panel-" + pi; }
        tab.setAttribute("aria-controls", panel.id);
        panel.setAttribute("role", "tabpanel");
        panel.setAttribute("aria-labelledby", tab.id);
        panel.setAttribute("tabindex", "0");
        tablist.appendChild(tab);
        return tab;
      });
      var group = container.getAttribute("data-tab-group");
      function select(index, focus, fromSync) {
        tabs.forEach(function (t, i) {
          var on = i === index;
          t.setAttribute("aria-selected", on ? "true" : "false");
          t.setAttribute("tabindex", on ? "0" : "-1");
          panels[i].hidden = !on;
        });
        if (focus) { tabs[index].focus(); }
        if (group && !fromSync) {
          var key = tabs[index].getAttribute("data-key");
          store.set("umbra-tab-" + group, key);
          tabGroups.forEach(function (g) { if (g.group === group && g.select !== select) { g.selectKey(key); } });
        }
      }
      function selectKey(key) {
        for (var i = 0; i < tabs.length; i++) { if (tabs[i].getAttribute("data-key") === key) { select(i, false, true); return; } }
      }
      tabs.forEach(function (tab, i) {
        tab.addEventListener("click", function () { select(i, false); });
        tab.addEventListener("keydown", function (e) {
          var n = tabs.length, next = null;
          if (e.key === "ArrowRight") { next = (i + 1) % n; }
          else if (e.key === "ArrowLeft") { next = (i - 1 + n) % n; }
          else if (e.key === "Home") { next = 0; }
          else if (e.key === "End") { next = n - 1; }
          if (next !== null) { e.preventDefault(); select(next, true); }
        });
      });
      tabGroups.push({ group: group, select: select, selectKey: selectKey });
      select(0, false, true);
      if (group) { var saved = store.get("umbra-tab-" + group); if (saved) { selectKey(saved); } }
    });
  }

  /* ------------------------------------------------------------------ copy buttons */
  var live;
  function announce(msg) {
    if (!live) {
      live = document.createElement("div");
      live.className = "visually-hidden";
      live.setAttribute("aria-live", "polite");
      live.setAttribute("role", "status");
      document.body.appendChild(live);
    }
    live.textContent = "";
    window.setTimeout(function () { live.textContent = msg; }, 30);
  }
  function copyText(text) {
    if (navigator.clipboard && window.isSecureContext) { return navigator.clipboard.writeText(text); }
    return new Promise(function (resolve, reject) {
      var ta = document.createElement("textarea");
      ta.value = text; ta.setAttribute("readonly", ""); ta.style.position = "fixed"; ta.style.opacity = "0";
      document.body.appendChild(ta); ta.select();
      try { document.execCommand("copy") ? resolve() : reject(new Error("copy failed")); } catch (err) { reject(err); }
      document.body.removeChild(ta);
    });
  }
  function initCopy() {
    var blocks = document.querySelectorAll(".code-block");
    Array.prototype.forEach.call(blocks, function (block) {
      var pre = block.querySelector("pre");
      if (!pre || block.querySelector(".copy-btn")) { return; }
      var btn = document.createElement("button");
      btn.type = "button";
      btn.className = "copy-btn";
      btn.textContent = "Copy";
      var label = block.querySelector(".code-label");
      btn.setAttribute("aria-label", "Copy " + (label ? label.firstChild.textContent.trim() + " " : "") + "code to clipboard");
      btn.addEventListener("click", function () {
        var text = pre.innerText.replace(/\n$/, "");
        copyText(text).then(function () {
          btn.textContent = "Copied!"; btn.classList.add("is-copied"); announce("Code copied to clipboard");
          window.setTimeout(function () { btn.textContent = "Copy"; btn.classList.remove("is-copied"); }, 1800);
        }, function () { btn.textContent = "Press Ctrl+C"; announce("Copy failed — select the code and press Control C"); });
      });
      (label || block).appendChild(btn);
    });
  }

  /* ------------------------------------------------------------------ table of contents + scroll spy */
  function slug(text) { return text.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, ""); }
  function initToc() {
    var toc = document.querySelector("aside[data-toc], nav[data-toc]");
    var content = document.querySelector(".doc-content");
    if (!toc || !content) { return; }
    var heads = content.querySelectorAll("h2");
    if (heads.length < 2) { toc.hidden = true; return; }
    var ol = document.createElement("ol");
    var links = [];
    Array.prototype.forEach.call(heads, function (h) {
      if (!h.id) { h.id = slug(h.textContent); }
      var li = document.createElement("li");
      var a = document.createElement("a");
      a.href = "#" + h.id;
      a.textContent = h.getAttribute("data-toc") || h.textContent;
      li.appendChild(a); ol.appendChild(li); links.push({ a: a, h: h });
    });
    toc.appendChild(ol);
    if (!("IntersectionObserver" in window)) { return; }
    var current = null;
    var obs = new IntersectionObserver(function (entries) {
      entries.forEach(function (en) {
        if (en.isIntersecting) {
          links.forEach(function (l) {
            var on = l.h === en.target;
            l.a.classList.toggle("is-active", on);
            if (on) { l.a.setAttribute("aria-current", "location"); current = l; } else { l.a.removeAttribute("aria-current"); }
          });
        }
      });
    }, { rootMargin: "-20% 0px -70% 0px" });
    links.forEach(function (l) { obs.observe(l.h); });
    return current;
  }

  /* ------------------------------------------------------------------ reveal on scroll */
  function initReveal() {
    var items = document.querySelectorAll(".reveal");
    if (!items.length) { return; }
    if (reducedMotion() || !("IntersectionObserver" in window)) {
      Array.prototype.forEach.call(items, function (el) { el.classList.add("is-visible"); });
      return;
    }
    var obs = new IntersectionObserver(function (entries) {
      entries.forEach(function (en) { if (en.isIntersecting) { en.target.classList.add("is-visible"); obs.unobserve(en.target); } });
    }, { rootMargin: "0px 0px -8% 0px" });
    Array.prototype.forEach.call(items, function (el) { obs.observe(el); });
  }

  /* ------------------------------------------------------------------ glowing-dots particles */
  var COLORS = ["151,46,251", "75,72,252", "106,93,251", "26,233,252"];
  function Particles(canvas) {
    this.canvas = canvas;
    this.ctx = canvas.getContext("2d");
    this.density = parseFloat(canvas.getAttribute("data-density") || "1");
    this.dots = [];
    this.running = false;
    this.visible = true;
    this.frame = this.frame.bind(this);
    this.resize();
    var self = this;
    window.addEventListener("resize", function () { self.resize(); if (!self.running) { self.draw(0); } });
    if ("IntersectionObserver" in window) {
      new IntersectionObserver(function (en) {
        self.visible = en[0].isIntersecting;
        if (self.visible && !reducedMotion()) { self.start(); } else { self.stop(); }
      }).observe(canvas);
    }
    document.addEventListener("visibilitychange", function () {
      if (document.hidden) { self.stop(); } else if (self.visible && !reducedMotion()) { self.start(); }
    });
  }
  Particles.prototype.resize = function () {
    var dpr = Math.min(window.devicePixelRatio || 1, 2);
    var rect = this.canvas.getBoundingClientRect();
    this.w = Math.max(1, rect.width); this.h = Math.max(1, rect.height);
    this.canvas.width = Math.round(this.w * dpr); this.canvas.height = Math.round(this.h * dpr);
    this.ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    var count = Math.round(Math.min(110, (this.w * this.h) / 11000) * this.density);
    var seed = 7;
    function rnd() { seed = (seed * 16807) % 2147483647; return (seed - 1) / 2147483646; }
    this.dots = [];
    for (var i = 0; i < count; i++) {
      this.dots.push({
        x: rnd() * this.w, y: rnd() * this.h,
        vx: (rnd() - 0.5) * 0.25, vy: (rnd() - 0.5) * 0.25,
        r: 0.8 + rnd() * 2.2, c: COLORS[Math.floor(rnd() * COLORS.length)],
        p: rnd() * Math.PI * 2, s: 0.004 + rnd() * 0.012
      });
    }
  };
  Particles.prototype.draw = function (dt) {
    var ctx = this.ctx, dots = this.dots, w = this.w, h = this.h;
    ctx.clearRect(0, 0, w, h);
    var i, j, d, e, dx, dy, dist;
    for (i = 0; i < dots.length; i++) {
      d = dots[i];
      if (dt) {
        d.x += d.vx * dt; d.y += d.vy * dt; d.p += d.s * dt;
        if (d.x < -10) { d.x = w + 10; } else if (d.x > w + 10) { d.x = -10; }
        if (d.y < -10) { d.y = h + 10; } else if (d.y > h + 10) { d.y = -10; }
      }
    }
    ctx.lineWidth = 0.6;
    for (i = 0; i < dots.length; i++) {
      for (j = i + 1; j < dots.length; j++) {
        dx = dots[i].x - dots[j].x; dy = dots[i].y - dots[j].y; dist = dx * dx + dy * dy;
        if (dist < 9500) {
          ctx.strokeStyle = "rgba(106,93,251," + (0.16 * (1 - dist / 9500)).toFixed(3) + ")";
          ctx.beginPath(); ctx.moveTo(dots[i].x, dots[i].y); ctx.lineTo(dots[j].x, dots[j].y); ctx.stroke();
        }
      }
    }
    for (i = 0; i < dots.length; i++) {
      e = dots[i];
      var a = 0.45 + 0.4 * Math.sin(e.p);
      var g = ctx.createRadialGradient(e.x, e.y, 0, e.x, e.y, e.r * 5);
      g.addColorStop(0, "rgba(" + e.c + "," + a.toFixed(3) + ")");
      g.addColorStop(1, "rgba(" + e.c + ",0)");
      ctx.fillStyle = g;
      ctx.beginPath(); ctx.arc(e.x, e.y, e.r * 5, 0, Math.PI * 2); ctx.fill();
      ctx.fillStyle = "rgba(240,240,255," + (a * 0.9).toFixed(3) + ")";
      ctx.beginPath(); ctx.arc(e.x, e.y, e.r * 0.55, 0, Math.PI * 2); ctx.fill();
    }
  };
  Particles.prototype.frame = function (t) {
    if (!this.running) { return; }
    var dt = this.last ? Math.min(3, (t - this.last) / 16.67) : 1;
    this.last = t;
    this.draw(dt);
    this.raf = window.requestAnimationFrame(this.frame);
  };
  Particles.prototype.start = function () {
    if (this.running) { return; }
    this.running = true; this.last = 0;
    this.raf = window.requestAnimationFrame(this.frame);
  };
  Particles.prototype.stop = function () {
    this.running = false;
    if (this.raf) { window.cancelAnimationFrame(this.raf); }
  };

  function initParticles() {
    var canvases = document.querySelectorAll("canvas.particles");
    if (!canvases.length) { return; }
    var list = [];
    Array.prototype.forEach.call(canvases, function (c) {
      if (!c.getContext) { return; }
      var p = new Particles(c);
      list.push(p);
      if (reducedMotion()) { p.draw(0); } else { p.start(); }
    });
    window.UMBRA.onMotionChange(function (reduce) {
      list.forEach(function (p) { if (reduce) { p.stop(); p.draw(0); } else if (p.visible) { p.start(); } });
    });
  }

  function ready(fn) { if (document.readyState !== "loading") { fn(); } else { document.addEventListener("DOMContentLoaded", fn); } }
  ready(function () {
    initNav();
    initTabs();
    initCopy();
    initToc();
    initReveal();
    initParticles();
  });
})();
