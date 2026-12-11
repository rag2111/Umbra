// Headless smoke test for a rendered scoreboard.html: runs the page script against a minimal DOM stub.
// Usage: node scoreboard_smoke.js <scoreboard.html>   (exit 0 = rendered without exceptions)
'use strict';
const fs = require('fs');
const html = fs.readFileSync(process.argv[2], 'utf8');
const dataMatch = html.match(/<script type="application\/json" id="umbra-data">([\s\S]*?)<\/script>/);
const scripts = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map((m) => m[1]);
if (!dataMatch || !scripts.length) { console.error('missing scripts'); process.exit(1); }
const logoMatch = html.match(/<img id="logo" src="([^"]*)"/);

const listeners = [];
function makeEl(id) {
  return {
    id, innerHTML: '', textContent: '', value: '', hidden: false, style: {},
    attrs: {}, children: [],
    getAttribute(k) { return this.attrs[k] === undefined ? null : this.attrs[k]; },
    setAttribute(k, v) { this.attrs[k] = String(v); },
    addEventListener(type, fn) { listeners.push({ id, type, fn }); },
    querySelectorAll() { return []; },
    querySelector() { return null; },
    appendChild() {}, remove() {}, click() {}, focus() {},
  };
}
const els = {};
const document = {
  title: '',
  getElementById(id) {
    if (!els[id]) {
      els[id] = makeEl(id);
      if (id === 'umbra-data') els[id].textContent = dataMatch[1];
      if (id === 'logo') els[id].attrs.src = logoMatch ? logoMatch[1] : '';
    }
    return els[id];
  },
  createElement(tag) { return makeEl(tag); },
  body: { appendChild() {} },
};
const ctx = { document, window: { print() {} }, Blob: function () {}, URL: { createObjectURL() { return 'blob:x'; }, revokeObjectURL() {} },
  setTimeout: (fn) => fn(), clearTimeout() {}, console };
const fn = new Function(...Object.keys(ctx), scripts[scripts.length - 1]);
fn(...Object.values(ctx));

// exercise interactive paths: filters, export
els['f-verdict'].value = 'fail';
listeners.filter((l) => l.type === 'change' || l.type === 'input').forEach((l) => l.fn());
listeners.filter((l) => l.type === 'click').forEach((l) => l.fn());

const out = {
  title: document.title,
  board: (els.board.innerHTML.match(/<tr/g) || []).length,
  summary: els.summary.innerHTML.length,
  verdicts: els.verdicts.innerHTML.length,
  scatter: els['chart-scatter'].innerHTML.includes('<svg'),
  latency: els['chart-latency'].innerHTML.includes('<svg'),
  radar: els['chart-radar'].innerHTML.includes('<svg'),
  heat: els['chart-heat'].innerHTML.includes('<table'),
  cases: els['f-count'].textContent,
  banners: els.banners.innerHTML.length,
};
console.log(JSON.stringify(out));
if (!out.scatter || !out.latency || !out.radar || !out.heat || out.board < 2 || !out.summary) process.exit(1);
