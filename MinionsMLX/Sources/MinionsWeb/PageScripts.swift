// Scripts run in the loaded page (our own, no third-party code). Each returns a JSON string, so
// nothing but text crosses back from the page.

enum PageScripts {
    /// Readable markdown from the page's main content: headings, paragraphs, lists, links (made
    /// absolute), tables, preformatted text. Navigation, headers, footers, asides, forms, scripts,
    /// styles and hidden elements are left out. Capped at 200,000 characters.
    static let reader = #"""
        (() => {
          const SKIP = new Set(["SCRIPT","STYLE","NOSCRIPT","TEMPLATE","SVG","CANVAS","IFRAME","OBJECT",
            "EMBED","NAV","HEADER","FOOTER","ASIDE","FORM","BUTTON","SELECT","INPUT","TEXTAREA","DIALOG"]);
          const BLOCK = new Set(["P","DIV","SECTION","ARTICLE","MAIN","BLOCKQUOTE","FIGURE","FIGCAPTION",
            "DL","DT","DD","ADDRESS","DETAILS","SUMMARY","CENTER"]);
          const LIMIT = 200000;
          const root = document.querySelector("main, article, [role=main]") || document.body;
          if (!root) return JSON.stringify({ title: document.title || "", markdown: "" });
          const out = [];
          let size = 0;
          const push = (text) => { if (size < LIMIT) { out.push(text); size += text.length; } };
          const hidden = (el) => {
            if (el.hidden || el.getAttribute("aria-hidden") === "true") return true;
            const style = window.getComputedStyle ? getComputedStyle(el) : null;
            return !!style && (style.display === "none" || style.visibility === "hidden");
          };
          const inline = (node) => {
            if (node.nodeType === Node.TEXT_NODE) return node.nodeValue.replace(/\s+/g, " ");
            if (node.nodeType !== Node.ELEMENT_NODE) return "";
            const el = node;
            if (SKIP.has(el.tagName) || hidden(el)) return "";
            if (el.tagName === "BR") return "\n";
            if (el.tagName === "IMG") return el.alt ? el.alt : "";
            let text = "";
            for (const child of el.childNodes) text += inline(child);
            if (el.tagName === "A") {
              const href = el.getAttribute("href");
              const label = text.trim();
              if (href && label && !href.startsWith("#") && !/^(javascript|data|mailto):/i.test(href)) {
                try { return "[" + label + "](" + new URL(href, document.baseURI).href + ")"; } catch (e) {}
              }
            }
            if (el.tagName === "CODE") return "`" + text + "`";
            return text;
          };
          const clean = (text) => text.replace(/[ \t]+\n/g, "\n").replace(/\n{3,}/g, "\n\n").replace(/ {2,}/g, " ").trim();
          const block = (el) => {
            if (el.nodeType === Node.TEXT_NODE) {
              const text = el.nodeValue.replace(/\s+/g, " ").trim();
              if (text) push(text);
              return;
            }
            if (el.nodeType !== Node.ELEMENT_NODE || SKIP.has(el.tagName) || hidden(el)) return;
            const tag = el.tagName;
            const heading = /^H([1-6])$/.exec(tag);
            if (heading) { const t = clean(inline(el)); if (t) push("#".repeat(+heading[1]) + " " + t); return; }
            if (tag === "PRE") { push("```\n" + el.innerText.replace(/\n+$/, "") + "\n```"); return; }
            if (tag === "UL" || tag === "OL") {
              const items = [];
              let n = 1;
              for (const li of el.children) {
                if (li.tagName !== "LI" || hidden(li)) continue;
                const t = clean(inline(li));
                if (t) items.push((tag === "OL" ? (n++) + ". " : "- ") + t.replace(/\n+/g, " "));
              }
              if (items.length) push(items.join("\n"));
              return;
            }
            if (tag === "TABLE") {
              const rows = [];
              for (const tr of el.querySelectorAll("tr")) {
                const cells = [...tr.children].filter(c => c.tagName === "TD" || c.tagName === "TH")
                  .map(c => clean(inline(c)).replace(/\n+/g, " ").replace(/\|/g, "\\|"));
                if (cells.length) rows.push("| " + cells.join(" | ") + " |");
                if (rows.length === 1 && cells.length) rows.push("|" + cells.map(() => " --- ").join("|") + "|");
              }
              if (rows.length) push(rows.join("\n"));
              return;
            }
            // A container of blocks is walked; anything else is one paragraph of inline text.
            const hasBlocks = [...el.children].some(c => BLOCK.has(c.tagName) || /^H[1-6]$/.test(c.tagName)
              || ["UL","OL","TABLE","PRE"].includes(c.tagName));
            if (hasBlocks || el === root) { for (const child of el.childNodes) block(child); return; }
            const t = clean(inline(el));
            if (t) push(t);
          };
          block(root);
          let markdown = clean(out.join("\n\n"));
          if (markdown.length > LIMIT) markdown = markdown.slice(0, LIMIT);
          return JSON.stringify({ title: document.title || "", markdown });
        })()
        """#

    /// DuckDuckGo's HTML results: title, link (as written; unwrapped in Swift) and snippet of each
    /// organic result; ads left out. `blocked` when the page is a bot challenge instead.
    static let duckDuckGo = #"""
        (() => {
          const results = [];
          for (const r of document.querySelectorAll(".result")) {
            if (r.classList.contains("result--ad")) continue;
            const a = r.querySelector("a.result__a");
            if (!a) continue;
            const snippet = r.querySelector(".result__snippet");
            results.push({ title: (a.textContent || "").trim(), href: a.getAttribute("href") || "",
              snippet: snippet ? (snippet.textContent || "").trim() : "" });
          }
          const text = (document.body && document.body.innerText || "").toLowerCase();
          const blocked = results.length === 0 && (!!document.querySelector("#challenge-form, .anomaly-modal")
            || text.includes("unusual traffic") || text.includes("anomaly"));
          return JSON.stringify({ results, blocked });
        })()
        """#
}
