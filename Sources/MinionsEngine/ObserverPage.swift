import Foundation

/// The observer's served files (p7-observer, D-052). No inline script or style (the policy
/// forbids them); the script builds the page with `textContent` only.
enum ObserverPage {
    static func signIn(message: String?) -> String {
        let note = message.map { "<p class=\"note\">\(escape($0))</p>" } ?? ""
        return """
            <!doctype html>
            <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
            <title>MLX-Minions observer</title><link rel="stylesheet" href="/observer.css"></head>
            <body class="signin"><main>
            <h1>MLX-Minions observer</h1>
            <p>Enter the viewer code shown in MLX-Minions (Observer page).</p>
            \(note)
            <form method="post" action="/signin">
            <input name="code" autocomplete="off" autofocus maxlength="20" aria-label="Viewer code" placeholder="Viewer code">
            <button type="submit">Sign In</button>
            </form>
            <p class="small">You will see each task's progress and which agent runs it: no requests, answers or files.</p>
            </main></body></html>
            """
    }

    /// The signed-in page; `themes` are offered in the Theme menu (invalid ones left out).
    static func board(themes: [ObserverTheme], defaultTheme: String) -> String {
        let usable = valid(themes)
        let chosen = usable.contains { $0.id == defaultTheme } ? defaultTheme : usable[0].id
        let options = usable.map { "<option value=\"\($0.id)\">\(escape($0.name))</option>" }.joined()
        return
            boardTemplate
            .replacingOccurrences(of: "{{THEME}}", with: chosen)
            .replacingOccurrences(of: "{{THEMES}}", with: options)
    }

    static func valid(_ themes: [ObserverTheme]) -> [ObserverTheme] {
        let ok = themes.filter(\.isValid)
        return ok.isEmpty ? [.standard] : ok
    }

    private static let boardTemplate = """
        <!doctype html>
        <html lang="en" data-theme="{{THEME}}" data-mode="auto"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <title>MLX-Minions observer</title><link rel="stylesheet" href="/observer.css"></head>
        <body><header><h1>MLX-Minions</h1>
        <nav class="tabs" aria-label="View"><button id="tab-board" type="button">Board</button><button id="tab-map" type="button">Map</button></nav>
        <span id="status" class="status">Connecting…</span>
        <select id="layout" aria-label="Map layout" hidden><option value="columns">Columns</option><option value="orbit">Orbit</option><option value="noir">Noir</option><option value="transit">Transit</option></select>
        <select id="theme" aria-label="Theme">{{THEMES}}</select>
        <select id="mode" aria-label="Light or dark"><option value="auto">Auto</option><option value="light">Light</option><option value="dark">Dark</option></select>
        <select id="replay" aria-label="Replay a recording"><option value="">Live</option></select>
        <select id="speed" aria-label="Replay speed" hidden><option value="1">1×</option><option value="10" selected>10×</option><option value="60">60×</option><option value="300">300×</option></select>
        <button id="pause" type="button" hidden>Pause</button>
        <form method="post" action="/signout"><button type="submit">Sign Out</button></form></header>
        <section id="stats" class="stats" aria-label="Statistics"></section>
        <main id="board" class="board"></main>
        <main id="mapview" class="mapview" hidden>
        <div class="mapwrap"><div class="mapbar small"><span>Drag to move a node or the map · scroll to zoom</span><button id="zoomout" type="button" aria-label="Zoom out">−</button><button id="zoomlevel" type="button" aria-label="Fit the map">100%</button><button id="zoomin" type="button" aria-label="Zoom in">+</button><button id="mapreset" type="button">Reset Layout</button></div><svg id="map" viewBox="0 0 1000 560" role="img" aria-label="Map of the task queue, agents, tools, artifacts and you"></svg>
        <p class="small legend">Pulses show recorded events only. Tools are not named: the board never sees which tool ran.</p></div>
        <aside class="side"><div id="counters" class="counters"></div><h2>Activity</h2><ol id="feed" class="feed"></ol></aside>
        </main>
        <script src="/observer.js"></script></body></html>
        """

    /// The base stylesheet, then one block per valid theme: its light colours, its dark colours
    /// under Auto when the viewer's system is dark, and each forced by Light or Dark.
    static func css(themes: [ObserverTheme]) -> String {
        var out = baseCSS
        for theme in valid(themes) {
            let light = theme.light ?? theme.dark!
            let dark = theme.dark ?? theme.light!
            // A theme with one appearance keeps it in every mode (menus and scroll bars too).
            let lightScheme = theme.light == nil ? "dark" : "light"
            let darkScheme = theme.dark == nil ? "light" : "dark"
            let sel = "html[data-theme=\"\(theme.id)\"]"
            out += "\n\(sel) { color-scheme: \(lightScheme); \(vars(light)) }"
            out +=
                "\n@media (prefers-color-scheme: dark) { \(sel):not([data-mode=\"light\"]) { color-scheme: \(darkScheme); \(vars(dark)) } }"
            out += "\n\(sel)[data-mode=\"dark\"] { color-scheme: \(darkScheme); \(vars(dark)) }"
            out += "\n\(sel)[data-mode=\"light\"] { color-scheme: \(lightScheme); \(vars(light)) }"
        }
        return out + "\n"
    }

    private static func vars(_ p: ObserverTheme.Palette) -> String {
        let text = String(p.text.prefix(7))
        return
            "--bg: \(p.canvas); --card: \(p.surface); --line: \(p.stroke); --text: \(text); --muted: \(text)A6; --edge: \(text)33; --accent: \(p.accent);"
    }

