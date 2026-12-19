import AppKit
import MD2Core
import SwiftUI
import WebKit
import XCTest
@testable import MD2App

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
        let before = try h.js("document.body.innerText", web) as? String
        try h.dragMouse(to: point, in: web)
        try h.waitForPage("!!\(tip)", in: web, context: "native hover on the second reference")
        XCTAssertEqual(try h.js("\(tip).getAttribute('aria-label')", web) as? String, "说明 链接 <img src=x> 第二行")
        XCTAssertEqual(try h.js("\(tip).childNodes.length", web) as? Int, 0)
        XCTAssertEqual(try h.js("document.body.innerText", web) as? String, before)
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
            _ = try h.js("\(ref).focus(); true", web)
            try h.waitForPage("!!\(tip) && \(ref).getAttribute('aria-describedby') === \(tip).id",
                              in: web, context: "focused footnote is described by its tooltip")
            let valid = try h.js("""
                (() => {
                    const tip = \(tip), rect = tip.getBoundingClientRect(), style = getComputedStyle(tip);
                    // innerWidth includes the scrollbar when it is always visible.
                    const root = document.documentElement;
                    return rect.left >= 10 && rect.right <= root.clientWidth - 10 && rect.bottom <= root.clientHeight - 10 &&
                        rect.top > \(ref).getBoundingClientRect().bottom && rect.height >= 45 &&
                        style.color === getComputedStyle(document.body).color &&
                        style.backgroundColor === getComputedStyle(document.body).backgroundColor &&
                        tip.getAttribute('aria-label').endsWith('…') &&
                        root.scrollWidth === root.clientWidth;
                })()
                """, web)
            XCTAssertEqual(valid as? Bool, true)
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
                          in: web, context: "typeset note and reference near viewport bottom")
        try h.dragMouse(to: midpoint(ref, web, h), in: web)
        try h.waitForPage("!!\(tip)", in: web, context: "note above reference")
        XCTAssertEqual(try h.js("\(tip).getAttribute('aria-label')", web) as? String, "Cost x^2 today")
        XCTAssertEqual(try h.js("\(tip).getBoundingClientRect().bottom < \(ref).getBoundingClientRect().top", web) as? Bool, true)
        _ = try h.js("window.scrollBy(0, 80); true", web)
        try h.waitForPage("!\(tip)", in: web, context: "scroll dismisses the note")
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
