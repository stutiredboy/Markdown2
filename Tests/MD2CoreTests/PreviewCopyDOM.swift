import Foundation

/// Run in the existing page world so the saved Range can be compared by identity.
/// The second construction below only uses current DOM/CSSOM, never W or H bytes.
enum PreviewCopyDOM {
    // The offscreen fixture and hosted code probe share the fixed font list.
    // The clipboard comparator keeps the captured bytes.
    static let fixtureSerialization = #"""
    const fixedCodeFonts = ["SF Mono", "Menlo", "Consolas", "monospace"];
    const fixedCodeFamily = fixedCodeFonts.join(", ");
    const namedFont = (token, name) => token === name || token === '"' + name + '"' || token === "'" + name + "'";
    const sameCodeFamily = value => {
        const tokens = value.split(",").map(token => token.trim());
        return tokens.length === fixedCodeFonts.length && tokens.every((token, i) =>
            i === fixedCodeFonts.length - 1 ? token === fixedCodeFonts[i] : namedFont(token, fixedCodeFonts[i]));
    };
    const codeFamilyShape = value => value.split(",").map(token => {
        const family = token.trim();
        return fixedCodeFonts.slice(0, -1).find(name => namedFont(family, name))?.replaceAll(" ", "")
            ?? (family === "monospace" ? "genericMonospace" : "other");
    }).slice(0, 6).join(",");
    const fragmentKeys = ["orphans", "widows"];
    const fragmentValueShape = value => {
        if (value === "") return "empty";
        const valueText = value.trim();
        if (valueText === "") return "blank";
        const spacing = valueText === value ? "" : ":spaced";
        if (["auto", "normal", "initial", "inherit", "unset", "revert", "revert-layer"].includes(valueText))
            return valueText + spacing;
        if (valueText.length <= 16 && /^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:e[+-]?[0-9]+)?$/i.test(valueText) &&
            Number.isFinite(Number(valueText))) return "number:" + valueText + spacing;
        return "other";
    };
    const fragmentationEvidence = (computedValues, emitted) => {
        const scratch = document.createElement("span").style;
        const initial = document.createElement("span");
        for (const key of fragmentKeys) initial.style.setProperty(key, "initial", "important");
        initial.style.setProperty("display", "none", "important");
        const hasDeclaration = (style, key) => style.cssText.split(";").some(part => {
            const colon = part.indexOf(":");
            return colon >= 0 && part.slice(0, colon).trim() === key;
        });
        try {
            // This reference exists only after an offscreen probe has rejected.
            document.documentElement.append(initial);
            const initialStyle = getComputedStyle(initial);
            return fragmentKeys.map((key, i) => {
                scratch.setProperty(key, "2");
                const actual = fragmentValueShape(computedValues[i]);
                const inline = fragmentValueShape(emitted.getPropertyValue(key));
                const fresh = initial.style.getPropertyValue(key) === "initial"
                    ? fragmentValueShape(initialStyle.getPropertyValue(key)) : "unavailable";
                const scratchValue = fragmentValueShape(scratch.getPropertyValue(key));
                return key + "[computed=" + actual + ",inline=" + inline +
                    ",serialized=" + hasDeclaration(emitted, key) + ",initial=" + fresh +
                    ",scratch=" + scratchValue + ",scratchSerialized=" + hasDeclaration(scratch, key) +
                    ",supports2=" + CSS.supports(key, "2") + "]";
            }).join(" ");
        } catch (_) {
            return "unavailable";
        } finally {
            initial.remove();
        }
    };
    const normalizeFixedFont = (html, code) => {
        if (!code) return html;
        const styleStart = html.indexOf(' style="');
        const begin = styleStart + ' style="'.length;
        const end = html.indexOf('"', begin);
        if (styleStart < 0 || end < 0) return null;
        const style = html.slice(begin, end);
        const declaration = /(^|; )font-family: ((?:&quot;|&#39;|[^;])+);/.exec(style);
        if (!declaration ||
            !sameCodeFamily(declaration[2].replaceAll("&quot;", '"').replaceAll("&#39;", "'"))) return null;
        const canonical = declaration[1] + "font-family: " + fixedCodeFamily + ";";
        return html.slice(0, begin + declaration.index) + canonical + html.slice(begin + declaration.index + declaration[0].length);
    };
    const fixtureMarkup = (html, {code, computed, inline, independent}) => {
        if (computed.length !== 2 || inline.length !== 2 || independent.length !== 2 ||
            !computed.every(value => value === "2")) return null;
        const normalized = normalizeFixedFont(html, code);
        if (normalized === null) return null;
        const styleStart = normalized.indexOf(' style="');
        const begin = styleStart + ' style="'.length;
        const end = normalized.indexOf('"', begin);
        if (styleStart < 0 || end < 0) return null;
        let style = normalized.slice(begin, end);
        if (inline.every(value => value === "2")) return normalized;
        // The two fixed defaults can be serialized as absent only if a
        // separate CSS declaration also refuses each known valid value.
        if (!inline.every(value => value === "") || !independent.every(value => value === "") ||
            /(?:^|; )\s*(?:orphans|widows)\s*:/.test(style)) return null;
        for (const [before, property, after] of [
            ["letter-spacing: normal;", "orphans", "text-align:"],
            ["white-space: normal;", "widows", "word-spacing:"]
        ]) {
            const parts = style.split(before + " " + after);
            if (parts.length !== 2) return null;
            style = parts[0] + before + " " + property + ": 2; " + after + parts[1];
        }
        return normalized.slice(0, begin) + style + normalized.slice(end);
    };
    const fragmentValues = style => fragmentKeys.map(key => style.getPropertyValue(key));
    const fragmentPriorities = style => fragmentKeys.map(key => style.getPropertyPriority(key));
    const fragmentWrite = value => {
        const style = document.createElement("span").style;
        for (const key of fragmentKeys) style.setProperty(key, value);
        return style;
    };
    const writtenFragments = (style, value) => fragmentValues(style).every(item => item === value) &&
        fragmentPriorities(style).every(priority => priority === "") &&
        fragmentKeys.every(key => Array.from(style).includes(key) === (value !== ""));
    const fixedTwoText = "orphans: 2; widows: 2;";

    // Sources are already pinned separately. Also inspect their raw declarations:
    // an unsupported value may disappear when WebKit parses a declaration.
    const cleanFragmentSource = source => {
        const code = source.replace(/\/\*[\s\S]*?\*\/|"(?:\\[\s\S]|[^"\\])*"|'(?:\\[\s\S]|[^'\\])*'/g, " ");
        return !/[\\]|@import\b|(?:^|[^-\w])(?:all|orphans|widows)\s*:/i.test(code);
    };

    // Test-only guard on this document's sheet and rule objects. DOM mutations
    // are observed separately. Forward CSSOM edits so tests can exercise drift.
    const watchFixtureCSSOM = (sheets, owners, rules, changed) => {
        const descriptorOf = (object, name) => {
            let owner = object;
            while (owner && !Object.hasOwn(owner, name)) owner = Object.getPrototypeOf(owner);
            return owner && Object.getOwnPropertyDescriptor(owner, name);
        };
        const watchMethods = (object, names) => {
            for (const name of names) {
                const method = object?.[name];
                if (typeof method === "function") Object.defineProperty(object, name, {
                    value: function (...args) { changed(); return Reflect.apply(method, this, args); }
                });
            }
        };
        const watchSetters = (object, names) => {
            for (const name of names) {
                const descriptor = descriptorOf(object, name);
                if (descriptor?.set) Object.defineProperty(object, name, {
                    get: descriptor.get,
                    set(value) { changed(); Reflect.apply(descriptor.set, this, [value]); }
                });
            }
        };
        const watchMedia = media => {
            if (!media) return;
            watchMethods(media, ["appendMedium", "deleteMedium"]);
            watchSetters(media, ["mediaText"]);
        };
        const watchRule = rule => {
            if (rule.style) {
                const style = rule.style;
                const declaration = new Proxy(style, {
                    get(target, key) {
                        const value = Reflect.get(target, key, target);
                        if (typeof value !== "function") return value;
                        return (...args) => {
                            if (key === "setProperty" || key === "removeProperty") changed();
                            return Reflect.apply(value, target, args);
                        };
                    },
                    set(target, key, value) { changed(); return Reflect.set(target, key, value, target); },
                    defineProperty(target, key, value) { changed(); return Reflect.defineProperty(target, key, value); },
                    deleteProperty(target, key) { changed(); return Reflect.deleteProperty(target, key); }
                });
                Object.defineProperty(rule, "style", {
                    get: () => declaration,
                    set(value) { changed(); style.cssText = value; }
                });
            }
            watchMethods(rule.styleMap, ["append", "clear", "delete", "set"]);
            watchMethods(rule, ["insertRule", "deleteRule", "appendRule"]);
            watchSetters(rule, ["selectorText", "conditionText", "keyText", "name", "cssText"]);
            watchMedia(rule.media);
            if (rule.cssRules) Array.from(rule.cssRules).forEach(watchRule);
        };
        for (const sheet of sheets) {
            watchMethods(sheet, ["insertRule", "deleteRule", "addRule", "removeRule", "replace", "replaceSync"]);
            watchSetters(sheet, ["disabled"]);
            watchMedia(sheet.media);
        }
        owners.forEach(owner => watchSetters(owner, ["disabled"]));
        const adoption = descriptorOf(document, "adoptedStyleSheets");
        const adopted = document.adoptedStyleSheets;
        const monitored = new Proxy(adopted, {
            set(target, key, value) { changed(); return Reflect.set(target, key, value, target); },
            defineProperty(target, key, value) { changed(); return Reflect.defineProperty(target, key, value); },
            deleteProperty(target, key) { changed(); return Reflect.deleteProperty(target, key); }
        });
        Object.defineProperty(document, "adoptedStyleSheets", {
            get() {
                const sheets = Reflect.apply(adoption.get, this, []);
                return sheets === adopted ? monitored : sheets;
            },
            set(value) { changed(); Reflect.apply(adoption.set, this, [value]); }
        });
        rules.flat().forEach(watchRule);
    };
    """#

    static let fragmentationEnvironment = fixtureSerialization + "\n" + #"""
    if (window !== top || document.readyState !== "complete" || document.styleSheets.length ||
        document.adoptedStyleSheets.length || document.body.children.length) return null;
    const empty = document.createElement("div");
    const parent = document.createElement("div");
    const explicitInitial = document.createElement("div");
    for (const key of fragmentKeys) {
        parent.style.setProperty(key, "2");
        explicitInitial.style.setProperty(key, "initial", "important");
    }
    parent.append(explicitInitial);
    document.body.append(empty, parent);
    const two = fragmentWrite("2"), auto = fragmentWrite("auto");
    const supported = fragmentKeys.map(key => CSS.supports(key, "2"));
    const initial = fragmentValues(getComputedStyle(empty));
    const reset = fragmentValues(getComputedStyle(explicitInitial));
    return {
        initial, reset,
        initialShape: initial.map(fragmentValueShape).join(","),
        resetShape: reset.map(fragmentValueShape).join(","),
        resetWritten: fragmentValues(explicitInitial.style).every(value => value === "initial") &&
            fragmentPriorities(explicitInitial.style).every(value => value === "important") &&
            Array.from(explicitInitial.style).join(",") === fragmentKeys.join(",") &&
            explicitInitial.style.cssText === "orphans: initial !important; widows: initial !important;",
        parentIsTwo: fragmentValues(getComputedStyle(parent)).every(value => value === "2"),
        twoFull: supported.every(Boolean) && writtenFragments(two, "2") && two.cssText === fixedTwoText,
        twoAbsent: supported[0] === supported[1] && writtenFragments(two, "") && two.cssText === "",
        autoAbsent: writtenFragments(auto, "") && auto.cssText === ""
    };
    """#

    private static let codeSelectionGeometry = #"""
    const fixedCodeParagraph = (target, text, expected) => {
        const p = target?.parentElement, main = document.querySelector("main");
        return target?.tagName === "CODE" && p?.tagName === "P" && p.parentElement === main &&
            target.isConnected && target.childNodes.length === 1 && text?.nodeType === Node.TEXT_NODE &&
            /^[0-9a-f]{64}$/.test(expected) && text.data === expected && p.childNodes.length === 3 &&
            p.firstChild.nodeType === Node.TEXT_NODE && p.firstChild.data === "Verify the checksum " &&
            p.lastChild.nodeType === Node.TEXT_NODE && p.lastChild.data === " before opening the document." &&
            p.childNodes[1] === target;
    };
    const codeGeometry = (target, text) => {
        if (innerWidth !== 420 || document.documentElement.scrollWidth !== 420 || document.body.scrollWidth !== 420 ||
            getComputedStyle(document.body).fontSize !== "16px") return null;
        const span = document.createRange();
        span.selectNodeContents(target.parentElement);
        const fits = rects => [...rects].every(r => r.left >= 0 && r.right <= innerWidth);
        if (!fits(span.getClientRects())) return null;
        span.setStart(text, 0);
        span.setEnd(text, text.length);
        const visible = r => r.width > 0 && r.height > 0;
        const lines = [...span.getClientRects()].filter(visible);
        const tops = new Set(lines.map(r => r.top));
        if (tops.size < 2 || !fits(lines)) return null;
        const endpoint = offset => {
            span.setStart(text, offset);
            span.setEnd(text, offset + 1);
            const rects = [...span.getClientRects()];
            return rects.length === 1 && visible(rects[0]) && fits(rects) &&
                rects[0].top >= 0 && rects[0].bottom <= innerHeight ? rects[0] : null;
        };
        const first = endpoint(0), last = endpoint(text.length - 1);
        if (!first || !last || first.top >= last.top) return null;
        const bounds = [first, last, ...lines].map(r => [r.left, r.right, r.top, r.bottom]);
        return {lineCount: tops.size, bounds: JSON.stringify(bounds)};
    };
    """#

    static let hostedCodeReadiness = codeSelectionGeometry + "\n" + #"""
    const report = (state, reason) => ({state, reason});
    const frame = () => new Promise(resolve => requestAnimationFrame(resolve));
    const measure = () => {
        if (window !== top || document.URL !== page || location.href !== page) return report("failed", "navigation");
        const matches = document.querySelectorAll("main p code");
        const target = matches[0], text = target?.firstChild;
        let saved = window.__md2HostedCodeReady;
        if (saved && (saved.document !== document || saved.target !== target || saved.text !== text))
            return report("failed", "range");
        if (document.readyState !== "complete") return report("waiting", "viewport");
        if (matches.length !== 1 || !fixedCodeParagraph(target, text, expected)) return report("failed", "range");
        if (!saved) saved = window.__md2HostedCodeReady = {document, target, text, geometry: null};
        const pending = reason => report(saved.geometry !== null || select ? "failed" : "waiting", reason);
        if (!document.hasFocus()) return pending("focus");
        if (document.fonts.status !== "loaded") return pending("font");
        const style = getComputedStyle(target);
        const geometry = codeGeometry(target, text);
        if (!geometry || style.display !== "inline" || style.visibility !== "visible" || Number(style.opacity) === 0)
            return pending("geometry");
        return {state: "measured", saved, bounds: geometry.bounds};
    };
    if (!select) await frame();
    const measured = measure();
    if (measured.state !== "measured") return measured;
    const {saved, bounds} = measured;
    if (!select) {
        await frame();
        const next = measure();
        if (next.state !== "measured") return next;
        if (next.bounds !== bounds) return report("waiting", "geometry");
        saved.geometry = bounds;
        return report("ready", "geometry");
    }
    if (saved.geometry !== bounds) return report("failed", "geometry");
    const {target, text} = saved;
    const selection = document.getSelection();
    if (!selection || window.__md2TestCopy) return report("failed", "range");
    const range = document.createRange();
    range.setStart(text, 0);
    range.setEnd(text, 64);
    selection.removeAllRanges();
    selection.addRange(range);
    if (selection.rangeCount !== 1 || selection.getRangeAt(0) !== range ||
        selection.anchorNode !== text || selection.anchorOffset !== 0 ||
        selection.focusNode !== text || selection.focusOffset !== 64 ||
        range.toString() !== expected || selection.toString() !== expected) return report("failed", "range");
    window.__md2TestCopy = {document, target, range, url: page, start: range.startContainer,
        startOffset: range.startOffset, end: range.endContainer, endOffset: range.endOffset,
        text, parent: target.parentElement};
    return report("ready", "geometry");
    """#

    static let probe = fixtureSerialization + "\n" + codeSelectionGeometry + "\n" + #"""
    const detailed = typeof diagnoseDetails === "boolean" && diagnoseDetails;
    const fixture = typeof offscreenFixture === "boolean" && offscreenFixture;
    const hostedCode = typeof hostedCodeProof === "boolean" && hostedCodeProof && sample === "code" && !fixture;
    const mode = typeof binding === "string" ? binding : "audit";
    const modelReference = fixture && typeof fixtureReference === "string" ? fixtureReference : null;
    const failure = (phase, predicate, detail) => {
        if (fixture && mode === "check") window.__md2InvalidateFixtureProof?.();
        if (typeof diagnose !== "boolean" || !diagnose) return null;
        if (hostedCode) {
            const reason = predicate?.toLowerCase().includes("font") ? "font" :
                ["sheetStructure", "sheetOrder", "sheetRules", "sheetIdentity", "author"].includes(phase) ? "sheets" :
                phase === "wrap" ? "geometry" :
                phase === "pageRange" && ["viewportWidth", "documentWidth", "bodyWidth"].includes(predicate) ? "viewport" :
                phase === "pageRange" && ["readyState", "pageIdentity", "savedDocument", "topLevel"].includes(predicate) ? "navigation" :
                ["pageRange", "rangeIdentity", "parent"].includes(phase) ? "range" :
                phase === "computed" && predicate?.includes("Color") ? "theme" : phase === "html" ? "model" : "other";
            return {failure: phase, reason};
        }
        if (!detailed || !predicate) return { failure: phase };
        return detail ? { failure: phase, predicate, detail } : { failure: phase, predicate };
    };
    const saved = window.__md2TestCopy, selection = document.getSelection();
    const nodes = document.querySelectorAll(selector);
    if (window !== top || window.length !== 0) return failure("pageRange", "topLevel");
    if (document.readyState !== "complete") return failure("pageRange", "readyState");
    if (document.URL !== page || location.href !== page || window.origin !== "md2-doc://document")
        return failure("pageRange", "pageIdentity");
    if (innerWidth !== 420) return failure("pageRange", "viewportWidth");
    if (document.documentElement.scrollWidth !== 420) return failure("pageRange", "documentWidth");
    if (document.body.scrollWidth !== 420) return failure("pageRange", "bodyWidth");
    if (document.querySelector("base, iframe, frame")) return failure("pageRange", "embeddedContent");
    if (nodes.length !== 1) return failure("pageRange", "targetCount");
    if (!saved || saved.document !== document || saved.url !== page) return failure("pageRange", "savedDocument");
    if (!selection || selection.rangeCount !== 1) return failure("pageRange", "rangeCount");
    const target = nodes[0], range = selection.getRangeAt(0);
    const p = target.closest("p"), main = document.querySelector("main");
    const text = target.firstChild, body = document.body, root = document.documentElement;
    const isLink = sample === "link", isCode = sample === "code";
    const leafTag = isLink ? "A" : isCode ? "CODE" : "P";
    const endpointNode = hostedCode ? text : target, endOffset = hostedCode ? 64 : 1;
    if (!p || p.parentElement !== main || target.tagName !== leafTag ||
        target !== saved.target || text !== saved.text || target.parentElement !== saved.parent ||
        target.childNodes.length !== 1 || text?.nodeType !== Node.TEXT_NODE ||
        target.isContentEditable || p.isContentEditable || target.matches(":hover, :active, :focus, [dir], [style]") ||
        p.matches("[dir], [style]") || range.startContainer !== endpointNode || range.endContainer !== endpointNode ||
        range.startOffset !== 0 || range.endOffset !== endOffset || range.startContainer !== saved.start ||
        range.endContainer !== saved.end || range.startOffset !== saved.startOffset || range.endOffset !== saved.endOffset ||
        text.data !== expected || range.toString() !== expected || selection.toString() !== expected) return failure("rangeIdentity");
    if (isLink && (target.parentElement !== p || target.getAttribute("href") !== expected ||
        target.href !== expected || new URL(target.getAttribute("href"), document.baseURI).href !== expected)) return failure("href");
    if (isLink && (document.querySelectorAll("main").length !== 1 ||
        main.querySelectorAll("p").length !== 1 || main.querySelectorAll("a").length !== 1 ||
        p.childNodes.length !== 1 || p.firstChild !== target || document.designMode !== "off" ||
        selection.anchorNode !== target || selection.anchorOffset !== 0 ||
        selection.focusNode !== target || selection.focusOffset !== 1)) return failure("rangeIdentity");
    if (isCode && target.parentElement !== p) return failure("parent");
    if (hostedCode) {
        if (!fixedCodeParagraph(target, text, expected) || saved.range !== range ||
            selection.anchorNode !== text || selection.anchorOffset !== 0 ||
            selection.focusNode !== text || selection.focusOffset !== 64) return failure("rangeIdentity");
        if (!codeGeometry(target, text)) return failure("wrap", "selectionHorizontalBounds");
    }
    const lines = [...range.getClientRects()].filter(r => r.width > 0 && r.height > 0);
    if (new Set(lines.map(r => r.top)).size <= 1) return failure("wrap", "selectionLineCount");
    if (lines.some(r => r.left < 0 || r.right > innerWidth)) return failure("wrap", "selectionHorizontalBounds");
    const sheetSelector = 'style,link[rel~="stylesheet" i]';
    const sheets = [...document.styleSheets];
    const owners = [...document.querySelectorAll(sheetSelector)];
    const marker = document.querySelectorAll('[id="md2-typography"]');
    if (sheets.length !== 9 || owners.length !== 9 || marker.length !== 1 ||
        document.adoptedStyleSheets.length !== 0 ||
        sheets.some((sheet, i) => {
            const node = owners[i];
            return sheet.ownerNode !== node || !node.isConnected || node.parentNode !== document.head ||
                node.sheet !== sheet || sheet.disabled || node.disabled === true ||
                node.hasAttribute("media") || sheet.media.mediaText !== "";
        }) ||
        sheets[0].href !== asset || owners[0].tagName !== "LINK" ||
        owners[0].getAttribute("rel") !== "stylesheet" || owners[0].hasAttribute("id") ||
        sheets.slice(1).some((sheet, i) => sheet.href !== null || owners[i + 1].tagName !== "STYLE") ||
        owners.at(-1) !== marker[0] || owners.slice(1, -1).some(node => node.hasAttribute("id")))
        return failure("sheetStructure");
    const g = hostStyles, j = bridgeStyles;
    const gj = [author, ...g, ...j, typography];
    const jg = [author, ...j, ...g, typography];
    const matches = candidate => owners.slice(1).every((node, i) => node.textContent === candidate[i]);
    const passGJ = g.length === 4 && j.length === 2 && matches(gj);
    const passJG = g.length === 4 && j.length === 2 && matches(jg);
    if (passGJ === passJG) return failure("sheetOrder");
    const cssOrder = passGJ ? "gj" : "jg";
    const cssSources = passGJ ? gj : jg;
    const fixtureRules = [];
    try {
        const compareSheet = (sheet, source) => {
            // A disconnected parser uses the same engine but takes only the
            // predeclared origin text, never a live sheet or copied markup.
            const reference = new CSSStyleSheet();
            reference.replaceSync(source);
            const actual = Array.from(sheet.cssRules), expectedRules = reference.cssRules;
            if (actual.length !== expectedRules.length ||
                actual.some((rule, n) => rule.cssText !== expectedRules[n].cssText)) return false;
            if (fixture) fixtureRules.push(actual);
            return true;
        };
        for (let i = 0; i < cssSources.length; i++) {
            if (!compareSheet(sheets[i + 1], cssSources[i])) return failure("sheetRules");
        }
        if (fixture) {
            if (typeof fixtureAssetCSS !== "string" || !fixtureAssetCSS ||
                ![fixtureAssetCSS, ...cssSources].every(cleanFragmentSource) ||
                ["crossorigin", "integrity", "title"].some(name => owners[0].hasAttribute(name)))
                return failure("sheetRules", "fragmentationSource");
            // The only external sheet is loaded through BundledWebAsset's
            // exact content-addressed URL. Cross-origin CSSOM can be opaque.
            try {
                if (!compareSheet(sheets[0], fixtureAssetCSS)) return failure("sheetRules", "fragmentationAsset");
            } catch (error) {
                if (error.name !== "SecurityError") throw error;
            }
        }
    } catch (_) { return failure("sheetRules"); }
    if (root.matches(".md2-line-numbers,.md2-col-resize-hovering,.md2-col-resizing") ||
        document.querySelector(".md2-col-resize-hot, table.md2-col-resized, body>.md2-footnote-tooltip") ||
        CSS.highlights?.size || getComputedStyle(target).webkitUserSelect === "none")
        return failure("interactiveState");
    const inline = sheets.slice(1);
    const authorRules = [...inline[0].cssRules];
    const uniqueRule = name => {
        const rules = authorRules.filter(rule => rule.selectorText === name);
        return rules.length === 1 ? rules[0].style : null;
    };
    const rootDefaults = uniqueRule(":root"), authorLink = uniqueRule("a");
    if (!rootDefaults || rootDefaults.getPropertyValue("--accent").trim() !== "light-dark(#2563eb, #60a5fa)")
        return failure("author", "rootAccent");
    if (!authorLink || authorLink.cssText !== "color: var(--accent); text-decoration: none;")
        return failure("author", "linkDeclaration");
    const dark = matchMedia("(prefers-color-scheme: dark)").matches;
    const ink = dark ? "rgb(243, 244, 246)" : "rgb(31, 35, 40)";
    const accent = dark ? "rgb(96, 165, 250)" : "rgb(37, 99, 235)";
    const paper = dark ? "rgb(24, 24, 27)" : "rgb(255, 255, 255)";
    const codePaper = dark ? "rgb(39, 39, 42)" : "rgb(246, 248, 250)";
    const system = "-apple-system, BlinkMacSystemFont, sans-serif";
    const mono = "SF Mono, Menlo, Consolas, monospace";
    const tc = getComputedStyle(target), pc = getComputedStyle(p), bc = getComputedStyle(body), rc = getComputedStyle(root);
    const styles = [tc, pc, bc, rc];
    if (styles.some(s => s.direction !== "ltr" || s.writingMode !== "horizontal-tb" || s.unicodeBidi.includes("override")))
        return failure("computed", "directionOrWritingMode");
    if (pc.color !== ink) return failure("computed", "paragraphColor");
    if (pc.fontFamily !== system) return failure("computed", "paragraphFontFamily");
    if (pc.fontSize !== "16px") return failure("computed", "paragraphFontSize");
    if (bc.fontFamily !== system) return failure("computed", "bodyFontFamily");
    if (bc.fontSize !== "16px") return failure("computed", "bodyFontSize");
    if (rc.fontSize !== "16px") return failure("computed", "rootFontSize");
    if (bc.backgroundColor !== paper) return failure("computed", "bodyBackgroundColor");
    if (rc.backgroundColor !== paper) return failure("computed", "rootBackgroundColor");
    if (tc.color !== (isLink ? accent : ink)) return failure("computed", "targetColor");
    if (tc.fontFamily !== (isCode ? mono : system) && !((fixture && isCode || hostedCode) && sameCodeFamily(tc.fontFamily)))
        return failure("computed", fixture && isCode ? "targetFontFamily:" + codeFamilyShape(tc.fontFamily) : "targetFontFamily");
    if (tc.fontSize !== (isCode ? "14.4px" : "16px")) return failure("computed", "targetFontSize");
    if (tc.textDecorationLine !== "none") return failure("computed", "targetTextDecoration");
    if (tc.webkitTextFillColor !== tc.color) return failure("computed", "targetTextFillColor");
    if (tc.webkitTextStrokeColor !== tc.color) return failure("computed", "targetTextStrokeColor");
    if (isCode && tc.backgroundColor !== codePaper) return failure("computed", "codeBackgroundColor");
    if (isLink) {
        if (pc.display !== "block" || tc.display !== "inline" ||
            tc.fontStyle !== "normal" || tc.fontWeight !== "400" || tc.textTransform !== "none" ||
            document.fonts.status !== "loaded" || !document.fonts.check('normal 400 16px -apple-system', expected))
            return failure("computed", "linkTypography");
        for (let node = target; node; node = node.parentElement) {
            const style = getComputedStyle(node);
            if (node.getRootNode() !== document || node.isContentEditable ||
                node.matches("[contenteditable], [hidden], [inert]") || style.display === "none" ||
                style.visibility !== "visible" || style.contentVisibility === "hidden" || Number(style.opacity) === 0 ||
                style.webkitUserSelect === "none" || style.direction !== "ltr" ||
                style.writingMode !== "horizontal-tb" || style.unicodeBidi.includes("override") ||
                [style.transform, style.translate, style.rotate, style.scale, style.perspective].some(v => v !== "none") ||
                ["::before", "::after"].some(pseudo => !["none", "normal"].includes(getComputedStyle(node, pseudo).content)))
                return failure("computed", "linkAncestorOrGeneratedContent");
        }
        // The validated author and host rules exclude first-letter styling.
        // Use temporary text ranges only and leave the associated Selection intact.
        const endpoint = offset => {
            const character = document.createRange();
            character.setStart(text, offset);
            character.setEnd(text, offset + 1);
            const rects = [...character.getClientRects()];
            return rects.length === 1 ? rects[0] : null;
        };
        const first = endpoint(0), last = endpoint(text.length - 1);
        if (!first || !last) return failure("wrap", !first ? "firstCharacterRectCount" : "lastCharacterRectCount");
        if ([first, last].some(r => r.width <= 0 || r.height <= 0))
            return failure("wrap", "endpointArea");
        if ([first, last].some(r => r.left < 0 || r.right > innerWidth || r.top < 0 || r.bottom > innerHeight))
            return failure("wrap", "endpointVisibility");
        if (first.top !== lines[0].top) return failure("wrap", "firstSelectionLine");
        if (last.top !== lines.at(-1).top) return failure("wrap", "lastSelectionLine");
        if (first.top >= last.top) return failure("wrap", "endpointLineOrder");
    }
    if (isLink) {
        const mismatch = keys.findIndex(key => tc.getPropertyValue(key) !== pc.getPropertyValue(key));
        if (mismatch >= 0) return failure("linkComputed", keys[mismatch]);
    }
    const computed = isLink ? pc : tc;
    const makeOutput = (explicitTwo = false) => {
        const element = document.createElement(isLink ? "a" : "span");
        if (isLink) {
            element.setAttribute("href", target.href);
            element.style.cssText = authorLink.cssText;
        } else {
            element.style.setProperty("caret-color", tc.caretColor);
            element.style.setProperty("color", tc.color);
        }
        for (const key of keys)
            element.style.setProperty(key, explicitTwo && fragmentKeys.includes(key) ? "2" : computed.getPropertyValue(key));
        element.style.setProperty("background-color", isCode ? tc.backgroundColor : bc.backgroundColor);
        if (!isLink) {
            element.style.setProperty("text-decoration", "none");
            element.style.setProperty("display", "inline", "important");
            element.style.setProperty("float", "none");
        }
        element.textContent = range.toString();
        return element;
    };
    const out = makeOutput();
    let modelHTML = out.outerHTML;
    if (hostedCode) {
        modelHTML = normalizeFixedFont(modelHTML, true);
        if (modelHTML === null) return failure("html");
    }
    let controlHTML;
    const ancestors = [];
    if (fixture) {
        const computedCounts = fragmentValues(computed);
        const fragmentDetail = () => detailed ? fragmentationEvidence(computedCounts, out.style) : undefined;
        if (!["two", "omittedTwo", "auto"].includes(modelReference))
            return failure("computed", "fragmentationEnvironment", fragmentDetail());
        const initial = modelReference === "auto" ? "auto" : "2";
        for (let node = target; node; node = node.parentElement) ancestors.push(node);
        if (!ancestors.includes(main) || !ancestors.includes(body) || ancestors.at(-1) !== root ||
            ancestors.some(node => !cleanFragmentSource(node.getAttribute("style") ?? "")))
            return failure("computed", "fragmentationSource", fragmentDetail());
        if (ancestors.some(node => !fragmentValues(getComputedStyle(node)).every(value => value === initial)))
            return failure("computed", "fragmentationDefaults", fragmentDetail());
        const two = fragmentWrite("2");
        const written = modelReference === "two" ? "2" : "";
        const independent = modelReference === "omittedTwo" ? "" : "2";
        if (!writtenFragments(out.style, written) || !writtenFragments(two, independent) ||
            two.cssText !== (independent === "2" ? fixedTwoText : ""))
            return failure("html", "fixtureSerialization", fragmentDetail());
        if (modelReference === "auto") {
            const control = makeOutput(true);
            if (!writtenFragments(control.style, "2")) return failure("html", "fixtureControl", fragmentDetail());
            modelHTML = normalizeFixedFont(modelHTML, isCode);
            controlHTML = normalizeFixedFont(control.outerHTML, isCode);
            if (controlHTML === null) return failure("html", "fixtureControl", fragmentDetail());
        } else {
            modelHTML = fixtureMarkup(modelHTML, {
                code: isCode, computed: computedCounts, inline: fragmentValues(out.style), independent: fragmentValues(two)
            });
        }
        if (modelHTML === null) return failure("html", "fixtureSerialization", fragmentDetail());
    }
    if (mode === "pin") {
        if (window.__md2HostStyleProof || saved.range !== range) return failure("sheetIdentity");
        let dirty = false;
        const establishesSheet = node =>
            node.nodeType === Node.ELEMENT_NODE &&
                (node.matches(sheetSelector) || node.querySelector(sheetSelector) !== null);
        const altersSelectedParagraph = entry => (isLink || hostedCode) &&
            (p.contains(entry.target) || (entry.type === "childList" &&
             [...entry.addedNodes, ...entry.removedNodes].some(node => node.contains(p))));
        const altersAncestry = entry => fixture && (
            (entry.type === "attributes" && ancestors.includes(entry.target)) ||
            (entry.type === "childList" && [...entry.addedNodes, ...entry.removedNodes].some(
                node => ancestors.some(ancestor => node === ancestor || node.contains(ancestor)))));
        const inspectMutations = records => {
            if (records.some(entry =>
                altersAncestry(entry) ||
                altersSelectedParagraph(entry) ||
                owners.some(node => node === entry.target || node.contains(entry.target)) ||
                (entry.type === "childList" &&
                 [...entry.addedNodes, ...entry.removedNodes].some(establishesSheet))))
                dirty = true;
        };
        if (fixture) {
            const invalidate = () => { dirty = true; };
            try { watchFixtureCSSOM(sheets, owners, fixtureRules, invalidate); }
            catch (_) { return failure("sheetIdentity", "fixtureCSSOMWatch"); }
            window.__md2InvalidateFixtureProof = invalidate;
        }
        const observer = new MutationObserver(inspectMutations);
        observer.observe(document.documentElement, {subtree: true, childList: true, attributes: true, characterData: true});
        const originalDocument = document;
        window.__md2HostStyleProof = (doc, selectionRecord, selectedRange, current, nodes, order, sampleName, darkMode,
                                       reference, lineage) => {
            inspectMutations(observer.takeRecords());
            if (doc !== originalDocument || selectionRecord !== saved || selectedRange !== range || cssOrder !== order ||
                sampleName !== sample || darkMode !== dark || current.length !== sheets.length ||
                (fixture && (reference !== modelReference || lineage.length !== ancestors.length ||
                    lineage.some((node, i) => node !== ancestors[i]))) ||
                current.some((sheet, i) => sheet !== sheets[i] || nodes[i] !== owners[i]))
                dirty = true;
            return !dirty;
        };
    } else if (mode === "check") {
        if (typeof window.__md2HostStyleProof !== "function" ||
            window.__md2HostStyleProof(document, saved, range, sheets, owners, cssOrder, sample, dark,
                                      modelReference, ancestors) !== true)
            return failure("sheetIdentity");
    } else if (mode !== "audit") {
        return failure("sheetIdentity");
    }
    const proof = { theme: dark ? "dark" : "light", h: modelHTML, order: cssOrder };
    if (fixture) {
        proof.fixtureReference = modelReference;
        if (modelReference === "auto") proof.fixtureControl = controlHTML;
    }
    if (detailed) {
        proof.computedEmpty = keys.filter(key => computed.getPropertyValue(key) === "").join(",");
        proof.styleEmpty = keys.filter(key => out.style.getPropertyValue(key) === "").join(",");
    }
    return proof;
    """#

    static func authorCSS(_ html: String) -> String? {
        guard let opening = html.range(of: "<style>"),
              let closing = html[opening.upperBound...].range(of: "</style>") else { return nil }
        return String(html[opening.upperBound..<closing.lowerBound])
    }

    static let frontMatter = "html.md2-hide-front-matter .front-matter{display:none!important;}"
    static let brokenImage = ".md2-broken-image{display:inline-flex;align-items:baseline;gap:.4em;"
        + "max-width:100%;box-sizing:border-box;padding:.45em .7em;margin:1.1em auto;"
        + "border:1px dashed var(--border,#d8dee4);border-radius:6px;"
        + "background:var(--code-bg,#f6f8fa);color:var(--muted,#6b7280);"
        + "font:13px/1.5 -apple-system,BlinkMacSystemFont,sans-serif;}"
        + ".md2-broken-image .md2-broken-image-path{font-family:ui-monospace,"
        + "SFMono-Regular,Menlo,monospace;word-break:break-all;color:var(--text,#1f2328);}"

    /// Read static source literals only. Runtime stylesheets cannot extend this list.
    static func hostStyles(gutter: String, search: String) -> [String]? {
        guard let start = gutter.range(of: "style.textContent ="),
              let end = gutter[start.upperBound...].range(of: "document.head.appendChild(style)"),
              let findStart = search.range(of: "style.textContent = `"),
              let findEnd = search[findStart.upperBound...].range(of: "`;") else { return nil }
        let expressions = gutter[start.upperBound..<end.lowerBound].split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("//") }
        guard expressions.count == 13 else { return nil }
        var parts: [String] = []
        for expression in expressions {
            guard expression.hasPrefix("'"), let last = expression.lastIndex(of: "'"), last != expression.startIndex,
                  [" +", ";"].contains(String(expression[expression.index(after: last)...])) else { return nil }
            parts.append(String(expression[expression.index(after: expression.startIndex)..<last]))
        }
        return [frontMatter, parts.joined(), String(search[findStart.upperBound..<findEnd.lowerBound]), brokenImage]
    }
}