    static let baseCSS = """
        :root { color-scheme: light dark; --bg: #f6f6f4; --card: #fff; --line: #ddd; --text: #222; --muted: #777; --accent: #2f6fdf;
          --queued: #8a8f98; --running: #2f6fdf; --waiting: #c78a00; --completed: #2e9d57; --failed: #d1453b; --cancelled: #9a9a9a;
          --tool: #7b4fd6; --artifact: #0e8f8f; --you: #c78a00; --edge: #c9c9c6; }
        @media (prefers-color-scheme: dark) { :root { --bg: #1d1e20; --card: #2a2b2e; --line: #3a3b3f; --text: #eee; --muted: #9a9a9a; --edge: #46474c; } }
        * { box-sizing: border-box; }
        [hidden] { display: none !important; }
        body { margin: 0; font: 14px -apple-system, system-ui, sans-serif; background: var(--bg); color: var(--text); }
        header { display: flex; align-items: center; gap: 12px; padding: 12px 16px; border-bottom: 1px solid var(--line); flex-wrap: wrap; }
        header h1 { font-size: 16px; margin: 0; }
        .tabs { display: flex; flex: 1; gap: 0; }
        .tabs button { border-radius: 0; } .tabs button:first-child { border-radius: 6px 0 0 6px; } .tabs button:last-child { border-radius: 0 6px 6px 0; border-left: 0; }
        .tabs button[aria-pressed="true"] { background: var(--accent); color: #fff; border-color: var(--accent); }
        .status { color: var(--muted); font-size: 12px; }
        .status.live { color: var(--completed); }
        select { font: inherit; padding: 3px 6px; border-radius: 6px; border: 1px solid var(--line); background: var(--card); color: var(--text); }
        button { font: inherit; padding: 4px 10px; border-radius: 6px; border: 1px solid var(--line); background: var(--card); color: var(--text); cursor: pointer; }
        .board { display: grid; grid-template-columns: repeat(6, minmax(140px, 1fr)); gap: 12px; padding: 16px; overflow-x: auto; }
        .column h2, .side h2 { font-size: 12px; text-transform: uppercase; letter-spacing: .04em; color: var(--muted); margin: 0 0 8px; }
        .card { background: var(--card); border: 1px solid var(--line); border-left: 4px solid var(--queued); border-radius: 6px; padding: 8px; margin-bottom: 8px; }
        .card .id { font-family: ui-monospace, monospace; font-size: 12px; }
        .card .meta { color: var(--muted); font-size: 11px; margin-top: 4px; }
        .card.running { border-left-color: var(--running); } .card.waiting { border-left-color: var(--waiting); }
        .card.completed { border-left-color: var(--completed); } .card.failed { border-left-color: var(--failed); }
        .card.cancelled { border-left-color: var(--cancelled); }
        .stats { display: flex; gap: 24px; padding: 12px 16px 0; flex-wrap: wrap; }
        .stat .value { font-size: 20px; font-weight: 600; }
        .stat .label { color: var(--muted); font-size: 11px; text-transform: uppercase; letter-spacing: .04em; }
        .mapview { display: grid; grid-template-columns: minmax(0, 1fr) 260px; gap: 16px; padding: 16px; }
        @media (max-width: 800px) { .mapview { grid-template-columns: 1fr; } }
        .mapwrap { background: var(--card); border: 1px solid var(--line); border-radius: 10px; padding: 8px; }
        #map { width: 100%; height: auto; display: block; touch-action: none; cursor: grab; user-select: none; }
        #map.dragging { cursor: grabbing; } #map .node { cursor: move; }
        .mapbar { display: flex; gap: 4px; align-items: center; justify-content: flex-end; margin: 0 4px 6px; }
        .mapbar span { margin-right: auto; color: var(--muted); }
        .mapbar button { min-width: 28px; }
        .legend { margin: 4px 8px; }
        #map .edge { stroke: var(--edge); stroke-width: 1.5; fill: none; transition: stroke .3s; }
        #map .edge.delegation { stroke-dasharray: 6 5; stroke: var(--muted); }
        #map .edge.hot { stroke: var(--running); stroke-width: 3; }
        #map .node circle { fill: var(--card); stroke: var(--line); stroke-width: 2; transition: stroke .3s, fill .3s; }
        #map .node text { fill: var(--text); font-size: 15px; text-anchor: middle; dominant-baseline: middle; }
        #map .node .sub { fill: var(--muted); font-size: 12px; }
        #map .node.agent text { font-size: 13px; } #map .node.agent .sub { font-size: 11px; }
        #map .node.service circle { stroke-width: 3; }
        #map .node.queue circle { stroke: var(--queued); } #map .node.tools circle { stroke: var(--tool); }
        #map .node.artifacts circle { stroke: var(--artifact); } #map .node.you circle { stroke: var(--you); }
        #map .node.agent.running circle { stroke: var(--running); } #map .node.agent.waiting circle { stroke: var(--waiting); }
        #map .node.flash-completed circle { fill: var(--completed); } #map .node.flash-failed circle { fill: var(--failed); }
        #map .node.flash-cancelled circle { fill: var(--cancelled); } #map .node.flash-waiting circle { fill: var(--waiting); }
        #map .node.flash-queued circle { fill: var(--queued); }
        #map .node text.label { paint-order: stroke; stroke: var(--card); stroke-width: 4px; stroke-linejoin: round; }
        #map .grid { stroke: var(--edge); stroke-width: 1; opacity: .35; }
        #map.layout-noir .edge { opacity: .3; transition: opacity .3s, stroke .3s; }
        #map.layout-noir .edge.hot { opacity: 1; stroke: var(--accent); stroke-width: 2.5; filter: drop-shadow(0 0 4px var(--accent)); }
        #map.layout-noir .node circle { stroke-width: 2; }
        #map.layout-noir .node.agent circle { fill: var(--muted); stroke: none; filter: drop-shadow(0 0 6px var(--muted)); }
        #map.layout-noir .node.agent.running circle { fill: var(--running); filter: drop-shadow(0 0 8px var(--running)); }
        #map.layout-noir .node.agent.waiting circle { fill: var(--waiting); filter: drop-shadow(0 0 8px var(--waiting)); }
        #map.layout-noir .node.tools circle { filter: drop-shadow(0 0 8px var(--tool)); }
        #map.layout-noir .node.artifacts circle { filter: drop-shadow(0 0 8px var(--artifact)); }
        #map.layout-noir .node.you circle { filter: drop-shadow(0 0 8px var(--you)); }
        #map.layout-noir .node.queue circle { filter: drop-shadow(0 0 8px var(--queued)); }
        #map.layout-noir .pulse { filter: drop-shadow(0 0 6px var(--text)); }
        #map.layout-transit .edge { stroke-width: 6; stroke-linecap: round; stroke-linejoin: round; opacity: .85; }
        #map.layout-transit .edge.to-queue { stroke: var(--queued); } #map.layout-transit .edge.to-tools { stroke: var(--tool); }
        #map.layout-transit .edge.to-artifacts { stroke: var(--artifact); } #map.layout-transit .edge.to-you { stroke: var(--you); }
        #map.layout-transit .edge.delegation { stroke: var(--muted); stroke-width: 3; stroke-dasharray: 1 7; }
        #map.layout-transit .edge.hot { opacity: 1; stroke-width: 9; }
        #map.layout-transit .node circle { fill: var(--card); stroke: var(--text); stroke-width: 3; }
        #map.layout-transit .node.service circle { stroke-width: 5; }
        #map.layout-transit .node.agent.running circle { stroke: var(--running); } #map.layout-transit .node.agent.waiting circle { stroke: var(--waiting); }
        #map.layout-transit .pulse { stroke: var(--card); stroke-width: 2; }
        #map .pulse { r: 7; } #map.layout-noir .pulse { r: 5; } #map .pulse.start { fill: var(--running); } #map .pulse.tool { fill: var(--tool); }
        #map .pulse.artifact { fill: var(--artifact); } #map .pulse.you { fill: var(--you); } #map .pulse.delegate { fill: var(--muted); }
        .counters { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; margin-bottom: 16px; }
        .feed { list-style: none; margin: 0; padding: 0; font-size: 12px; }
        .feed li { padding: 5px 0; border-bottom: 1px solid var(--line); display: flex; justify-content: space-between; gap: 8px; }
        .feed .when { color: var(--muted); white-space: nowrap; }
        .signin main { max-width: 360px; margin: 12vh auto; padding: 16px; }
        .signin input { font: inherit; width: 100%; padding: 8px; margin: 8px 0; border-radius: 6px; border: 1px solid var(--line); background: var(--card); color: var(--text); letter-spacing: .1em; }
        .note { color: var(--failed); } .small { color: var(--muted); font-size: 12px; }
        """

