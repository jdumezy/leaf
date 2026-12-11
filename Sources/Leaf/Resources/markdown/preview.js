(() => {
    "use strict";
    const main = document.querySelector("main");
    const appearance = matchMedia("(prefers-color-scheme: dark)");
    const originals = new WeakMap();
    let mermaidLoad;
    let diagramQueue = Promise.resolve();
    let diagramVersion = 0;
    let diagrams = new Map();

    function imageURL(raw, remote) {
        if (!raw || /[\\\u0000-\u001f]/.test(raw) || raw.startsWith("//")) return null;
        if (/^https?:\/\//i.test(raw)) return remote ? raw : null;
        if (/^data:image\//i.test(raw)) return raw;
        if (/^[a-z][a-z\d+.-]*:/i.test(raw) || raw.startsWith("/")) return null;
        return "leaf-image://project/image?path=" + encodeURIComponent(raw);
    }

    function images(root, remote) {
        for (const el of [root, ...root.querySelectorAll("img,source")].filter(el => el.matches("img,source"))) {
            const raw = el.dataset.src || "";
            const src = imageURL(raw, remote);
            if (src) el.src = src;
            const candidates = [];
            let blocked = "";
            for (const [url, scale] of JSON.parse(el.dataset.srcset || "[]")) {
                const src = imageURL(url, remote);
                if (src) candidates.push(src + (scale ? " " + scale : ""));
                else if (/^https?:\/\//i.test(url)) blocked = url;
            }
            if (candidates.length) el.srcset = candidates.join(", ");
            if (!remote && !src && !candidates.length && el.tagName === "IMG") {
                const sources = [...(el.closest("picture")?.querySelectorAll("source") || [])]
                    .filter(source => !source.media || matchMedia(source.media).matches);
                if (sources.some(source => source.srcset)) continue;
                const alternate = sources.flatMap(source => JSON.parse(source.dataset.srcset || "[]"))
                    .map(candidate => candidate[0]).find(url => /^https?:\/\//i.test(url));
                const url = /^https?:\/\//i.test(raw) ? raw : blocked || alternate;
                if (!url) continue;
                let host;
                try { host = new URL(url).host; } catch { continue; }
                const label = document.createElement("span");
                label.className = "remote-image";
                label.textContent = [el.alt, host].filter(Boolean).join(" · ");
                el.hidden = true;
                el.after(label);
            }
        }
    }

    function typeset(root, remote) {
        images(root, remote);
        for (const math of [root, ...root.querySelectorAll(".math")]) {
            if (math.matches(".math") && window.katex) {
                window.katex.render(math.textContent, math, {
                    displayMode: math.dataset.display === "true", throwOnError: false, trust: false
                });
            }
        }
    }

    function loadMermaid() {
        if (!mermaidLoad) {
            mermaidLoad = new Promise(resolve => {
                const script = document.createElement("script");
                script.src = "/mermaid/mermaid.min.js";
                script.onload = () => resolve(globalThis.mermaid);
                script.onerror = () => resolve(null);
                document.head.append(script);
            });
        }
        return mermaidLoad;
    }

    function renderDiagrams() {
        const version = ++diagramVersion;
        diagramQueue = diagramQueue.catch(() => {}).then(async () => {
            if (version !== diagramVersion) return;
            const blocks = main.querySelectorAll("pre > code.language-mermaid");
            if (!blocks.length) {
                diagrams.clear();
                return;
            }
            const mermaid = await loadMermaid();
            if (version !== diagramVersion) return;
            const next = new Map(), todo = [];
            for (const code of blocks) {
                const pre = code.parentElement;
                if (!mermaid) {
                    if (!pre.querySelector(".mermaid-caption")) {
                        const caption = document.createElement("small");
                        caption.className = "mermaid-caption";
                        caption.textContent = "Mermaid not installed";
                        pre.prepend(caption);
                    }
                    continue;
                }
                const text = code.textContent;
                const key = appearance.matches + ":" + text;
                let box = pre.querySelector(".mermaid");
                if (!box || box.dataset.key !== key) {
                    box?.remove();
                    // Move a detached rendered node when its surrounding paragraph or list changed.
                    box = diagrams.get(key)?.find(el => !el.isConnected);
                    if (!box) {
                        box = document.createElement("div");
                        box.className = "mermaid";
                        box.dataset.key = key;
                        box.textContent = text;
                        todo.push(box);
                    }
                    code.hidden = true;
                    pre.append(box);
                }
                if (!next.has(key)) next.set(key, []);
                next.get(key).push(box);
            }
            diagrams = next;
            if (todo.length) {
                mermaid.initialize({startOnLoad: false, theme: appearance.matches ? "dark" : "default", securityLevel: "strict"});
                try { await mermaid.run({nodes: todo, suppressErrors: true}); } catch {}
            }
        });
    }

    appearance.addEventListener("change", renderDiagrams);

    let scrollFrame = 0;
    window.addEventListener("scroll", () => {
        if (scrollFrame) return;
        scrollFrame = requestAnimationFrame(() => {
            scrollFrame = 0;
            window.webkit.messageHandlers.position.postMessage(window.scrollY);
        });
    }, {passive: true});

    window.leafUpdate = (html, remote, initialY) => {
        const template = document.createElement("template");
        template.innerHTML = html;
        for (const child of [...template.content.childNodes]) {
            if (child.nodeType === Node.TEXT_NODE && child.textContent.trim()) {
                const span = document.createElement("span");
                span.dataset.sourceLine = child.previousElementSibling?.dataset.sourceLine || "0";
                child.replaceWith(span);
                span.append(child);
            }
        }
        const old = new Map();
        for (const node of main.children) {
            const key = originals.get(node);
            if (!old.has(key)) old.set(key, []);
            old.get(key).push(node);
        }
        const y = window.scrollY;
        const anchor = document.elementFromPoint(main.offsetLeft + main.clientWidth / 2, 4)?.closest("main > *");
        const top = anchor?.getBoundingClientRect().top;
        const folds = [...main.querySelectorAll("details")].map(el => ({
            summary: el.querySelector("summary")?.textContent, open: el.open,
            authored: el.dataset.initiallyOpen === "true"
        }));
        let cursor = main.firstElementChild;
        for (let node of [...template.content.children]) {
            const marked = [node, ...node.querySelectorAll("[data-source-line]")].filter(el => el.hasAttribute("data-source-line"));
            const lines = marked.map(el => el.dataset.sourceLine);
            marked.forEach(el => el.removeAttribute("data-source-line"));
            const key = node.outerHTML;
            marked.forEach((el, i) => { el.dataset.sourceLine = lines[i]; });
            const prior = old.get(key)?.shift();
            if (prior) {
                const incoming = [node, ...node.querySelectorAll("[data-source-line]")];
                [prior, ...prior.querySelectorAll("[data-source-line]")].forEach((el, i) => {
                    if (incoming[i]?.hasAttribute("data-source-line")) el.dataset.sourceLine = incoming[i].dataset.sourceLine;
                });
                node = prior;
            } else {
                for (const fold of [node, ...node.querySelectorAll("details")].filter(el => el.matches("details"))) {
                    fold.dataset.initiallyOpen = String(fold.open);
                }
                typeset(node, remote);
                originals.set(node, key);
            }
            if (node !== cursor) main.insertBefore(node, cursor);
            cursor = node.nextElementSibling;
        }
        while (cursor) { const next = cursor.nextElementSibling; cursor.remove(); cursor = next; }
        [...main.querySelectorAll("details")].forEach((el, i) => {
            const previous = folds[i];
            if (previous && previous.summary === el.querySelector("summary")?.textContent &&
                previous.authored === (el.dataset.initiallyOpen === "true")) el.open = previous.open;
        });
        const position = anchor?.isConnected ? window.scrollY + anchor.getBoundingClientRect().top - top : y;
        window.scrollTo(0, initialY >= 0 ? initialY : position);
        renderDiagrams();
    };
    window.leafReveal = line => {
        let best;
        for (const node of main.querySelectorAll("[data-source-line]")) {
            const n = Number(node.dataset.sourceLine);
            if (n <= line && (!best || n >= Number(best.dataset.sourceLine))) best = node;
        }
        (best || main.firstElementChild)?.scrollIntoView({block: "center"});
    };
    document.addEventListener("dblclick", event => {
        const node = event.target.closest("[data-source-line]");
        if (node) window.webkit.messageHandlers.source.postMessage(Number(node.dataset.sourceLine));
    });
    document.addEventListener("click", event => {
        const link = event.target.closest("a[href]");
        if (!link) return;
        event.preventDefault();
        const href = link.getAttribute("href");
        if (href.startsWith("#")) {
            try {
                const id = decodeURIComponent(href.slice(1));
                (document.getElementById(id) || document.getElementById("user-content-" + id))?.scrollIntoView();
            } catch {}
        } else window.webkit.messageHandlers.link.postMessage(href);
    });
})();
