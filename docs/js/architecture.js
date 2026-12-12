/* UMBRA architecture page — animated, accessible flow diagram (SVG + vanilla JS).
   Packets travel client -> APIM -> production -> client while shadow copies branch to
   Event Hub -> dispatcher -> each candidate -> results store -> evaluator -> scoreboard.
   Hover / click / keyboard focus on a component shows its description in a popover card next to it.
   Controls: play/pause, previous/next step (with caption), speed, reset.
   prefers-reduced-motion: no moving packets and no autoplay — static highlights with step-through only. */
(function () {
  "use strict";

  var stage = document.getElementById("arch-stage");
  if (!stage) { return; }
  var SVG_NS = "http://www.w3.org/2000/svg";
  var reduced = function () { return window.UMBRA && window.UMBRA.reducedMotion ? window.UMBRA.reducedMotion() : false; };

  /* ---------------------------------------------------------------- model */
  var ICONS = {
    client: "M3 5h18v11H3z M8 20h8 M12 16v4",
    apim: "M12 3l8 4v5c0 5-3.5 8-8 9-4.5-1-8-4-8-9V7z M9 12l2 2 4-4",
    prod: "M12 3l2.4 6.6L21 12l-6.6 2.4L12 21l-2.4-6.6L3 12l6.6-2.4z",
    eventhub: "M4 7h16 M4 12h16 M4 17h10",
    dispatcher: "M3 12h6 M9 12l9-6 M9 12h9 M9 12l9 6 M18 6h2 M18 12h2 M18 18h2",
    results: "M4 6c0-1.7 3.6-3 8-3s8 1.3 8 3-3.6 3-8 3-8-1.3-8-3z M4 6v12c0 1.7 3.6 3 8 3s8-1.3 8-3V6 M4 12c0 1.7 3.6 3 8 3s8-1.3 8-3",
    evaluator: "M4 13l4 4L20 5 M4 21h16",
    scoreboard: "M5 20V11 M12 20V4 M19 20v-7 M3 20h18"
  };

  var NODES = [
    { id: "client", x: 110, y: 105, w: 160, h: 72, title: "Client app", sub: "Unchanged SDK", icon: "client",
      kind: "Your application",
      text: "Your existing application. It keeps its OpenAI / Azure OpenAI SDK and only points its base URL at the UMBRA API in API Management. It never waits for, nor sees, any shadow activity.",
      items: ["Optional headers: <code>x-umbra-case-id</code> (dataset case), <code>x-umbra-skip</code> / <code>x-umbra-force</code>", "Receives <code>x-umbra-correlation-id</code> on every response", "During tests the emulator plays this role"] },
    { id: "apim", x: 360, y: 105, w: 180, h: 72, title: "API Management", sub: "UMBRA API", icon: "apim",
      kind: "Gateway · Terraform module apim",
      text: "Fronts the production deployment. The inbound fragment umbra-shadow-capture samples the call and builds a provider-neutral copy of the body; the outbound fragment umbra-capture-log sends request + response to Event Hubs with log-to-eventhub (asynchronous).",
      items: ["<code>apim.mode: new | existing</code> — existing only gets UMBRA objects", "Named values: <code>umbra-shadow-enabled</code>, <code>umbra-sampling-percent</code>, <code>umbra-redact-pii</code>, <code>umbra-max-body-chars</code>", "Managed identity to Foundry (keyless)", "Optional PII redaction before capture"] },
    { id: "prod", x: 640, y: 105, w: 200, h: 72, title: "Production model", sub: "Microsoft Foundry", icon: "prod",
      kind: "Your model · foundry.tf + module production_backend",
      text: "The model your users get answers from (for example gpt-4o) on a Microsoft Foundry account. deploy reuses the resource group, account, project and deployment when they exist — never modifying them — and creates the missing ones exactly as configured (create: true). production.type: external supports any OpenAI-compatible endpoint.",
      items: ["<code>production.foundry_resource_group</code>, <code>foundry_account_name</code>, <code>project_name</code>, <code>deployment_name</code>, <code>model_name</code>", "Called with the APIM managed identity (Cognitive Services User)", "Official price: <code>./umbra.sh pricing update</code>", "Its answer is the reference for pairwise comparison"] },
    { id: "eventhub", x: 360, y: 385, w: 180, h: 72, title: "Event Hub", sub: "umbra-requests", icon: "eventhub",
      kind: "Capture transport · module capture",
      text: "Receives one umbra-request/v1 JSON record per sampled production call (request body, production answer, usage, latency, status). Partition key = correlation id. APIM caps Event Hubs messages at 200 KB, so bodies are truncated to apim.shadow.max_body_chars.",
      items: ["<code>capture.sink: eventhub</code> (default)", "<code>capture.event_hub: { sku, partitions, name }</code>", "<code>capture.retention_days</code>"] },
    { id: "dispatcher", x: 628, y: 385, w: 212, h: 72, title: "Shadow Dispatcher", sub: "Function · ACA Job", icon: "dispatcher",
      kind: "Fan-out service · module dispatcher",
      text: "Triggered by Event Hubs. Replays each mirrored request to every enabled candidate in parallel with per-call timeouts, retries (honouring Retry-After), per-provider concurrency limits and optional streaming to measure time-to-first-token.",
      items: ["<code>dispatcher.hosting: function | containerapp_job</code>", "Azure Functions Flex Consumption or a KEDA-scaled Container Apps Job", "Applies <code>drop_params</code>, <code>request_overrides</code>, <code>min_max_tokens</code>", "Secrets from Key Vault via managed identity"] },
    { id: "cand-foundry", x: 870, y: 268, w: 200, h: 50, title: "Foundry models", sub: "foundry · gpt-4.1-mini", dot: "#972EFB", candidate: true,
      kind: "Candidate · type foundry · Microsoft Foundry",
      text: "A Foundry catalog model (OpenAI, Microsoft, Mistral, Meta, DeepSeek…) deployed on a Foundry account and called keyless with managed identity. deploy reuses the resource group, account, project and deployment or creates the missing ones (create: true, default); each defaults to the production one.",
      items: ["<code>deployment_name</code>, <code>model_name</code>; optional <code>foundry_resource_group</code>, <code>foundry_account_name</code>, <code>project_name</code>, <code>location</code>", "Quota: <code>./umbra.sh check quota</code> · price: <code>./umbra.sh pricing update</code>"] },
    { id: "cand-fw-foundry", x: 870, y: 326, w: 200, h: 50, title: "Fireworks on Foundry", sub: "fireworks-foundry · FW-*", dot: "#4B48FC", candidate: true,
      kind: "Candidate · type fireworks-foundry · Microsoft Foundry",
      text: "Fireworks open-weight models from the Foundry catalog (FW-*, format Fireworks), deployed on your Foundry account, billed through Azure and called keyless like any Foundry model. Provisioned like a foundry candidate.",
      items: ["Feature <code>Fireworks.EnableDeploy</code> — checked by preflight and deploy; <code>./umbra.sh provider register --provider fireworks --wait</code>", "Excluded from the EU Data Boundary"] },
    { id: "cand-bt-foundry", x: 870, y: 384, w: 200, h: 50, title: "Baseten on Foundry", sub: "baseten-foundry · B10-*", dot: "#6A5DFB", candidate: true,
      kind: "Candidate · type baseten-foundry · Microsoft Foundry",
      text: "Baseten models from the Foundry catalog (B10-*, format Baseten), deployed on your Foundry account, billed through Azure and called keyless. Provisioned like a foundry candidate; Baseten processes the data outside Microsoft facilities.",
      items: ["Feature <code>Baseten.EnableDeploy</code> — checked by preflight and deploy; <code>./umbra.sh provider register --provider baseten --wait</code>", "Global Standard or Data Zone Standard (US)"] },
    { id: "cand-custom", x: 870, y: 442, w: 200, h: 50, title: "Custom models", sub: "custom-foundry · fine-tuned", dot: "#C49BFF", candidate: true,
      kind: "Candidate · type custom-foundry · Microsoft Foundry",
      text: "A fine-tuned or self-hosted model already running in Foundry: an existing deployment on a Foundry account, or a model on Foundry managed compute. UMBRA only references it — it is never created or changed.",
      items: ["Deployment: <code>deployment_name</code> (+ <code>foundry_account_name</code>, default production)", "Managed compute: <code>base_url</code> + <code>model</code> + <code>api_key_secret</code>"] },
    { id: "cand-external", x: 870, y: 540, w: 200, h: 50, title: "External APIs", sub: "external · Fireworks, Baseten", dot: "#1AE9FC", candidate: true,
      kind: "Candidate · type external",
      text: "Any OpenAI-compatible API outside Azure: the Fireworks API, Baseten Model APIs or dedicated deployments, or another provider. The key lives in Key Vault; prompts leave Azure, so get approval first.",
      items: ["<code>base_url</code>, <code>model</code>, <code>api_key_secret</code> (default <code>&lt;id&gt;-api-key</code>)", "<code>./umbra.sh provider register --provider fireworks|baseten|external</code>"] },
    { id: "cand-selfhosted", x: 870, y: 596, w: 200, h: 50, title: "Self-hosted", sub: "external · vLLM, TGI, Ollama", dot: "#2DD4BF", candidate: true,
      kind: "Candidate · type external",
      text: "Any OpenAI-compatible server you run: vLLM, TGI, Ollama on AKS, Container Apps, VMs or on-premises. Configurable auth header and fixed per-hour pricing. Add as many candidates as you like, of any mix of types.",
      items: ["<code>auth: { header, secret, prefix }</code> or <code>auth: none</code>", "<code>pricing: { per_hour }</code> → × 730 h / month", "<code>./umbra.sh candidates add|remove|list|test</code>"] },
    { id: "results", x: 1092, y: 385, w: 180, h: 72, title: "Results store", sub: "Blob · Cosmos · Table", icon: "results",
      kind: "Storage · modules capture + observability",
      text: "The dispatcher writes one umbra-capture/v1 record per production and candidate call (status, latency, TTFT, usage, answer, error, attempts). Telemetry goes to Application Insights.",
      items: ["<code>capture.results_store: blob | cosmos | table</code>", "Lifecycle / retention from <code>capture.retention_days</code>", "Schema: <code>evaluator/schema/capture.schema.json</code>"] },
    { id: "evaluator", x: 1060, y: 722, w: 200, h: 72, title: "Evaluator + Judge", sub: "Python | .NET", icon: "evaluator",
      kind: "Offline analysis",
      text: "Joins production and candidate calls by correlation id, runs deterministic metrics (hard checks, JSON validity, similarity, latency, cost) and an LLM judge (pointwise rubric + pairwise vs production with position-bias swap).",
      items: ["<code>./umbra.sh evaluate --lang python|dotnet</code>", "Output: <code>results/&lt;run-id&gt;/results.json</code>, <code>scoreboard.html</code>, <code>results.csv</code>", "Judge types: foundry | azure | openai | mock — <code>judge.type: foundry</code> is provisioned like production (resource group, account, project, deployment created when missing)"] },
    { id: "scoreboard", x: 720, y: 722, w: 190, h: 72, title: "Scoreboard", sub: "Static website", icon: "scoreboard",
      kind: "Report · module scoreboard_hosting",
      text: "A single self-contained HTML report: recommendation, quality index, savings, latency, pairwise wins, per-category results and call-by-call drill-down — published to an Azure Storage static website.",
      items: ["<code>./umbra.sh evaluate --lang python --publish</code>", "See the annotated <a href=\"scoreboard.html\">scoreboard walkthrough</a>"] }
  ];
  var byId = {};
  NODES.forEach(function (n) { byId[n.id] = n; });
  var CANDS = ["cand-foundry", "cand-fw-foundry", "cand-bt-foundry", "cand-custom", "cand-external", "cand-selfhosted"];

  var EDGES = [
    { id: "req1", kind: "user", d: "M190,93 L270,93" },
    { id: "req2", kind: "user", d: "M450,93 L545,93" },
    { id: "res1", kind: "user", d: "M545,119 L450,119" },
    { id: "res2", kind: "user", d: "M270,119 L190,119" },
    { id: "cap", kind: "shadow", d: "M360,141 L360,349" },
    { id: "disp", kind: "shadow", d: "M450,385 L516,385" },
    { id: "eval", kind: "eval", d: "M1092,421 C1092,560 1092,600 1092,686" },
    { id: "score", kind: "eval", d: "M960,722 L815,722" }
  ];
  CANDS.forEach(function (cid, i) {
    var c = byId[cid];
    var x0 = c.x - c.w / 2, x1 = c.x + c.w / 2;
    EDGES.push({ id: "fan" + i, kind: "shadow", d: "M734,385 C752,385 748," + c.y + " " + x0 + "," + c.y });
    EDGES.push({ id: "back" + i, kind: "shadow", d: "M" + x1 + "," + c.y + " C" + (x1 + 22) + "," + c.y + " 978,385 1000,385" });
  });

  var STEPS = [
    { nodes: ["client", "apim"], chains: [["req1"]],
      title: "Client calls the UMBRA API",
      text: "The application sends a normal chat/completions request to API Management — same SDK, new base URL. Test traffic can carry <code>x-umbra-case-id</code>." },
    { nodes: ["apim", "prod"], chains: [["req2"]],
      title: "Inbound: capture decision, then production",
      text: "<code>umbra-shadow-capture</code> checks the master switch, operation filter, <code>x-umbra-skip</code>/<code>x-umbra-force</code> and <code>sampling_percent</code>, keeps a provider-neutral copy of the body, then forwards the untouched request to production with the APIM managed identity." },
    { nodes: ["prod", "apim", "client"], chains: [["res1", "res2"]],
      title: "Production answers the user",
      text: "The production response returns to the client unchanged, plus an <code>x-umbra-correlation-id</code> header. The user is done — everything after this is asynchronous shadow work." },
    { nodes: ["apim", "eventhub"], chains: [["cap"]],
      title: "Outbound: log-to-eventhub",
      text: "<code>umbra-capture-log</code> emits one <code>umbra-request/v1</code> record (request, production answer, usage, latency) to the <code>umbra-requests</code> hub. log-to-eventhub is fire-and-forget: it never delays the response." },
    { nodes: ["eventhub", "dispatcher"], chains: [["disp"]],
      title: "Event Hub triggers the dispatcher",
      text: "The Shadow Dispatcher (Functions Flex Consumption or a Container Apps Job) reads the batch and prepares one request per enabled candidate (<code>drop_params</code>, <code>request_overrides</code>, <code>min_max_tokens</code>)." },
    { nodes: ["dispatcher"].concat(CANDS), chains: [["fan0"], ["fan1"], ["fan2"], ["fan3"], ["fan4"], ["fan5"]],
      title: "Fan-out to every candidate",
      text: "Candidates are called in parallel with per-call timeouts, retries with back-off honouring <code>Retry-After</code>, and per-provider <code>max_concurrency</code>. Foundry candidates (<code>foundry</code>, <code>fireworks-foundry</code>, <code>baseten-foundry</code>, <code>custom-foundry</code>) are called keyless through the Foundry account; <code>external</code> ones with their key from Key Vault. With <code>dispatcher.stream: true</code> it measures time-to-first-token." },
    { nodes: CANDS.concat(["results"]), chains: [["back0"], ["back1"], ["back2"], ["back3"], ["back4"], ["back5"]],
      title: "Answers land in the results store",
      text: "Every production and candidate call becomes an <code>umbra-capture/v1</code> record (status, latency, TTFT, usage, answer, error) in Blob, Cosmos DB or Table storage; telemetry flows to Application Insights." },
    { nodes: ["results", "evaluator"], chains: [["eval"]],
      title: "Evaluator + LLM judge",
      text: "The Python or .NET evaluator joins calls by correlation id, runs hard checks and deterministic metrics, then the judge scores each answer on the rubric and compares it pairwise with production (A/B then B/A)." },
    { nodes: ["evaluator", "scoreboard"], chains: [["score"]],
      title: "Scoreboard published",
      text: "<code>results.json</code>, <code>results.csv</code> and a self-contained <code>scoreboard.html</code> are written to <code>results/&lt;run-id&gt;/</code> and can be published to a Storage static website — badges say which candidate is ready to replace production." }
  ];

  /* ---------------------------------------------------------------- build SVG */
  function el(name, attrs, parent) {
    var e = document.createElementNS(SVG_NS, name);
    if (attrs) { Object.keys(attrs).forEach(function (k) { e.setAttribute(k, attrs[k]); }); }
    if (parent) { parent.appendChild(e); }
    return e;
  }

  var svg = el("svg", { viewBox: "0 0 1200 800", role: "group", "aria-labelledby": "arch-svg-title arch-svg-desc" });
  // Attach first: path geometry (getTotalLength / getPointAtLength) needs a rendered element in some browsers.
  var scroller = document.createElement("div");
  scroller.className = "arch-scroll";
  scroller.appendChild(svg);
  stage.insertBefore(scroller, stage.firstChild);
  var t = el("title", { id: "arch-svg-title" }, svg); t.textContent = "UMBRA architecture flow diagram";
  var ds = el("desc", { id: "arch-svg-desc" }, svg);
  ds.textContent = "Client to API Management to production model and back; shadow copies flow from API Management to Event Hub, the Shadow Dispatcher, the candidates (Foundry models, Fireworks and Baseten on Foundry, custom Foundry models, external APIs and self-hosted servers), the results store, the evaluator with LLM judge and the scoreboard. Each component is a button that shows its description.";

  var defs = el("defs", null, svg);
  var grad = el("linearGradient", { id: "umbra-grad", x1: "0", y1: "0", x2: "1", y2: "1" }, defs);
  el("stop", { offset: "0%", "stop-color": "#972EFB" }, grad);
  el("stop", { offset: "50%", "stop-color": "#4B48FC" }, grad);
  el("stop", { offset: "100%", "stop-color": "#1AE9FC" }, grad);
  var glow = el("filter", { id: "umbra-glow", x: "-50%", y: "-50%", width: "200%", height: "200%" }, defs);
  el("feGaussianBlur", { stdDeviation: "3.5", result: "b" }, glow);
  var merge = el("feMerge", null, glow);
  el("feMergeNode", { "in": "b" }, merge);
  el("feMergeNode", { "in": "SourceGraphic" }, merge);
  var pattern = el("pattern", { id: "arch-grid", width: "30", height: "30", patternUnits: "userSpaceOnUse" }, defs);
  el("path", { d: "M30 0H0V30", fill: "none", "class": "grid-bg" }, pattern);
  el("rect", { x: "0", y: "0", width: "1200", height: "800", fill: "url(#arch-grid)" }, svg);

  // bands
  function band(x, y, w, h, label) {
    el("rect", { x: x, y: y, width: w, height: h, rx: 18, "class": "arch-band" }, svg);
    var tx = el("text", { x: x + 16, y: y + 22, "class": "arch-band-label" }, svg);
    tx.textContent = label;
  }
  band(20, 22, 760, 160, "USER PATH · SYNCHRONOUS");
  band(250, 200, 935, 445, "SHADOW PATH · ASYNCHRONOUS");
  band(600, 662, 585, 122, "EVALUATION · OFFLINE");
  // candidate groups: where each candidate type runs
  function group(x, y, w, h, label, cls) {
    el("rect", { x: x, y: y, width: w, height: h, rx: 14, "class": "arch-group " + cls }, svg);
    var gx = el("text", { x: x + 12, y: y + 16, "class": "arch-group-label " + cls }, svg);
    gx.textContent = label;
  }
  group(758, 216, 224, 260, "MICROSOFT FOUNDRY", "foundry");
  group(758, 490, 224, 136, "EXTERNAL ENDPOINTS", "external");

  // legend
  var legend = el("g", { "class": "arch-legend", transform: "translate(34,684)", "aria-hidden": "true" }, svg);
  [["user", "Production request / response", "#C49BFF"], ["shadow", "Shadow copy (never blocks users)", "#1AE9FC"], ["eval", "Offline evaluation", "#8F86FF"]].forEach(function (l, i) {
    el("path", { d: "M0," + (i * 26) + " L40," + (i * 26), "class": "arch-edge " + l[0] + " is-active", style: "stroke:" + l[2] }, legend);
    var lt = el("text", { x: 52, y: i * 26 + 4 }, legend); lt.textContent = l[1];
  });

  var edgeEls = {};
  var edgeLayer = el("g", { "aria-hidden": "true" }, svg);
  EDGES.forEach(function (e) {
    edgeEls[e.id] = el("path", { d: e.d, "class": "arch-edge " + e.kind }, edgeLayer);
    if (e.id === "req2" || e.id === "res2" || e.id === "cap" || e.id === "disp" || e.id === "eval" || e.id === "score" || e.id.indexOf("fan") === 0 || e.id.indexOf("back") === 0) {
      // arrow head at the end of the path
      var p = edgeEls[e.id];
      var len = p.getTotalLength ? p.getTotalLength() : 0;
      if (len) {
        var a = p.getPointAtLength(len), b = p.getPointAtLength(Math.max(0, len - 8));
        var ang = Math.atan2(a.y - b.y, a.x - b.x) * 180 / Math.PI;
        el("path", { d: "M0,0 L-9,-5 L-9,5 Z", transform: "translate(" + a.x + "," + a.y + ") rotate(" + ang + ")", fill: "rgba(154,163,214,0.75)" }, edgeLayer);
      }
    }
  });

  var nodeEls = {};
  var nodeLayer = el("g", null, svg);
  NODES.forEach(function (n) {
    var g = el("g", { "class": "arch-node", tabindex: "0", role: "button", "data-id": n.id, "aria-label": n.title + " — " + n.sub + ". Show details." }, nodeLayer);
    var x0 = n.x - n.w / 2, y0 = n.y - n.h / 2;
    el("rect", { "class": "box", x: x0, y: y0, width: n.w, height: n.h, rx: n.candidate ? 12 : 16 }, g);
    if (n.icon) {
      el("path", { "class": "node-icon", d: ICONS[n.icon], transform: "translate(" + (x0 + 14) + "," + (n.y - 12) + ")" }, g);
      var tt = el("text", { x: x0 + 48, y: n.y - 3 }, g); tt.textContent = n.title;
      var st = el("text", { x: x0 + 48, y: n.y + 16, "class": "sub" }, g); st.textContent = n.sub;
    } else {
      el("circle", { cx: x0 + 16, cy: n.y, r: 5, fill: n.dot, filter: "url(#umbra-glow)" }, g);
      var ct = el("text", { x: x0 + 30, y: n.y - 3, style: "font-size:14px" }, g); ct.textContent = n.title;
      var cs = el("text", { x: x0 + 30, y: n.y + 14, "class": "sub" }, g); cs.textContent = n.sub;
    }
    nodeEls[n.id] = g;
  });
  var packetLayer = el("g", { "aria-hidden": "true" }, svg);

  /* ---------------------------------------------------------------- details popover */
  // A card next to the selected component (docked at the bottom on narrow screens), so the diagram keeps the
  // full width. Hover / focus previews it; click or Enter pins it (close button, Esc or a click outside unpins).
  scroller.style.position = "relative";
  var panel = document.createElement("div");
  panel.className = "arch-popover";
  panel.id = "arch-panel";
  panel.setAttribute("role", "dialog");
  panel.setAttribute("aria-label", "Component details");
  panel.hidden = true;
  scroller.appendChild(panel);
  var pinned = null;
  function placePanel(id) {
    var node = nodeEls[id].getBoundingClientRect(), box = scroller.getBoundingClientRect();
    var W = scroller.clientWidth, H = scroller.clientHeight, gap = 12, sl = scroller.scrollLeft;
    var narrow = W < 640;
    panel.classList.toggle("is-docked", narrow);
    if (narrow) { panel.style.left = ""; panel.style.top = ""; panel.style.maxHeight = ""; return; }
    var pw = Math.min(360, W - 2 * gap);
    panel.style.width = pw + "px";
    panel.style.maxHeight = (H - 2 * gap) + "px";
    var nl = node.left - box.left + sl, nr = node.right - box.left + sl, nt = node.top - box.top;
    var left = nr + gap;                                       // right of the component ...
    if (left + pw > sl + W - gap) { left = nl - gap - pw; }     // ... else left of it ...
    if (left < sl + gap) { left = Math.max(sl + gap, Math.min(sl + W - gap - pw, (nl + nr) / 2 - pw / 2)); } // ... else centred
    var ph = panel.offsetHeight;
    var top = Math.max(gap, Math.min(nt, H - gap - ph));
    panel.style.left = left + "px";
    panel.style.top = top + "px";
  }
  function showNode(id) {
    if (!id) { panel.hidden = true; panel.innerHTML = ""; return; }
    var n = byId[id];
    var html = (pinned === id ? '<button type="button" class="arch-popover-close" aria-label="Close details">×</button>' : "") +
      '<span class="kind">' + n.kind + "</span><h3>" + n.title + "</h3><p>" + n.text + "</p>";
    if (n.items && n.items.length) { html += "<ul>" + n.items.map(function (i) { return "<li>" + i + "</li>"; }).join("") + "</ul>"; }
    html += '<p class="hint">' + (pinned === id ? "Pinned — <kbd>Esc</kbd> or × to close." : "Click or press <kbd>Enter</kbd> to pin this card.") + "</p>";
    panel.innerHTML = html;
    panel.hidden = false;
    placePanel(id);
    var close = panel.querySelector(".arch-popover-close");
    if (close) { close.addEventListener("click", function (e) { e.stopPropagation(); var was = pinned; pin(null); if (was && nodeEls[was]) { nodeEls[was].focus(); } }); }
  }
  function pin(id) {
    pinned = id;
    Object.keys(nodeEls).forEach(function (k) {
      nodeEls[k].classList.toggle("is-selected", k === id);
      nodeEls[k].setAttribute("aria-pressed", k === id ? "true" : "false");
    });
    showNode(id);
  }
  Object.keys(nodeEls).forEach(function (id) {
    var g = nodeEls[id];
    g.setAttribute("aria-pressed", "false");
    g.addEventListener("mouseenter", function () { showNode(id); });
    g.addEventListener("mouseleave", function () { showNode(pinned); });
    g.addEventListener("focus", function () { showNode(id); });
    g.addEventListener("blur", function () { if (!panel.contains(document.activeElement)) { showNode(pinned); } });
    g.addEventListener("click", function (e) { e.stopPropagation(); pin(pinned === id ? null : id); });
    g.addEventListener("keydown", function (e) {
      if (e.key === "Enter" || e.key === " ") { e.preventDefault(); pin(pinned === id ? null : id); }
      if (e.key === "Escape") { pin(null); }
    });
  });
  panel.addEventListener("click", function (e) { e.stopPropagation(); });
  document.addEventListener("click", function () { if (pinned) { pin(null); } });
  document.addEventListener("keydown", function (e) { if (e.key === "Escape" && pinned) { pin(null); } });
  window.addEventListener("resize", function () { if (!panel.hidden && pinned) { placePanel(pinned); } });

  /* ---------------------------------------------------------------- stepping + animation */
  var caption = document.getElementById("arch-caption");
  var progress = document.getElementById("arch-progress");
  var btnPlay = document.getElementById("arch-play");
  var btnPrev = document.getElementById("arch-prev");
  var btnNext = document.getElementById("arch-next");
  var btnReset = document.getElementById("arch-reset");
  var speedSel = document.getElementById("arch-speed");
  var motionNote = document.getElementById("arch-motion-note");

  var current = -1;
  var playing = false;
  var raf = 0;
  var stepStart = 0;
  var pausedAt = 0;
  var packets = [];
  var BASE_MS = 2300;
  var HOLD_MS = 500;

  if (progress) {
    STEPS.forEach(function () { progress.appendChild(document.createElement("span")); });
  }

  function speed() { return speedSel ? parseFloat(speedSel.value) || 1 : 1; }

  function clearPackets() {
    packets.forEach(function (p) { if (p.g.parentNode) { p.g.parentNode.removeChild(p.g); } });
    packets = [];
  }

  function makePackets(step) {
    clearPackets();
    step.chains.forEach(function (chain) {
      var segs = chain.map(function (id) { return { el: edgeEls[id], len: edgeEls[id].getTotalLength(), kind: EDGES.filter(function (e) { return e.id === id; })[0].kind }; });
      var total = segs.reduce(function (s, x) { return s + x.len; }, 0);
      var color = segs[0].kind === "user" ? "#C49BFF" : (segs[0].kind === "shadow" ? "#1AE9FC" : "#8F86FF");
      var g = el("g", { "class": "arch-packet" }, packetLayer);
      el("circle", { r: 11, fill: color, opacity: "0.22" }, g);
      el("circle", { r: 5.5, fill: color }, g);
      el("circle", { r: 2.2, fill: "#ffffff" }, g);
      packets.push({ g: g, segs: segs, total: total });
    });
  }

  function placePackets(frac) {
    var e = frac < 0.5 ? 2 * frac * frac : 1 - Math.pow(-2 * frac + 2, 2) / 2; // easeInOutQuad
    packets.forEach(function (p) {
      var d = e * p.total, i = 0;
      while (i < p.segs.length - 1 && d > p.segs[i].len) { d -= p.segs[i].len; i++; }
      var pt = p.segs[i].el.getPointAtLength(Math.min(d, p.segs[i].len));
      p.g.setAttribute("transform", "translate(" + pt.x + "," + pt.y + ")");
    });
  }

  function highlight(index) {
    var step = STEPS[index];
    var activeEdges = {};
    if (step) { step.chains.forEach(function (c) { c.forEach(function (id) { activeEdges[id] = true; }); }); }
    Object.keys(edgeEls).forEach(function (id) {
      edgeEls[id].classList.toggle("is-active", !!activeEdges[id]);
      edgeEls[id].classList.toggle("is-dim", !!step && !activeEdges[id]);
    });
    Object.keys(nodeEls).forEach(function (id) {
      var on = !!step && step.nodes.indexOf(id) >= 0;
      nodeEls[id].classList.toggle("is-active", on);
      nodeEls[id].classList.toggle("is-dim", !!step && !on);
    });
    if (progress) {
      Array.prototype.forEach.call(progress.children, function (s, i) {
        s.className = i < index ? "done" : (i === index ? "current" : "");
      });
    }
    if (caption) {
      if (!step) {
        caption.innerHTML = '<span class="step-count">Ready</span><p>Press <strong>Play</strong> to watch a request travel through UMBRA, or use <strong>Next</strong> to step through it. Select any component for details.</p>';
      } else {
        caption.innerHTML = '<span class="step-count">Step ' + (index + 1) + " of " + STEPS.length + "</span><p><strong>" + step.title + ".</strong> " + step.text + "</p>";
      }
    }
    if (btnPrev) { btnPrev.disabled = index <= 0; }
  }

  function goTo(index, animate) {
    current = index;
    highlight(index);
    clearPackets();
    if (index < 0) { return; }
    if (animate && !reduced()) {
      makePackets(STEPS[index]);
      placePackets(0);
      stepStart = performance.now();
      pausedAt = 0;
      cancelAnimationFrame(raf);
      raf = requestAnimationFrame(tick);
    }
  }

  function tick(now) {
    var dur = BASE_MS / speed();
    var frac = Math.min(1, (now - stepStart) / dur);
    placePackets(frac);
    if (frac < 1) { raf = requestAnimationFrame(tick); return; }
    if (playing) {
      if (now - stepStart >= dur + HOLD_MS / speed()) {
        var next = current + 1 >= STEPS.length ? 0 : current + 1;
        goTo(next, true);
        return;
      }
      raf = requestAnimationFrame(tick);
    }
  }

  function setPlaying(on) {
    playing = on && !reduced();
    stage.classList.toggle("is-playing", playing);
    if (btnPlay) {
      btnPlay.setAttribute("aria-pressed", playing ? "true" : "false");
      btnPlay.textContent = playing ? "❚❚ Pause" : "▶ Play";
      btnPlay.setAttribute("aria-label", playing ? "Pause animation" : "Play animation");
    }
    if (caption) { caption.setAttribute("aria-live", playing ? "off" : "polite"); }
    if (playing) {
      if (current < 0) { goTo(0, true); }
      else if (pausedAt) { stepStart = performance.now() - pausedAt; pausedAt = 0; cancelAnimationFrame(raf); raf = requestAnimationFrame(tick); }
      else { goTo(current, true); }
    } else {
      cancelAnimationFrame(raf);
      if (current >= 0 && packets.length) { pausedAt = performance.now() - stepStart; }
    }
  }

  if (btnPlay) { btnPlay.addEventListener("click", function () { setPlaying(!playing); }); }
  if (btnNext) { btnNext.addEventListener("click", function () { setPlaying(false); pausedAt = 0; goTo(current + 1 >= STEPS.length ? 0 : current + 1, true); }); }
  if (btnPrev) { btnPrev.addEventListener("click", function () { setPlaying(false); pausedAt = 0; goTo(Math.max(0, current - 1), true); }); }
  if (btnReset) { btnReset.addEventListener("click", function () { setPlaying(false); pausedAt = 0; goTo(-1, false); pin(null); }); }
  if (speedSel) {
    speedSel.addEventListener("change", function () {
      if (playing || packets.length) {
        // keep the packet where it is when the speed changes
        var now = performance.now();
        var fracDone = Math.min(1, (now - stepStart) / (BASE_MS / (parseFloat(speedSel.getAttribute("data-prev")) || 1)));
        stepStart = now - fracDone * (BASE_MS / speed());
      }
      speedSel.setAttribute("data-prev", speedSel.value);
    });
    speedSel.setAttribute("data-prev", speedSel.value);
  }

  function applyMotionPreference() {
    var r = reduced();
    if (btnPlay) {
      btnPlay.disabled = r;
      btnPlay.setAttribute("aria-disabled", r ? "true" : "false");
    }
    if (speedSel) { speedSel.disabled = r; }
    if (motionNote) { motionNote.hidden = !r; }
    if (r) { setPlaying(false); clearPackets(); }
  }
  if (window.UMBRA && window.UMBRA.onMotionChange) { window.UMBRA.onMotionChange(applyMotionPreference); }
  applyMotionPreference();
  goTo(-1, false);

  // Autoplay once the diagram scrolls into view (never with reduced motion); pause when it leaves.
  var autoplayed = false;
  if ("IntersectionObserver" in window) {
    new IntersectionObserver(function (entries) {
      var vis = entries[0].isIntersecting;
      if (vis && !autoplayed && !reduced()) { autoplayed = true; setPlaying(true); }
      else if (!vis && playing) { setPlaying(false); }
    }, { threshold: 0.35 }).observe(stage);
  }
  document.addEventListener("visibilitychange", function () { if (document.hidden && playing) { setPlaying(false); } });
})();