    static let js = """
        "use strict";
        const titles = { queued: "Queued", running: "Running", waiting: "Waiting", completed: "Completed", failed: "Failed", cancelled: "Cancelled" };
        const SVG = "http://www.w3.org/2000/svg";
        let cards = new Map();
        let columns = Object.keys(titles);
        const $ = id => document.getElementById(id);
        const board = $("board"), status = $("status"), statsEl = $("stats");
        let lastEvent = null;
        let replaying = false;
        const reduceMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;

        function ago(iso) {
          const s = Math.max(0, Math.round((Date.now() - Date.parse(iso)) / 1000));
          if (s < 60) return s + " s ago";
          if (s < 3600) return Math.round(s / 60) + " min ago";
          return Math.round(s / 3600) + " h ago";
        }
        function minutes(ms) {
          if (ms < 60000) return Math.round(ms / 1000) + " s";
          if (ms < 3600000) return Math.round(ms / 60000) + " min";
          return (ms / 3600000).toFixed(1) + " h";
        }
        function el(tag, cls, text) {
          const e = document.createElement(tag);
          if (cls) e.className = cls;
          if (text !== undefined) e.textContent = text;
          return e;
        }
        // D-061: the agent's name when the app shares names, else its letter. Text only, never markup.
        function who(card) { return card.agentName || ("Agent " + card.agent); }
        function nameOf(letter) {
          for (const c of cards.values()) if (c.agent === letter && c.agentName) return c.agentName;
          return "Agent " + letter;
        }
        function short(text, max) { return text.length > max ? text.slice(0, max - 1) + "…" : text; }
        function stat(label, value) {
          const div = el("div", "stat");
          div.append(el("div", "value", value), el("div", "label", label));
          return div;
        }

        // ---- Board ----
        function renderStats() {
          const day = Date.now() - 86400000;
          const finished = [...cards.values()].filter(c =>
            ["completed", "failed", "cancelled"].includes(c.column) && Date.parse(c.updated) >= day);
          const done = finished.filter(c => c.column === "completed").length;
          const failed = finished.filter(c => c.column === "failed").length;
          const times = finished.map(c => Date.parse(c.updated) - Date.parse(c.created)).sort((a, b) => a - b);
          const median = times.length ? times[Math.floor(times.length / 2)] : null;
          const tokens = finished.reduce((n, c) => n + c.tokens, 0);
          const active = [...cards.values()].filter(c => ["queued", "running", "waiting"].includes(c.column)).length;
          statsEl.textContent = "";
          statsEl.append(
            stat("Active now", String(active)),
            stat("Finished (24 h)", String(finished.length)),
            stat("Success (24 h)", done + failed ? Math.round(100 * done / (done + failed)) + "%" : "–"),
            stat("Median time", median === null ? "–" : minutes(median)),
            stat("Tokens (24 h)", tokens.toLocaleString()));
        }

        function renderBoard() {
          renderStats();
          board.textContent = "";
          for (const column of columns) {
            const section = el("section", "column");
            const inColumn = [...cards.values()].filter(c => c.column === column)
              .sort((a, b) => Date.parse(b.updated) - Date.parse(a.updated));
            section.appendChild(el("h2", null, (titles[column] || column) + " · " + inColumn.length));
            for (const card of inColumn.slice(0, 50)) {
              const div = el("div", "card " + column);
              div.append(
                el("div", "id", "Task " + card.id.slice(0, 8) + " · " + who(card) + (card.parent ? " (subtask)" : "")),
                el("div", "meta", card.event + " · " + card.toolCalls + " tools · " + card.tokens + " tokens · " + ago(card.updated)));
              section.appendChild(div);
            }
            board.appendChild(section);
          }
        }

        // ---- Map ----
        const svg = $("map");
        const MAX_AGENTS = 8;
        let positions = {};
        let feed = [];
        // UAT 26 Nov: zoom and pan move the viewBox; dragged nodes are kept per layout in this
        // browser (nothing goes back to the Mac).
        let vb = { x: 0, y: 0, w: 1000, h: 560 };
        let moves = {};
        let drag = null;

        function agentOrder(a, b) { return a.length - b.length || (a < b ? -1 : a > b ? 1 : 0); }
        function agentsSeen() { return [...new Set([...cards.values()].map(c => c.agent))].sort(agentOrder); }
        function shownAgents() { const all = agentsSeen(); return { shown: all.slice(0, MAX_AGENTS), more: Math.max(0, all.length - MAX_AGENTS) }; }
        function nodeFor(agent) { return positions["agent:" + agent] ? "agent:" + agent : "more"; }

        function mode() { return $("layout").value; }
        // Two layouts draw small stations with their labels outside; two draw big labelled circles.
        function outside() { return mode() === "noir" || mode() === "transit"; }

        function layout(shown, more) {
          const p = {};
          const list = more ? [...shown.map(a => "agent:" + a), "more"] : shown.map(a => "agent:" + a);
          const n = list.length;
          switch (mode()) {
            case "orbit":
              p.queue = { x: 500, y: 280 };
              list.forEach((id, i) => {
                const t = -Math.PI / 2 + 2 * Math.PI * i / Math.max(1, n);
                p[id] = { x: 500 + 190 * Math.cos(t), y: 280 + 190 * Math.sin(t) };
              });
              p.tools = { x: 120, y: 90 }; p.artifacts = { x: 880, y: 90 }; p.you = { x: 880, y: 470 };
              break;
            case "noir":
              // Agents scattered across the middle like cities on a night map (fixed, not random).
              p.queue = { x: 110, y: 300 };
              list.forEach((id, i) => {
                const x = n === 1 ? 480 : 300 + 380 * i / (n - 1);
                const y = 300 + (i % 2 ? 1 : -1) * (70 + 45 * ((i * 7) % 3));
                p[id] = { x, y };
              });
              p.tools = { x: 870, y: 110 }; p.artifacts = { x: 900, y: 300 }; p.you = { x: 870, y: 490 };
              break;
            case "transit": {
              p.queue = { x: 90, y: 280 };
              const gap = Math.min(100, 440 / Math.max(1, n - 1));
              const top = 280 - gap * (n - 1) / 2;
              list.forEach((id, i) => { p[id] = { x: 400, y: top + gap * i }; });
              p.tools = { x: 870, y: 110 }; p.artifacts = { x: 870, y: 280 }; p.you = { x: 870, y: 450 };
              break;
            }
            default: {
              p.queue = { x: 110, y: 280 };
              const gap = Math.min(110, 440 / Math.max(1, n - 1));
              const top = 280 - gap * (n - 1) / 2;
              list.forEach((id, i) => { p[id] = { x: 500, y: top + gap * i }; });
              p.tools = { x: 880, y: 120 }; p.artifacts = { x: 880, y: 280 }; p.you = { x: 880, y: 440 };
            }
          }
          return p;
        }

        function svgEl(tag, attrs, cls) {
          const e = document.createElementNS(SVG, tag);
          for (const [k, v] of Object.entries(attrs)) e.setAttribute(k, String(v));
          if (cls) e.setAttribute("class", cls);
          return e;
        }
        function edgeId(a, b) { return "edge-" + [a, b].sort().join("--").replace(/[^a-zA-Z0-9-]/g, "_"); }
        function curve(a, b) {
          const p = positions[a], q = positions[b];
          const bow = mode() === "orbit" ? 0.35 : 0;
          const mx = (p.x + q.x) / 2 - (bow ? (p.y - q.y) * bow : 70 + Math.abs(p.y - q.y) * 0.25);
          const my = (p.y + q.y) / 2 + (bow ? (p.x - q.x) * bow : 0);
          return { p, q, c: { x: mx, y: my } };
        }

        // An edge's shape in this layout, drawn from `a` to `b` (pulses run it either way).
        const lane = { tools: -7, artifacts: 0, you: 7, queue: 0 };
        function edgePath(a, b, delegation) {
          const p = positions[a], q = positions[b], m = mode();
          const P = (x, y) => Math.round(x) + " " + Math.round(y);
          if (delegation) {
            if (m === "transit") {
              const x = Math.min(p.x, q.x) - 46;
              return "M" + P(p.x, p.y) + " H" + Math.round(x) + " V" + Math.round(q.y) + " H" + Math.round(q.x);
            }
            const c = curve(a, b).c;
            return "M" + P(p.x, p.y) + " Q" + P(c.x, c.y) + " " + P(q.x, q.y);
          }
          if (m === "noir") {
            const d = Math.hypot(q.x - p.x, q.y - p.y);
            return "M" + P(p.x, p.y) + " Q" + P((p.x + q.x) / 2, (p.y + q.y) / 2 - d * 0.28) + " " + P(q.x, q.y);
          }
          if (m === "transit") {
            const dy = Math.abs(q.y - p.y), dx = Math.abs(q.x - p.x);
            if (dy < 1 || dx <= dy) return "M" + P(p.x, p.y) + " L" + P(q.x, q.y);
            // Queue lines turn 45° near the queue; service lines run level from the agent (each
            // service on its own lane, like parallel metro lines) and turn into the interchange.
            if (a === "queue") {
              const turn = p.x + dy;
              return "M" + P(p.x, p.y) + " L" + P(turn, q.y) + " H" + Math.round(q.x);
            }
            const y = p.y + (lane[b] || 0);
            return "M" + P(p.x, p.y) + " V" + Math.round(y) + " H" + Math.round(q.x - Math.abs(q.y - y)) + " L" + P(q.x, q.y);
          }
          return "M" + P(p.x, p.y) + " L" + P(q.x, q.y);
        }

        function edge(a, b, cls, delegation) {
          return svgEl("path", { id: edgeId(a, b), d: edgePath(a, b, delegation), "data-from": a }, cls);
        }

        function movesKey() { return "observer.moves." + mode(); }
        function loadMoves() {
          moves = {};
          try {
            const saved = JSON.parse(localStorage.getItem(movesKey()) || "{}");
            for (const [k, v] of Object.entries(saved)) {
              if (Array.isArray(v) && v.length === 2 && v.every(Number.isFinite)) moves[k] = { x: v[0], y: v[1] };
            }
          } catch (e) {}
        }
        function saveMoves() {
          try {
            const out = {};
            for (const [k, v] of Object.entries(moves)) out[k] = [v.x, v.y];
            localStorage.setItem(movesKey(), JSON.stringify(out));
          } catch (e) {}
        }
        function applyView() {
          svg.setAttribute("viewBox", [vb.x, vb.y, vb.w, vb.h].join(" "));
          $("zoomlevel").textContent = Math.round(100000 / vb.w) + "%";
        }
        function svgPoint(evt) {
          const m = svg.getScreenCTM();
          if (!m) return { x: vb.x + vb.w / 2, y: vb.y + vb.h / 2 };
          const p = new DOMPoint(evt.clientX, evt.clientY).matrixTransform(m.inverse());
          return { x: p.x, y: p.y };
        }
        function zoomBy(factor, at) {
          const w = Math.min(2500, Math.max(250, vb.w / factor));
          const k = w / vb.w;
          const c = at || { x: vb.x + vb.w / 2, y: vb.y + vb.h / 2 };
          vb = { x: c.x - (c.x - vb.x) * k, y: c.y - (c.y - vb.y) * k, w: w, h: vb.h * k };
          applyView();
        }
        function clamp(v, lo, hi) { return Math.min(hi, Math.max(lo, v)); }
        svg.addEventListener("wheel", e => { e.preventDefault(); zoomBy(e.deltaY < 0 ? 1.1 : 1 / 1.1, svgPoint(e)); }, { passive: false });
        svg.addEventListener("pointerdown", e => {
          const g = e.target.closest && e.target.closest(".node");
          const id = g && g.getAttribute("data-node");
          const p = svgPoint(e);
          drag = id && positions[id] ? { node: id, dx: positions[id].x - p.x, dy: positions[id].y - p.y }
            : { cx: e.clientX, cy: e.clientY, x: vb.x, y: vb.y };
          svg.setPointerCapture(e.pointerId);
          svg.classList.add("dragging");
        });
        svg.addEventListener("pointermove", e => {
          if (!drag) return;
          if (drag.node) {
            const p = svgPoint(e);
            moves[drag.node] = { x: clamp(p.x + drag.dx, -500, 1500), y: clamp(p.y + drag.dy, -280, 840) };
            drawMap();
          } else {
            const scale = vb.w / Math.max(1, svg.clientWidth);
            vb.x = drag.x - (e.clientX - drag.cx) * scale;
            vb.y = drag.y - (e.clientY - drag.cy) * scale;
            applyView();
          }
        });
        const endDrag = () => { if (drag && drag.node) saveMoves(); drag = null; svg.classList.remove("dragging"); };
        svg.addEventListener("pointerup", endDrag);
        svg.addEventListener("pointercancel", endDrag);
        $("zoomin").addEventListener("click", () => zoomBy(1.25));
        $("zoomout").addEventListener("click", () => zoomBy(1 / 1.25));
        $("zoomlevel").addEventListener("click", () => { vb = { x: 0, y: 0, w: 1000, h: 560 }; applyView(); });
        $("mapreset").addEventListener("click", () => {
          moves = {}; saveMoves(); vb = { x: 0, y: 0, w: 1000, h: 560 }; applyView(); drawMap();
        });

        function drawMap() {
          const { shown, more } = shownAgents();
          positions = layout(shown, more);
          for (const [id, p] of Object.entries(moves)) if (positions[id]) positions[id] = { x: p.x, y: p.y };
          svg.textContent = "";
          svg.setAttribute("class", "layout-" + mode());
          if (mode() === "noir") {
            // A faint grid, like the night map behind an attack map.
            for (let x = 40; x < 1000; x += 40) svg.appendChild(svgEl("line", { x1: x, y1: 0, x2: x, y2: 560 }, "grid"));
            for (let y = 40; y < 560; y += 40) svg.appendChild(svgEl("line", { x1: 0, y1: y, x2: 1000, y2: y }, "grid"));
          }
          const agents = Object.keys(positions).filter(k => k.startsWith("agent:") || k === "more");
          for (const a of agents) svg.appendChild(edge("queue", a, "edge to-queue", false));
          for (const target of ["tools", "artifacts", "you"]) {
            for (const a of agents) svg.appendChild(edge(a, target, "edge to-" + target, false));
          }
          for (const pair of delegations()) svg.appendChild(edge(pair[0], pair[1], "edge delegation", true));
          const node = (id, label, sub, cls, r) => {
            const g = svgEl("g", { id: "node-" + id.replace(/[^a-zA-Z0-9-]/g, "_"), "data-node": id }, "node " + cls);
            const pos = positions[id];
            g.append(svgEl("circle", { cx: pos.x, cy: pos.y, r: r }));
            const title = svgEl("title", {}); title.textContent = label; g.append(title);
            const out = outside();
            const max = out ? 18 : Math.max(6, Math.floor(r / (cls.includes("agent") ? 3.2 : 3.6)));
            const ty = out ? pos.y + r + 13 : pos.y - (sub ? 7 : 0);
            const t = svgEl("text", { x: pos.x, y: ty }, out ? "label" : null); t.textContent = short(label, max); g.append(t);
            if (sub) { const s2 = svgEl("text", { x: pos.x, y: out ? ty + 14 : pos.y + 12 }, "sub"); s2.textContent = sub; g.append(s2); }
            svg.appendChild(g);
          };
          const all = [...cards.values()];
          const queued = all.filter(c => c.column === "queued").length;
          // Agent circles shrink when many share the column, so neighbours never overlap.
          const ids = shown.map(a => "agent:" + a).concat(more ? ["more"] : []);
          let spacing = 200;
          for (let i = 1; i < ids.length; i++) {
            const p = positions[ids[i - 1]], q = positions[ids[i]];
            spacing = Math.min(spacing, Math.hypot(p.x - q.x, p.y - q.y));
          }
          const out = outside();
          const agentR = out ? 9 : Math.max(22, Math.min(40, spacing / 2 - 4));
          node("queue", "Queue", queued + " waiting", "service queue", out ? 15 : 52);
          for (const a of shown) {
            const mine = all.filter(c => c.agent === a);
            const running = mine.filter(c => c.column === "running").length;
            const waiting = mine.filter(c => c.column === "waiting").length;
            const state = running ? "running" : waiting ? "waiting" : "idle";
            node("agent:" + a, nameOf(a), running ? running + " running" : waiting ? "waiting" : "idle", "agent " + state, agentR);
          }
          if (more) node("more", "+" + more + " more", "", "agent", agentR);
          const serviceR = out ? 14 : 44;
          node("tools", "Tools", "", "service tools", serviceR);
          node("artifacts", "Artifacts", "", "service artifacts", serviceR);
          node("you", "You", "", "service you", serviceR);
        }

        function delegations() {
          const pairs = new Set();
          for (const c of cards.values()) {
            const parent = c.parent && cards.get(c.parent);
            if (!parent) continue;
            const a = nodeFor(parent.agent), b = nodeFor(c.agent);
            if (a !== b) pairs.add(a + "|" + b);
          }
          return [...pairs].map(s => s.split("|"));
        }

        function flash(id, cls) {
          const g = $("node-" + id.replace(/[^a-zA-Z0-9-]/g, "_"));
          if (!g) return;
          g.classList.add("flash-" + cls);
          setTimeout(() => g.classList.remove("flash-" + cls), 900);
        }

        function pulse(from, to, cls) {
          if (!positions[from] || !positions[to] || from === to) return;
          const edge = $(edgeId(from, to));
          if (reduceMotion || document.hidden) {
            if (edge) { edge.classList.add("hot"); setTimeout(() => edge.classList.remove("hot"), 900); }
            flash(to, cls === "start" ? "queued" : "waiting");
            return;
          }
          if (!edge) return;
          // Along the edge's own shape, in the direction of the event.
          const total = edge.getTotalLength();
          const forward = edge.getAttribute("data-from") === from;
          const p = positions[from];
          const dot = svgEl("circle", { cx: p.x, cy: p.y, r: mode() === "noir" ? 5 : 7 }, "pulse " + cls);
          svg.appendChild(dot);
          if (mode() === "noir") edge.classList.add("hot");
          const start = performance.now(), length = mode() === "transit" ? 1200 : 900;
          // A hidden pane can stop animation frames without saying so: never leave a dot behind.
          setTimeout(() => { dot.remove(); edge.classList.remove("hot"); }, length + 800);
          function step(now) {
            const t = Math.min(1, (now - start) / length);
            const at = edge.getPointAtLength((forward ? t : 1 - t) * total);
            dot.setAttribute("cx", String(at.x)); dot.setAttribute("cy", String(at.y));
            if (t < 1) requestAnimationFrame(step);
            else { dot.remove(); if (mode() === "noir") setTimeout(() => edge.classList.remove("hot"), 400); }
          }
          requestAnimationFrame(step);
        }

        const labels = { queued: "queued", started: "started", tool: "tool call", toolResult: "tool result",
          resumed: "resumed", interrupted: "interrupted", artifactStaged: "artifact staged", applied: "changes applied",
          followUp: "follow-up", question: "asked you", answered: "you answered" };

        function describe(card) {
          if (card.event === "finished") return card.column;
          if (card.event === "waiting") return card.waitingOn === "user" ? "waiting for you" : "waiting for the model";
          return labels[card.event] || card.event;
        }

        // One recorded event → at most one pulse or flash. Nothing is drawn that wasn't recorded.
        function animate(card) {
          const agent = nodeFor(card.agent);
          switch (card.event) {
            case "queued": {
              const parent = card.parent && cards.get(card.parent);
              if (parent && nodeFor(parent.agent) !== agent) pulse(nodeFor(parent.agent), agent, "delegate");
              else flash("queue", "queued");
              break;
            }
            case "started": case "resumed": case "followUp": pulse("queue", agent, "start"); break;
            case "tool": pulse(agent, "tools", "tool"); break;
            case "toolResult": pulse("tools", agent, "tool"); break;
            case "waiting": if (card.waitingOn === "user") pulse(agent, "you", "you"); else flash(agent, "waiting"); break;
            case "question": pulse(agent, "you", "you"); break;
            case "answered": pulse("you", agent, "you"); break;
            case "artifactStaged": pulse(agent, "artifacts", "artifact"); break;
            case "applied": pulse("artifacts", "you", "artifact"); break;
            case "finished": flash(agent, card.column); break;
            case "interrupted": flash(agent, "failed"); break;
          }
        }

        function renderSide() {
          const all = [...cards.values()];
          const counters = $("counters");
          counters.textContent = "";
          counters.append(
            stat("Queued", String(all.filter(c => c.column === "queued").length)),
            stat("Running", String(all.filter(c => c.column === "running").length)),
            stat("Waiting", String(all.filter(c => c.column === "waiting").length)),
            stat("Tool calls", all.reduce((n, c) => n + c.toolCalls, 0).toLocaleString()),
            stat("Agents", String(agentsSeen().length)),
            stat("Delegated", String(all.filter(c => c.parent).length)));
          const list = $("feed");
          list.textContent = "";
          for (const item of feed) {
            const li = el("li");
            li.append(el("span", null, item.who + " · " + item.text), el("span", "when", item.when));
            list.appendChild(li);
          }
        }

        // ---- Shared ----
        let drawQueued = false;
        function render() {
          if (drawQueued) return;
          drawQueued = true;
          requestAnimationFrame(() => {
            drawQueued = false;
            if (view() === "map") { drawMap(); renderSide(); } else renderBoard();
          });
        }
        function receive(card, whenText) {
          const known = new Set(agentsSeen());
          cards.set(card.id, card);
          feed.unshift({ who: who(card), text: describe(card), when: whenText || new Date(card.updated).toLocaleTimeString() });
          feed = feed.slice(0, 14);
          if (view() !== "map") { render(); return; }
          if (!known.has(card.agent) || (card.parent && card.event === "queued")) drawMap();
          else refreshNodes();
          renderSide();
          animate(card);
        }
        // Updates node labels without redrawing, so running pulses keep moving.
        function refreshNodes() {
          const before = svg.querySelectorAll(".pulse").length;
          if (before === 0) { drawMap(); return; }
          const all = [...cards.values()];
          const queueSub = $("node-queue") && $("node-queue").querySelector(".sub");
          if (queueSub) queueSub.textContent = all.filter(c => c.column === "queued").length + " waiting";
          for (const a of shownAgents().shown) {
            const g = $("node-" + ("agent:" + a).replace(/[^a-zA-Z0-9-]/g, "_"));
            if (!g) continue;
            const mine = all.filter(c => c.agent === a);
            const running = mine.filter(c => c.column === "running").length;
            const waiting = mine.filter(c => c.column === "waiting").length;
            g.setAttribute("class", "node agent " + (running ? "running" : waiting ? "waiting" : "idle"));
            const sub = g.querySelector(".sub");
            if (sub) sub.textContent = running ? running + " running" : waiting ? "waiting" : "idle";
          }
        }

        function view() { return location.hash === "#map" ? "map" : "board"; }
        function showView() {
          const map = view() === "map";
          $("board").hidden = map; $("stats").hidden = map; $("mapview").hidden = !map; $("layout").hidden = !map;
          $("tab-board").setAttribute("aria-pressed", String(!map));
          $("tab-map").setAttribute("aria-pressed", String(map));
          if (map) { drawMap(); renderSide(); } else renderBoard();
        }
        $("tab-board").addEventListener("click", () => { location.hash = "#board"; });
        $("tab-map").addEventListener("click", () => { location.hash = "#map"; });
        $("layout").addEventListener("change", () => { try { localStorage.setItem("observer.layout", $("layout").value); } catch (e) {} loadMoves(); drawMap(); });
        try { const saved = localStorage.getItem("observer.layout"); if (["columns", "orbit", "noir", "transit"].includes(saved)) $("layout").value = saved; } catch (e) {}
        loadMoves();
        window.addEventListener("hashchange", showView);

        // p7-themes: theme and mode are this viewer's own choice, kept in this browser only.
        const root = document.documentElement;
        function look(key, select, attr, allowed) {
          try { const saved = localStorage.getItem(key); if (saved && allowed(saved)) select.value = saved; } catch (e) {}
          if (!allowed(select.value)) select.value = root.getAttribute(attr);
          root.setAttribute(attr, select.value);
          select.addEventListener("change", () => {
            root.setAttribute(attr, select.value);
            try { localStorage.setItem(key, select.value); } catch (e) {}
          });
        }
        const themeIDs = new Set([...$("theme").options].map(o => o.value));
        $("theme").value = root.getAttribute("data-theme");
        look("observer.theme", $("theme"), "data-theme", v => themeIDs.has(v));
        look("observer.mode", $("mode"), "data-mode", v => v === "auto" || v === "light" || v === "dark");

        function connect() {
          const source = new EventSource("/events");
          source.addEventListener("snapshot", e => {
            if (replaying) return;
            const snap = JSON.parse(e.data);
            columns = snap.columns;
            cards = new Map(snap.cards.map(c => [c.id, c]));
            lastEvent = Date.now();
            render();
          });
          source.addEventListener("card", e => {
            if (replaying) return;
            lastEvent = Date.now();
            receive(JSON.parse(e.data));
          });
          source.addEventListener("ping", () => { lastEvent = Date.now(); });
          source.onopen = () => { status.textContent = "Live"; status.className = "status live"; };
          source.onerror = () => {
            status.textContent = "Reconnecting…"; status.className = "status";
            if (source.readyState === EventSource.CLOSED) { setTimeout(() => location.reload(), 3000); }
          };
        }

        // ---- Replay: real event timing, sped up; idle gaps capped at 2 s of playback ----
        const replaySelect = $("replay"), speedSelect = $("speed"), pauseButton = $("pause");
        let paused = false;
        pauseButton.addEventListener("click", () => { paused = !paused; pauseButton.textContent = paused ? "Play" : "Pause"; });

        // UAT 25 Nov: a recording shared while the page was open never appeared. The list is
        // refreshed when the menu is opened and every 30 s, keeping Live and the current choice.
        async function loadRecordings() {
          const response = await fetch("/recordings");
          if (!response.ok) return;
          const list = await response.json();
          const chosen = replaySelect.value;
          for (const option of [...replaySelect.options]) if (option.value) option.remove();
          for (const rec of list) {
            const option = el("option", null, "Replay: " + rec.name + " (" + rec.frames + " events)");
            option.value = rec.id;
            replaySelect.appendChild(option);
          }
          if ([...replaySelect.options].some(o => o.value === chosen)) replaySelect.value = chosen;
        }
        replaySelect.addEventListener("focus", () => { loadRecordings(); });
        replaySelect.addEventListener("mousedown", () => { loadRecordings(); });
        setInterval(() => { if (!document.hidden) loadRecordings(); }, 30000);

        const wait = ms => new Promise(done => setTimeout(done, ms));
        replaySelect.addEventListener("change", async () => {
          const id = replaySelect.value;
          if (!id) { replaying = false; location.reload(); return; }
          const response = await fetch("/recordings/" + encodeURIComponent(id));
          if (!response.ok) return;
          const replay = await response.json();
          replaying = true; paused = false;
          speedSelect.hidden = false; pauseButton.hidden = false; pauseButton.textContent = "Pause";
          cards = new Map(); feed = [];
          render();
          let previous = null;
          for (const card of replay.frames) {
            const at = Date.parse(card.updated);
            if (previous !== null) {
              let gap = Math.min(2000, Math.max(0, (at - previous) / Number(speedSelect.value)));
              while (gap > 0) { if (replaySelect.value !== id) return; const slice = Math.min(gap, 100); await wait(slice); if (!paused) gap -= slice; }
            }
            while (paused) { if (replaySelect.value !== id) return; await wait(100); }
            if (replaySelect.value !== id) return;
            previous = at;
            status.textContent = "Replay · " + speedSelect.value + "× · " + new Date(at).toLocaleString();
            status.className = "status";
            receive(card, new Date(at).toLocaleTimeString());
          }
          status.textContent = "Replay finished · choose Live to return";
        });

        setInterval(() => {
          if (!replaying && lastEvent && status.className.includes("live")) {
            status.textContent = "Live · last event " + Math.round((Date.now() - lastEvent) / 1000) + " s ago";
          }
          if (view() !== "map") render();
        }, 15000);
        showView();
        connect();
        loadRecordings();
        """

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
