/// Preview-only. Read the current definition on demand, so repeated references
/// and edits in Side by Side need no cache or per-reference event listeners.
enum PreviewFootnote {
    static let script = #"""
    (() => {
        const main = document.querySelector('main');
        if (!main) return;
        const selector = 'sup.footnote-ref > a[href^="#fn-"]';
        const tip = document.createElement('div');
        tip.className = 'md2-footnote-tooltip';
        tip.id = 'md2-note-' + Math.random().toString(36).slice(2);
        tip.setAttribute('role', 'tooltip');
        // Keep tooltip text outside main and out of text nodes entirely. Even
        // selecting the whole page for copying must include each note just once.
        const style = document.createElement('style');
        style.textContent = `
            body > .md2-footnote-tooltip {
                position: fixed; z-index: 2; pointer-events: none; user-select: none;
                box-sizing: border-box; width: max-content; max-width: min(30em, 100% - 24px);
                padding: 9px 13px; border-radius: 9px; border: 1px solid var(--border);
                background: var(--page); color: var(--text); box-shadow: 0 3px 14px #0002;
                font-size: max(.92rem, 14px); line-height: 1.5; overflow-wrap: anywhere;
            }
            body > .md2-footnote-tooltip::before {
                content: attr(aria-label); display: -webkit-box; -webkit-box-orient: vertical;
                -webkit-line-clamp: var(--lines, 6); overflow: hidden;
            }
        `;
        document.head.appendChild(style);

        function excerpt(note) {
            // Never clone the definition's links, images, or other markup.
            // Read only the TeX annotation from typeset math, not its duplicate
            // visual and accessibility trees. Bound work for very long notes.
            const walker = document.createTreeWalker(note, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
            let text = '', node, budget = 2048;
            while ((node = walker.nextNode())) {
                if (--budget <= 0 || text.length > 1200) break;
                if (node.nodeType === Node.ELEMENT_NODE) {
                    if (node.matches('.footnote-backref')) break;
                    if (node.tagName === 'BR') text += ' ';
                    if (node.tagName === 'IMG') text += node.alt.slice(0, 1201);
                } else if (node.parentElement.localName === 'annotation' ||
                           !node.parentElement.closest('script,style,[aria-hidden="true"],.katex-mathml')) {
                    text += node.substringData(0, 1201 - text.length);
                }
            }
            if (text.length <= 1200 && budget) return text.trim();
            return text.slice(0, 1200).replace(/[\ud800-\udbff]$/, '').trimEnd() + '…';
        }

        let active, timer;
        function close() {
            if (!active) return;
            clearTimeout(timer);
            changes.disconnect();
            tip.remove();
            active.removeAttribute('aria-describedby');
            active = null;
        }
        // Live edits replace top-level blocks. Dismiss even when the anchor
        // survives, since the definition or its position may have changed.
        const changes = new MutationObserver(close);
        function show() {
            const link = active;
            if (!link?.isConnected || !getSelection().isCollapsed ||
                document.querySelector('.md2-find-outline')) return close();
            const id = link.getAttribute('href').slice(1);
            const note = main.querySelector('section.footnotes > ol > li#' + CSS.escape(id));
            const label = note && excerpt(note);
            if (!label) return close();

            const rect = link.getBoundingClientRect();
            const width = document.documentElement.clientWidth, height = document.documentElement.clientHeight;
            if (rect.right <= 0 || rect.left >= width || rect.bottom <= 0 || rect.top >= height) return close();
            tip.setAttribute('aria-label', label);
            // WebKit 26.0 adds a newline to body.innerText for a fixed block
            // after the article. Keep the empty tooltip host before it.
            document.body.prepend(tip);
            const above = rect.top, below = height - rect.bottom;
            const inset = 12, gap = 12; // allow for the superscript's raised baseline
            const room = Math.max(above, below) - inset - gap;
            const lines = Math.floor((room - 20) / parseFloat(getComputedStyle(tip).lineHeight));
            if (lines < 1) return close();
            tip.style.setProperty('--lines', Math.min(6, lines));
            const box = tip.getBoundingClientRect();
            if (box.height > room) return close();
            const centered = (rect.left + rect.right - box.width) / 2;
            tip.style.left = Math.max(inset, Math.min(centered, width - box.width - inset)) + 'px';
            tip.style.top = (box.height + gap + inset <= below ? rect.bottom + gap : rect.top - box.height - gap) + 'px';
            link.setAttribute('aria-describedby', tip.id);
        }

        function enter(event) {
            if (!event.target.matches(selector)) return;
            close();
            active = event.target;
            changes.observe(main, {childList: true});
            // Let keyboard navigation scroll the link into view first.
            timer = setTimeout(show, event.type === 'focusin' ? 40 : 220);
        }
        function leave(event) {
            if (active === event.target) close();
        }
        main.addEventListener('mouseover', enter);
        main.addEventListener('mouseout', leave);
        main.addEventListener('focusin', enter);
        main.addEventListener('focusout', leave);
        document.addEventListener('mousedown', close, true);
        document.addEventListener('click', close, true);
        document.addEventListener('selectionchange', () => { if (active && !getSelection().isCollapsed) close(); });
        document.addEventListener('\#(PreviewMermaidViewer.revealFindMatchEvent)', close);
        document.addEventListener('keydown', event => {
            if (active && event.key === 'Escape') {
                close();
                event.preventDefault();
            }
        });
        window.addEventListener('scroll', () => {
            if (active && (tip.isConnected || document.activeElement !== active)) close();
        }, true);
        window.addEventListener('resize', close);
        window.addEventListener('blur', close);
    })();
    """#
}
