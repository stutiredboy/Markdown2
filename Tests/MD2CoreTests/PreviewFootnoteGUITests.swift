import AppKit
import MD2Core
import SwiftUI
import WebKit
import XCTest
@testable import MD2App

enum FootnoteTextObservation {
    static func difference(before: String?, after: String?) -> String {
        guard let before, let after else { return "category=missing" }
        let first = zip(before.utf16, after.utf16).prefix { $0.0 == $0.1 }.count
        let delta = after.utf16.count - before.utf16.count
        let category: String
        if before == after {
            category = "equal"
        } else if before.unicodeScalars.filter({ !CharacterSet.newlines.contains($0) })
                    == after.unicodeScalars.filter({ !CharacterSet.newlines.contains($0) }) {
            category = "newline"
        } else if before.unicodeScalars.filter({ !CharacterSet.whitespacesAndNewlines.contains($0) })
                    == after.unicodeScalars.filter({ !CharacterSet.whitespacesAndNewlines.contains($0) }) {
            category = "whitespace"
        } else {
            category = "content"
        }
        return "category=\(category) firstUTF16=\(first) lengthDelta=\(delta)"
    }
}

final class PreviewFootnoteGUITests: XCTestCase {
    private let tip = "document.querySelector('body > .md2-footnote-tooltip')"
    private let ref = "document.querySelector('sup.footnote-ref a')"

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
                          "Requires a native WebKit preview.")
    }

    @MainActor
    func testHoverReadsRepeatedNoteWithoutMovingOrDuplicatingItAndClickStillNavigates() throws {
        let h = InteractionTestWindow()
        defer { h.close() }
        let source = "正文[^note] 再次引用[^note]\n\n" + String(repeating: "paragraph\n\n", count: 40)
            + "[^note]: **说明** [链接](https://example.com) `<img src=x>`\n    第二行"
        let web = try mount(source, h)
        let second = "document.querySelectorAll('sup.footnote-ref a')[1]"
        let point = try midpoint(second, web, h)
        let before = try h.js("""
            (() => {
                const main = document.querySelector('main');
                window.__md2FootnoteDiagnostic = {
                    body: document.body.textContent, main: main?.innerText, mainText: main?.textContent,
                    blocks: Array.from(main?.children ?? [], node => {
                        const text = node.innerText, box = node.getBoundingClientRect();
                        return [node, text, box.top, box.width, box.height];
                    }),
                    definitions: [...document.querySelectorAll('section.footnotes li')]
                };
                return document.body.innerText;
            })()
            """, web) as? String
        try h.dragMouse(to: point, in: web)
        try h.waitForPage("!!\(tip)", in: web, context: "native hover on the second reference")
        XCTAssertTrue(try h.js("\(tip).getAttribute('aria-label')", web) as? String == "说明 链接 <img src=x> 第二行",
                      "Repeated reference exposes the exact label")
        XCTAssertEqual(try h.js("\(tip).childNodes.length", web) as? Int, 0)
        let after = try h.js("""
            (() => {
                const previous = window.__md2FootnoteDiagnostic;
                delete window.__md2FootnoteDiagnostic;
                const main = document.querySelector('main');
                const blocks = Array.from(main?.children ?? []);
                const definitions = [...document.querySelectorAll('section.footnotes li')];
                const sameBlocks = blocks.length === previous.blocks.length &&
                    blocks.every((node, i) => node === previous.blocks[i][0]);
                const firstBlockDiff = sameBlocks
                    ? blocks.findIndex((node, i) => node.innerText !== previous.blocks[i][1]) : -1;
                const beforeBlock = previous.blocks[firstBlockDiff]?.[1];
                const changedBlock = blocks[firstBlockDiff], afterBlock = changedBlock?.innerText;
                const box = changedBlock?.getBoundingClientRect(), previousBlock = previous.blocks[firstBlockDiff];
                return {body: document.body.innerText,
                    rawBodyMatches: document.body.textContent === previous.body,
                    mainMatches: main?.innerText === previous.main,
                    rawMainMatches: main?.textContent === previous.mainText,
                    sameBlocks, firstBlockDiff,
                    blockIsFootnotes: changedBlock?.matches('section.footnotes') === true,
                    blockLayoutMatches: !!box && box.top === previousBlock[2]
                        && box.width === previousBlock[3] && box.height === previousBlock[4],
                    blockHasNewTrailingBreak: typeof beforeBlock === 'string' &&
                        !beforeBlock.endsWith('\\n') && afterBlock?.endsWith('\\n') === true,
                    tooltipOutsideMain: main?.contains(\(tip)) === false,
                    blockLengthDelta: typeof beforeBlock === 'string' && typeof afterBlock === 'string'
                        ? afterBlock.length - beforeBlock.length : 0,
                    definitionsMatch: definitions.length === previous.definitions.length &&
                        definitions.every((node, i) => node === previous.definitions[i]),
                    definitionCount: definitions.length};
            })()
            """, web) as? [String: Any]
        let visibleBody = after?["body"] as? String
        let comparison = ["rawBodyMatches", "mainMatches", "rawMainMatches", "sameBlocks", "definitionsMatch",
                          "blockIsFootnotes", "blockLayoutMatches", "blockHasNewTrailingBreak", "tooltipOutsideMain"].map { key in
            "\(key)=\((after?[key] as? Bool).map(String.init) ?? "unavailable")"
        }.joined(separator: " ")
        XCTAssertTrue(visibleBody == before,
                      "MD2_FOOTNOTE_TEXT \(FootnoteTextObservation.difference(before: before, after: visibleBody)) "
                      + "\(comparison) definitionCount=\(after?["definitionCount"] as? Int ?? 0) "
                      + "firstBlockDiff=\(after?["firstBlockDiff"] as? Int ?? -1) "
                      + "blockLengthDelta=\(after?["blockLengthDelta"] as? Int ?? 0)")
        XCTAssertEqual(try h.js("scrollY", web) as? Double, 0)
        XCTAssertEqual(try h.js("document.elementFromPoint(\(point.x), \(point.y)) === \(second)", web) as? Bool, true)

        try capture("footnote-bilingual", web)
        try h.dragMouse(to: NSPoint(x: 15, y: 15), in: web)
        try h.waitForPage("!\(tip)", in: web, context: "pointer leaves the reference")
        try h.dragMouse(to: point, in: web)
        try h.waitForPage("!!\(tip)", in: web, context: "reopened on hover")
        try h.click(at: point, in: web)
        try h.waitForPage("!\(tip) && scrollY > 500 && document.getElementById('fn-note').getBoundingClientRect().top < innerHeight",
                          in: web, context: "click still follows the definition link")
    }

    @MainActor
    func testFocusedTooltipFitsNarrowViewportAndEscapeKeepsFocusInBothAppearances() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let h = InteractionTestWindow()
            defer { h.close() }
            h.window.appearance = NSAppearance(named: appearance)
            let web = try mount("See[^x]\n\n[^x]: " + String(repeating: "abcdef", count: 500), h)
            XCTAssertTrue(h.window.makeFirstResponder(web))
            let before = try h.js("""
                (() => {
                    const before = [document.documentElement.clientWidth, innerWidth, document.documentElement.scrollWidth];
                    \(ref).focus();
                    return before;
                })()
                """, web) as? [Int]
            try h.waitForPage("!!\(tip) && \(ref).getAttribute('aria-describedby') === \(tip).id",
                              in: web, context: "focused footnote is described by its tooltip")
            let valid = try h.js("""
                (() => {
                    const tip = \(tip), rect = tip.getBoundingClientRect(), style = getComputedStyle(tip);
                    const root = document.documentElement;
                    return {
                        leftInset: rect.left >= 10, rightInset: rect.right <= innerWidth - 10,
                        bottomInset: rect.bottom <= innerHeight - 10,
                        belowReference: rect.top > \(ref).getBoundingClientRect().bottom,
                        minimumHeight: rect.height >= 45,
                        textColor: style.color === getComputedStyle(document.body).color,
                        backgroundColor: style.backgroundColor === getComputedStyle(document.body).backgroundColor,
                        ellipsis: tip.getAttribute('aria-label').endsWith('…'),
                        noHorizontalOverflow: document.documentElement.scrollWidth === innerWidth,
                        viewport: [document.documentElement.clientWidth, innerWidth, document.documentElement.scrollWidth],
                        verticalOverflow: root.scrollHeight > root.clientHeight,
                        rootScrolls: document.scrollingElement === root,
                        verticalScrollbarForced: getComputedStyle(root).overflowY === 'scroll',
                        visualWidthMatchesClient: visualViewport?.width === root.clientWidth,
                        tooltipFitsClient: rect.right <= root.clientWidth - 10
                    };
                })()
                """, web) as? [String: Any]
            let fields = ["leftInset", "rightInset", "bottomInset", "belowReference", "minimumHeight",
                          "textColor", "backgroundColor", "ellipsis", "noHorizontalOverflow"]
            let missing = fields.filter { valid?[$0] as? Bool != true }
            let after = valid?["viewport"] as? [Int]
            let unchangedWidth = before.map { $0 == after } ?? false
            let deltas = after.flatMap { sizes in
                sizes.count == 3 ? "innerMinusClient=\(sizes[1] - sizes[0]) scrollMinusClient=\(sizes[2] - sizes[0]) "
                    + "scrollMinusInner=\(sizes[2] - sizes[1])" : nil
            } ?? "viewportDeltas=unavailable"
            let theme = appearance == .aqua ? "light" : "dark"
            let widthEvidence = ["verticalOverflow", "rootScrolls", "verticalScrollbarForced",
                                 "visualWidthMatchesClient", "tooltipFitsClient"].map { key in
                "\(key)=\((valid?[key] as? Bool).map(String.init) ?? "unavailable")"
            }.joined(separator: " ")
            XCTAssertTrue(missing.isEmpty,
                          "MD2_FOOTNOTE_LAYOUT theme=\(theme) failed=\(missing.joined(separator: ",")) "
                          + "unchangedWidth=\(unchangedWidth) \(deltas) \(widthEvidence)")
            try capture("footnote-\(appearance.rawValue)", web)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: h.window.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            web.keyDown(with: event)
            try h.waitForPage("!\(tip) && document.activeElement === \(ref) && !\(ref).hasAttribute('aria-describedby')",
                              in: web, context: "Escape leaves the reference focused")
        }
    }

    @MainActor
    func testNearBottomAppearsAboveLinkAndScrollDismissesIt() throws {
        let h = InteractionTestWindow()
        defer { h.close() }
        let filler = String(repeating: "Paragraph.\n\n", count: 14)
        let web = try mount(filler + "Reference[^x]\n\n" + filler + "[^x]: Cost $x^2$ today", h)
        _ = try h.js("""
            window.scrollBy(0, \(ref).getBoundingClientRect().bottom - innerHeight + 15);
            true
            """, web)
        try h.waitForPage("!!document.querySelector('section.footnotes .katex') && \(ref).getBoundingClientRect().bottom > innerHeight - 20",
                          in: web, context: "typeset note and reference near viewport bottom", observation: .footnoteBottom)
        try h.dragMouse(to: midpoint(ref, web, h), in: web)
        try h.waitForPage("!!\(tip)", in: web, context: "note above reference", observation: .footnoteAbove)
        XCTAssertTrue(try h.js("\(tip).getAttribute('aria-label')", web) as? String == "Cost x^2 today",
                      "Bottom reference exposes the exact typeset label")
        XCTAssertEqual(try h.js("\(tip).getBoundingClientRect().bottom < \(ref).getBoundingClientRect().top", web) as? Bool, true)
        _ = try h.js("window.scrollBy(0, 80); true", web)
        try h.waitForPage("!\(tip)", in: web, context: "scroll dismisses the note", observation: .footnoteAbove)
    }

    @MainActor
    func testLiveUpdateClosesStaleTooltipAndFindSeesOnlyTheNewDefinition() throws {
        let h = InteractionTestWindow()
        defer { h.close() }
        let source = "Read here[^a]\n\n[^a]: original"
        let web = try mount(source, h, live: true)
        let hosting = try XCTUnwrap(h.window.contentView?.subviews.first as? NSHostingView<MarkdownPreviewView>)
        _ = try h.js("window.savedRef = \(ref); window.savedRef.focus(); true", web)
        try h.waitForPage("\(tip)?.getAttribute('aria-label') === 'original'", in: web, context: "original note")
        hosting.rootView = preview(source.replacingOccurrences(of: "original", with: "changed"), live: true)
        try h.waitForPage("!\(tip) && document.querySelector('section.footnotes li').textContent.includes('changed')",
                          in: web, context: "live update cleared old note")
        XCTAssertEqual(try h.js("window.savedRef === \(ref)", web) as? Bool, true)
        _ = try h.js("\(ref).blur(); \(ref).focus(); true", web)
        try h.waitForPage("\(tip)?.getAttribute('aria-label') === 'changed'", in: web, context: "updated definition")
        let coordinator = try XCTUnwrap(web.navigationDelegate as? MarkdownPreviewView.Coordinator)
        coordinator.runFindWhenReady("changed", in: web)
        try h.waitForPage("!\(tip) && \(PreviewFindRanges.count) === 1 && \(PreviewFindRanges.firstText) === 'changed'",
                          in: web, context: "Find dismisses preview and reveals the one real match")
    }

    @MainActor
    private func preview(_ source: String, live: Bool) -> MarkdownPreviewView {
        let rendered = MarkdownRenderer().render(source, assetMode: .appScheme)
        return MarkdownPreviewView(html: rendered.html, bodyHTML: rendered.body, baseURL: nil, liveUpdate: live,
            jumpHeadingID: .constant(nil), jumpFraction: .constant(nil), jumpAnchor: .constant(nil),
            findQuery: .constant(""), findNavigation: .constant(nil), focusToken: nil)
    }

    @MainActor
    private func mount(_ source: String, _ h: InteractionTestWindow, live: Bool = false) throws -> WKWebView {
        h.host(preview(source, live: live), width: 360, height: 320)
        let web = try XCTUnwrap(h.descendants(WKWebView.self).first)
        try h.waitForPage("!!\(ref) && innerWidth === 360", in: web, context: "narrow preview with footnote")
        return web
    }

    @MainActor
    private func capture(_ name: String, _ web: WKWebView) throws {
        guard let directory = ProcessInfo.processInfo.environment["MD2_INTERACTION_EVIDENCE_DIR"] else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        let done = expectation(description: "capture \(name)")
        var screenshot: NSImage?
        web.takeSnapshot(with: configuration) { image, _ in screenshot = image; done.fulfill() }
        wait(for: [done], timeout: 8)
        let frame = try XCTUnwrap(screenshot?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: frame).representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }

    @MainActor
    private func midpoint(_ anchor: String, _ web: WKWebView, _ h: InteractionTestWindow) throws -> NSPoint {
        let xy = try XCTUnwrap(try h.js("""
            (() => {
                const box = \(anchor).getBoundingClientRect();
                return [box.x + box.width / 2, box.y + box.height / 2];
            })()
            """, web) as? [Double])
        return NSPoint(x: xy[0], y: xy[1])
    }
}
