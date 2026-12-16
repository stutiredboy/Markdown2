import AppKit
import MD2Core
import SwiftUI
import WebKit
import XCTest
@testable import MD2App

final class NarrowPreviewGUITests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
                          "Requires a native preview and pasteboard.")
    }

    @MainActor func testBareHashAndAutomaticLinkWrapAndCopyWithoutPageOverflow() throws {
        try NativeTestClipboard.preparePreview(#function) {
            try NativeTestClipboard.requireAvailable()
            let gate = try hostGate(sample: .bare, method: #function)
            let previousPolicy = try prepareKeyWindowHost()
            defer { _ = NSApp.setActivationPolicy(previousPolicy) }
            let hash = String(repeating: "0123456789abcdef", count: 4)
            let url = "https://example.test/" + hash
            let documents: [(label: String, text: String, selector: String, href: String?, sample: PreviewCopySample)] = [
                ("bare hash", hash, "main p", nil, .bare),
                ("automatic link", url, "main p a", url, .link)
            ]
            for document in documents {
                try NativeTestClipboard.requireAvailable()
                let admission = try copyAdmission(document.sample, method: #function)
                try admission.requireGate(gate)
                let launch = try hostedLaunch(admission, sample: document.sample)
                try gate?.authorizeWindow()
                let host = InteractionTestWindow()
                var closed = false
                defer {
                    if !closed { closeFailedPreview(host, sample: document.sample, gate: gate) }
                }
                let web = try mountPreview(document.text, target: document.selector, in: host, gate: gate,
                                           activateAfterWindowEvents: true)
                let geometry = try XCTUnwrap(try host.js("""
                    (() => {
                        const root = document.documentElement, body = document.body;
                        const scrolling = document.scrollingElement;
                        const target = document.querySelector('\(document.selector)');
                        const range = document.createRange();
                        range.selectNodeContents(target);
                        const fragments = [...range.getClientRects()].filter(rect => rect.width > 0 && rect.height > 0);
                        const lines = new Set(fragments.map(rect => rect.top)).size;
                        const fits = fragments.every(rect => rect.left >= 0 && rect.right <= innerWidth);
                        scrolling.scrollLeft = scrolling.scrollWidth;
                        const horizontalScroll = scrolling.scrollLeft;
                        scrolling.scrollLeft = 0;
                        getSelection().removeAllRanges();
                        getSelection().addRange(range);
                        \(Self.rememberCopyRange)
                        return {viewport: innerWidth, root: root.scrollWidth, body: body.scrollWidth,
                                main: document.querySelector('main').scrollWidth, lines, fits: Number(fits), horizontalScroll};
                    })()
                    """, web) as? [String: Int])
                let viewport = try XCTUnwrap(geometry["viewport"])
                let width = try XCTUnwrap(geometry["root"])
                let body = try XCTUnwrap(geometry["body"])
                let main = try XCTUnwrap(geometry["main"])
                let lines = try XCTUnwrap(geometry["lines"])
                let scroll = try XCTUnwrap(geometry["horizontalScroll"])
                let copied = try copySelection(document.text, from: web, in: host, method: #function,
                                               sample: document.sample, gate: gate, launch: launch)
                let href = try host.js("document.querySelector('main a')?.getAttribute('href') ?? ''", web) as? String
                print("420 CSS px, 16 px body, \(document.label): viewport=\(viewport), root=\(width), body=\(body), main=\(main), "
                      + "lines=\(lines), horizontal scroll=\(scroll), exact native copy=\(copied), exact href=\(href == (document.href ?? ""))")
                XCTAssertEqual(viewport, 420, document.label)
                XCTAssertEqual(width, viewport, document.label)
                XCTAssertEqual(body, viewport, document.label)
                XCTAssertEqual(main, viewport, document.label)
                XCTAssertEqual(geometry["fits"], 1, document.label)
                XCTAssertGreaterThan(lines, 1, document.label)
                XCTAssertEqual(scroll, 0, document.label)
                XCTAssertTrue(copied, document.label)
                XCTAssertEqual(href, document.href ?? "", document.label)
                closed = true
                try closePreview(host, sample: document.sample, method: #function, gate: gate, launch: launch)
            }
        }
    }

    @MainActor func testLongInlineHashWrapsAndCopiesExactlyWhileWideBlocksScrollLocally() throws {
        try NativeTestClipboard.preparePreview(#function) {
            try NativeTestClipboard.requireAvailable()
            let gate = try hostGate(sample: .code, method: #function)
            let launch = PreviewHostedLaunch.requested(ProcessInfo.processInfo.environment)
                ? try hostedLaunch(copyAdmission(.code, method: #function), sample: .code) : nil
            let previousPolicy = try prepareKeyWindowHost()
            defer { _ = NSApp.setActivationPolicy(previousPolicy) }
            let hash = String(repeating: "0123456789abcdef", count: 4)
            let source = """
                Verify the checksum `\(hash)` before opening the document.

                | First column | Second column | Third column |
                | --- | --- | --- |
                | \(hash) | \(hash) | \(hash) |

                ```
                \(hash)\(hash)
                ```
                """
            try NativeTestClipboard.requireAvailable()
            try gate?.authorizeWindow()
            let host = InteractionTestWindow()
            var closed = false
            defer {
                if !closed { closeFailedPreview(host, sample: .code, gate: gate) }
            }
            var readyDeadline: ContinuousClock.Instant?
            let mountCheck: (() throws -> Void)? = launch.map { launch in
                {
                    do { try launch.check() } catch {
                        Self.reportHostedCode(.ready, .launch)
                        throw error
                    }
                    let limit = readyDeadline ?? ContinuousClock.now + .seconds(5)
                    readyDeadline = limit
                    guard ContinuousClock.now < limit else {
                        Self.reportHostedCode(.ready, .viewport)
                        throw ClipboardFault.expired
                    }
                }
            }
            let web = try mountPreview(source, target: "main p code", in: host, gate: gate,
                                       activateAfterWindowEvents: true, hostedCodeCheck: mountCheck)
            if let mountCheck {
                try selectHostedCode(hash, in: web, host: host, deadline: try XCTUnwrap(readyDeadline), checkLaunch: mountCheck)
            } else {
                let geometry = try XCTUnwrap(try host.js("""
                    (() => {
                        const paragraph = document.querySelector('main p');
                        const range = document.createRange();
                        range.selectNodeContents(paragraph);
                        const proseFits = [...range.getClientRects()].every(r => r.left >= 0 && r.right <= innerWidth);
                        const target = paragraph.querySelector('code');
                        range.selectNodeContents(target);
                        getSelection().removeAllRanges();
                        getSelection().addRange(range);
                        \(Self.rememberCopyRange)
                        return {page: document.documentElement.scrollWidth, lines: range.getClientRects().length,
                                proseFits: Number(proseFits)};
                    })()
                    """, web) as? [String: Int])
                XCTAssertEqual(geometry["page"], 420)
                XCTAssertEqual(geometry["proseFits"], 1)
                let lines = try XCTUnwrap(geometry["lines"])
                XCTAssertGreaterThan(lines, 1)
                print("420 CSS px preview: 64-character inline-code hash spans \(lines) lines, page width \(try XCTUnwrap(geometry["page"])) px.")
            }
            let copied = try copySelection(hash, from: web, in: host, method: #function,
                                           sample: .code, gate: gate, launch: launch)
            XCTAssertTrue(copied, "native copy preserves the exact inline selection")
            for selector in ["table", "pre"] {
                let block = try XCTUnwrap(try host.js("""
                    (() => {
                        const block = document.querySelector('\(selector)');
                        const { clientWidth, scrollWidth } = block;
                        block.scrollLeft = scrollWidth;
                        return {clientWidth, scrollWidth, scrollLeft: block.scrollLeft, pageScroll: scrollX,
                                scrollable: Number(['auto', 'scroll'].includes(getComputedStyle(block).overflowX)),
                                fits: Number(block.getBoundingClientRect().right <= innerWidth)};
                    })()
                    """, web) as? [String: Int])
                let clientWidth = try XCTUnwrap(block["clientWidth"])
                let scrollWidth = try XCTUnwrap(block["scrollWidth"])
                let scrollLeft = try XCTUnwrap(block["scrollLeft"])
                let pageScroll = try XCTUnwrap(block["pageScroll"])
                print("420 CSS px preview, \(selector): client width=\(clientWidth), content width=\(scrollWidth), block scroll=\(scrollLeft), page scroll=\(pageScroll)")
                XCTAssertEqual(block["scrollable"], 1, selector)
                XCTAssertEqual(block["fits"], 1, selector)
                XCTAssertGreaterThan(scrollWidth, clientWidth, selector)
                XCTAssertGreaterThan(scrollLeft, 0, selector)
                XCTAssertEqual(pageScroll, 0, selector)
            }
            closed = true
            try closePreview(host, sample: .code, method: #function, gate: gate, launch: launch)
        }
    }


    @MainActor func testCopyContextRequiresTheOriginalKeyWindowAndRange() throws {
        let previousPolicy = try prepareKeyWindowHost()
        defer { _ = NSApp.setActivationPolicy(previousPolicy) }
        let hash = String(repeating: "0123456789abcdef", count: 4)
        let url = "https://example.test/" + hash
        for (source, target, expected) in [(hash, "main p", hash), (url, "main p a", url),
                                           ("Value: " + String(UnicodeScalar(96)) + hash + String(UnicodeScalar(96)), "main p code", hash)] {
            let host = InteractionTestWindow()
            defer { host.close() }
            let web = try mountPreview(source, target: target, in: host, activateAfterWindowEvents: true)
            try selectForContextTest(target, in: web, host: host)
            let result = try previewCopyContext(json(expected), from: web, in: host.window,
                                                operation: { 1 }, checkCurrent: deadline(), reportFailure: true)
            XCTAssertTrue(result)
        }

        enum Interference: CaseIterable {
            case nonKey, otherResponder, lostKey, newPage, newNode, sameTextAtDifferentOffset
            case rangeCount, changedEnd, expired, oldOperation
        }
        for interference in Interference.allCases {
            let repeated = interference == .sameTextAtDifferentOffset
            let host = InteractionTestWindow()
            defer { host.close() }
            let target = "main p"
            let web = try mountPreview(repeated ? "\(hash) \(hash)" : hash, target: target, in: host,
                                       activateAfterWindowEvents: true)
            try selectForContextTest(target, atTextOffset: repeated ? 0 : nil, in: web, host: host)
            let expectedJS = try json(hash)
            guard try previewCopyContext(expectedJS, from: web, in: host.window,
                                         operation: { 1 }, checkCurrent: deadline(), reportFailure: true) else {
                XCTFail("regression fixture must start with a valid context")
                continue
            }
            let beforeRead: String?
            switch interference {
            case .nonKey:
                host.window.orderOut(nil)
                XCTAssertFalse(host.window.isKeyWindow)
                beforeRead = nil
            case .otherResponder:
                let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
                host.window.contentView?.addSubview(field)
                XCTAssertTrue(host.window.makeFirstResponder(field))
                XCTAssertTrue(host.window.isKeyWindow)
                beforeRead = nil
            case .newPage:
                web.reload()
                try host.waitForPage("!window.__md2TestCopy && document.querySelector('main p')?.textContent === \(expectedJS)",
                                     in: web, context: "changed test document")
                beforeRead = nil
            case .newNode:
                beforeRead = """
                    const old = window.__md2TestCopy.target, newNode = old.cloneNode(true);
                    old.replaceWith(newNode);
                    r.selectNodeContents(newNode);
                    valid = !old.isConnected && r.toString() === \(expectedJS);
                    """
            case .sameTextAtDifferentOffset:
                beforeRead = """
                    const node = window.__md2TestCopy.start, size = \(hash.utf16.count);
                    r.setStart(node, size + 1); r.setEnd(node, size * 2 + 1);
                    valid = r.startOffset !== window.__md2TestCopy.startOffset && r.toString() === \(expectedJS);
                    """
            case .rangeCount:
                beforeRead = """
                    Object.defineProperty(s, 'rangeCount', {value: 2});
                    valid = s.rangeCount === 2;
                    """
            case .changedEnd:
                beforeRead = """
                    const w = window.__md2TestCopy;
                    r.setEnd(w.target.firstChild, w.target.firstChild.length - 1);
                    valid = r.startContainer === w.start && r.startOffset === w.startOffset && r.endContainer !== w.end;
                    """
            case .lostKey, .expired, .oldOperation:
                beforeRead = nil
            }
            if let beforeRead {
                let injected = try host.js("""
                    (() => {
                        const s = getSelection(), r = s.getRangeAt(0).cloneRange();
                        let valid = false;
                        \(beforeRead)
                        if (s.rangeCount === 1) { s.removeAllRanges(); s.addRange(r); }
                        return valid;
                    })()
                    """, web) as? Bool
                XCTAssertEqual(injected, true, "interference was installed")
            }

            let timeLimit = deadline()
            var checked = false
            var operation = 1
            let evaluate = {
                try self.previewCopyContext(expectedJS, from: web, in: host.window, operation: { operation }, checkCurrent: {
                    try timeLimit()
                    checked = true
                    switch interference {
                    case .lostKey:
                        if host.window.isKeyWindow { host.window.orderOut(nil) }
                    case .expired:
                        throw ClipboardFault.expired
                    case .oldOperation:
                        operation = 2
                    default: break
                    }
                })
            }
            if interference == .expired {
                XCTAssertThrowsError(try evaluate()) { XCTAssertEqual($0 as? ClipboardFault, .expired) }
            } else {
                XCTAssertFalse(try evaluate(), String(describing: interference))
            }
            if interference == .lostKey || interference == .expired || interference == .oldOperation {
                XCTAssertTrue(checked, "read-only callback lifecycle was exercised")
            }
        }
    }

    @MainActor private func selectForContextTest(_ selector: String, atTextOffset offset: Int? = nil,
                                                 in web: WKWebView, host: InteractionTestWindow) throws {
        let targetRange = offset.map {
            "range.setStart(target.firstChild, \($0)); range.setEnd(target.firstChild, \($0 + 64));"
        } ?? "range.selectNodeContents(target);"
        _ = try host.js("""
            (() => {
                const target = document.querySelector('\(selector)'), range = document.createRange();
                \(targetRange)
                getSelection().removeAllRanges();
                getSelection().addRange(range);
                \(Self.rememberCopyRange)
            })()
            """, web)
    }

    private func json(_ value: String) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    private func deadline() -> () throws -> Void {
        let end = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        return { if DispatchTime.now().uptimeNanoseconds >= end { throw ClipboardFault.expired } }
    }

    @MainActor private func prepareKeyWindowHost() throws -> NSApplication.ActivationPolicy {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        guard app.setActivationPolicy(.regular) else { throw ClipboardFault.context }
        app.finishLaunching()
        return previous
    }

    @MainActor private func copyAdmission(_ sample: PreviewCopySample, method: String) throws -> PreviewCopyAdmission {
        try NativeTestClipboard.preparePreview(method) {
            try PreviewCopyAdmission.prepare(source: #filePath,
                bundle: Bundle(for: NarrowPreviewGUITests.self).bundleURL, sample: sample, method: method,
                environment: ProcessInfo.processInfo.environment)
        }
    }

    @MainActor private func hostGate(sample: PreviewCopySample, method: String) throws -> PreviewHostGate? {
        let gate = try PreviewHostGate.open(copyAdmission(sample, method: method), source: #filePath)
        try gate?.authorizeWindow()
        return gate
    }

    @MainActor private func mountPreview(_ source: String, target: String, in host: InteractionTestWindow,
                                         gate: PreviewHostGate? = nil, activateAfterWindowEvents: Bool = false,
                                         hostedCodeCheck: (() throws -> Void)? = nil) throws -> WKWebView {
        let document = MarkdownRenderer().render(source, assetMode: .appScheme)
        let preview = MarkdownPreviewView(
            html: document.html, bodyHTML: document.body, baseURL: nil,
            jumpHeadingID: .constant(nil), jumpFraction: .constant(nil), jumpAnchor: .constant(nil),
            findQuery: .constant(""), findNavigation: .constant(nil), focusToken: nil,
            typography: TypographySettings(fontSize: 16)
        )
        try gate?.authorizeWindow()
        host.host(preview, width: 420)
        let web = try XCTUnwrap(host.descendants(WKWebView.self).first)
        let predicate = "innerWidth === 420 && getComputedStyle(document.body).fontSize === '16px' && !!document.querySelector('\(target)')"
        if let gate {
            try host.waitForSupervisedPreview(predicate, in: web, check: gate.check,
                authorize: { _ in try gate.authorizeWindow() },
                activate: { _ in NSApp.activate(ignoringOtherApps: true) })
        } else {
            let activate = {
                NSApp.activate(ignoringOtherApps: true)
                host.window.makeKeyAndOrderFront(nil)
            }
            let shouldActivate = !activateAfterWindowEvents && !host.window.isKeyWindow
            if shouldActivate { activate() }
            let sample = PreviewCopySample.allCases.first { $0.selector == target }
            try host.waitForPage(predicate, in: web, context: "420 CSS px preview and 16 px body in the key test window",
                                 requireKeyWindow: true, supervisedCheck: hostedCodeCheck,
                                 activateOrdinaryWindow: activateAfterWindowEvents ? activate : nil,
                                 observation: hostedCodeCheck == nil
                                    ? sample.map { .narrow($0, activationRequested: shouldActivate) } : nil)
        }
        try Self.setPreviewResponder(authorize: gate.map { $0.authorizeWindow },
                                     request: { host.window.makeFirstResponder(web) },
                                     ownsFocus: { ownsCopyFocus(web, window: host.window) })
        return web
    }

    private enum HostedCodeStage: String { case ready, native, context, pin, bound }
    private enum HostedCodeReason: String {
        case launch, focus, navigation, viewport, range, geometry, font, sheets, theme, bridge, model, other
    }

    private static func reportHostedCode(_ stage: HostedCodeStage, _ reason: HostedCodeReason) {
        print("MD2_PREVIEW_HOSTED_CONTEXT sample=code stage=\(stage.rawValue) reason=\(reason.rawValue)")
    }

    @MainActor static func waitForHostedCode(check: () throws -> Void, measure: () throws -> Bool,
                                             yield: () -> Void) throws {
        while true {
            try check()
            let ready = try measure()
            try check()
            if ready { return }
            yield()
        }
    }

    @MainActor private func selectHostedCode(_ hash: String, in web: WKWebView, host: InteractionTestWindow,
                                             deadline: ContinuousClock.Instant, checkLaunch: () throws -> Void) throws {
        func fail(_ reason: HostedCodeReason, fault: ClipboardFault = .context) throws -> Never {
            Self.reportHostedCode(.ready, reason)
            throw fault
        }
        guard let coordinator = web.navigationDelegate as? MarkdownPreviewView.Coordinator,
              let navigation = coordinator.documentLoader.currentNavigation, let page = web.url,
              PreviewCopyRepresentations.isPreviewPage(page) else { try fail(.navigation) }
        var waiting: HostedCodeReason = .viewport
        func check() throws {
            guard ContinuousClock.now < deadline else { try fail(waiting, fault: .expired) }
            try checkLaunch()
            guard web.window === host.window, web.navigationDelegate === coordinator,
                  coordinator.documentLoader.currentNavigation === navigation,
                  coordinator.documentLoader.documentPageURL == page, web.url == page
            else { try fail(.navigation) }
        }
        func nativePending() -> HostedCodeReason? {
            if !ForegroundTestWindow.isReady(host.window, target: web) || !ownsCopyFocus(web, window: host.window) {
                return .focus
            }
            if !coordinator.resourceContextIsActive || !coordinator.viewportIsReady || coordinator.hasContentInFlight {
                return .viewport
            }
            return nil
        }
        func measure(select: Bool) throws -> Bool {
            if let reason = nativePending() {
                if select { try fail(reason) }
                waiting = reason
                return false
            }
            var reply: Result<Any, Error>?
            web.callAsyncJavaScript(PreviewCopyDOM.hostedCodeReadiness, arguments: [
                "page": page.absoluteString, "expected": hash, "select": select
            ], in: nil, in: .page) { reply = $0 }
            while reply == nil {
                try check()
                if select, let reason = nativePending() { try fail(reason) }
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            try check()
            guard case let .success(value)? = reply, let result = value as? [String: String],
                  let state = result["state"], let reason = result["reason"].flatMap(HostedCodeReason.init(rawValue:))
            else { try fail(.bridge) }
            if state == "ready" {
                if let pending = nativePending() { try fail(pending) }
                return true
            }
            if state != "waiting" || select { try fail(reason) }
            waiting = reason
            return false
        }
        try Self.waitForHostedCode(check: check, measure: { try measure(select: false) }, yield: {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        })
        _ = try measure(select: true)
    }

    @MainActor static func setPreviewResponder(authorize: (() throws -> Void)?,
                                              request: () -> Bool, ownsFocus: () -> Bool) throws {
        try authorize?()
        guard request(), authorize == nil || ownsFocus() else { throw ClipboardFault.context }
    }

    @MainActor private func closePreview(_ host: InteractionTestWindow, sample: PreviewCopySample, method: String,
                                         gate: PreviewHostGate?, launch: PreviewHostedLaunch?) throws {
        host.close()
        print("MD2_PREVIEW_CLOSE sample=\(sample.rawValue) returned=true")
        if let gate {
            let orderedOut = previewOrderedOut(host)
            print("MD2_PREVIEW_WINDOW sample=\(sample.rawValue) orderedOut=\(orderedOut)")
            guard orderedOut else { throw ClipboardFault.cleanup }
            try gate.check()
        }
        if let launch {
            guard previewOrderedOut(host) else { throw ClipboardFault.cleanup }
            try launch.check()
        }
        guard NativeTestClipboard.verifyLast(method, authorize: launch.map { $0.check })
        else { throw ClipboardFault.cleanup }
        print("MD2_PREVIEW_CLOSE sample=\(sample.rawValue) verified=true")
    }

    @MainActor private func closeFailedPreview(_ host: InteractionTestWindow, sample: PreviewCopySample, gate: PreviewHostGate?) {
        host.close()
        if gate != nil {
            print("MD2_PREVIEW_ABORTED_WINDOW sample=\(sample.rawValue) orderedOut=\(previewOrderedOut(host))")
        }
    }

    @MainActor private func previewOrderedOut(_ host: InteractionTestWindow) -> Bool {
        !host.window.isVisible && !host.window.isKeyWindow && host.window.contentView == nil
    }

    private static let rememberCopyRange = """
        window.__md2TestCopy = { document, target, range, url: document.URL, start: range.startContainer,
            startOffset: range.startOffset, end: range.endContainer, endOffset: range.endOffset,
            text: target.firstChild, parent: target.parentElement };
        """

    @MainActor private struct PreparationProbe {
        let page: URL
        let href: String?
        let plan: (() throws -> Void) throws -> DedicatedContentPlan
        let context: (() -> Int, () throws -> Void) throws -> Bool
        let styles: (() throws -> Void) throws -> [String: Set<String>]
    }

    @MainActor private func preparationProbe(_ expected: String, web: WKWebView, host: InteractionTestWindow,
                                              sample: PreviewCopySample, supervised: Bool,
                                              evidence: PreviewPreparationEvidence?, hostedCode: Bool = false) throws -> PreparationProbe {
        guard let page = web.url, PreviewCopyRepresentations.isPreviewPage(page) else {
            evidence?.mark(.page, .rejected)
            if hostedCode { Self.reportHostedCode(.pin, .navigation) }
            throw ClipboardFault.context
        }
        evidence?.mark(.page, .ok)
        let expectedJS = try json(expected), pageJS = try json(page.absoluteString)
        let href = sample == .link ? expected : nil
        var pinned: DedicatedContentPlan?
        var pinnedOrder: String?
        @MainActor func fail<T>(_ step: PreviewPreparationEvidence.Step,
                                 _ result: PreviewPreparationEvidence.Result = .rejected,
                                 bound: Bool, reason: HostedCodeReason = .bridge) throws -> T {
            evidence?.mark(step, result, bound: bound)
            if hostedCode { Self.reportHostedCode(bound ? .bound : .pin, reason) }
            throw ClipboardFault.context
        }

        @MainActor func provePlan(check: () throws -> Void) throws -> DedicatedContentPlan {
            let bound = pinned != nil
            guard web.url == page else { return try fail(.page, bound: bound, reason: .navigation) }
            guard ownsCopyFocus(web, window: host.window) else { return try fail(.focus, bound: bound, reason: .focus) }
            let html = MarkdownRenderer().render(DedicatedContentPlan.markdown(sample), assetMode: .appScheme).html
            guard let author = PreviewCopyDOM.authorCSS(html),
                  let hostStyles = PreviewCopyDOM.hostStyles(gutter: MarkdownPreviewView.lineNumberGutterScript(showsLineNumbers: false),
                                                            search: PreviewTextSearch.script)
            else {
                if hostedCode { Self.reportHostedCode(bound ? .bound : .pin, .sheets) }
                throw ClipboardFault.preparation
            }
            let arguments: [String: Any] = [
                "selector": sample.selector, "sample": sample.rawValue, "page": page.absoluteString,
                "expected": expected, "keys": DedicatedContentPlan.fontKeys,
                "asset": BundledWebAsset.katexCSS.url.absoluteString, "author": author,
                "typography": TypographySettings(fontSize: 16).previewCSS, "hostStyles": hostStyles,
                "bridgeStyles": [PreviewBridgeStyleContract.tableResize, PreviewBridgeStyleContract.footnote],
                "binding": bound ? "check" : "pin", "diagnose": true, "hostedCodeProof": hostedCode
            ]
            var result: Result<Any, Error>?
            try check()
            web.callAsyncJavaScript(PreviewCopyDOM.probe, arguments: arguments, in: nil, in: .page) { result = $0 }
            while result == nil {
                try check()
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            try check()
            guard case let .success(value)? = result else { return try fail(.bridge, .jsError, bound: bound) }
            guard let proof = value as? [String: String] else { return try fail(.bridge, .wrongShape, bound: bound) }
            if hostedCode, proof["failure"] != nil {
                return try fail(.bridge, bound: bound, reason: proof["reason"].flatMap(HostedCodeReason.init(rawValue:)) ?? .bridge)
            }
            if let rejected = proof["failure"], let reason = PreviewPreparationEvidence.Result(rawValue: rejected) {
                return try fail(.bridge, reason, bound: bound)
            }
            guard proof.count == 3, let theme = proof["theme"].flatMap(DedicatedContentPlan.Theme.init(rawValue:)),
                  let h = proof["h"], let order = proof["order"], ["gj", "jg"].contains(order)
            else { return try fail(.bridge, .wrongShape, bound: bound) }
            guard web.url == page else { return try fail(.page, bound: bound, reason: .navigation) }
            guard ownsCopyFocus(web, window: host.window) else { return try fail(.focus, bound: bound, reason: .focus) }
            guard web.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == (theme == .dark ? .darkAqua : .aqua)
            else { return try fail(.theme, bound: bound, reason: .theme) }
            evidence?.mark(.bridge, .ok, bound: bound)
            evidence?.mark(.theme, .ok, bound: bound)
            let plan = DedicatedContentPlan(sample: sample, page: page, theme: theme)
            guard plan.evidenceMatches(text: expected, href: href, page: page), Data(h.utf8) == plan.h
            else {
                evidence?.mark(.bytePlan, .rejected, bound: bound)
                if hostedCode { Self.reportHostedCode(bound ? .bound : .pin, .model) }
                throw ClipboardFault.preparation
            }
            if let pinned {
                guard pinned == plan, pinnedOrder == order else { return try fail(.bridge, .sheetIdentity, bound: true, reason: .sheets) }
            } else {
                pinned = plan
                pinnedOrder = order
            }
            evidence?.mark(.bytePlan, .ok, bound: bound)
            return plan
        }

        @MainActor func sameContext(operation: () -> Int, check: () throws -> Void) throws -> Bool {
            let bound = pinned != nil
            guard web.url == page else {
                if hostedCode { Self.reportHostedCode(.context, .navigation) }
                evidence?.mark(.page, .rejected, bound: bound)
                return false
            }
            guard ownsCopyFocus(web, window: host.window)
            else {
                if hostedCode { Self.reportHostedCode(.context, .focus) }
                evidence?.mark(.focus, .rejected, bound: bound)
                return false
            }
            guard try previewCopyContext(expectedJS, from: web, in: host.window,
                    operation: operation, checkCurrent: check, fixedSelector: sample.selector,
                    fixedURL: pageJS, expectedHref: href, hostedCode: hostedCode)
            else { evidence?.mark(.range, .rejected, bound: bound); return false }
            evidence?.mark(.range, .ok, bound: bound)
            if supervised {
                let started = operation()
                let match = try evaluateCopyCheck("""
                    window === top && document.readyState === "complete" &&
                    document.URL === \(pageJS) && window.origin === "md2-doc://document"
                    """, in: web, world: Self.copyWorld, check: check) as? Bool == true
                evidence?.mark(.isolatedWorld, match ? .ok : .rejected, bound: bound)
                guard match, operation() == started else { return false }
                if let pinned {
                    guard try provePlan(check: check) == pinned, operation() == started else { return false }
                }
            }
            let match = web.url == page && ownsCopyFocus(web, window: host.window)
            if !match { evidence?.mark(.focus, .rejected, bound: bound) }
            return match
        }

        @MainActor func readStyles(_ check: () throws -> Void) throws -> [String: Set<String>] {
            let keys = String(decoding: try JSONEncoder().encode(PreviewCopyRepresentations.visualProperties.sorted()), as: UTF8.self)
            guard let localStyle = try evaluateCopyCheck("""
                (() => {
                    const names = \(keys), result = {};
                    for (let element = window.__md2TestCopy.target; element; element = element.parentElement) {
                        const computed = getComputedStyle(element);
                        for (const name of names) (result[name] ??= []).push(computed.getPropertyValue(name).trim());
                    }
                    return result;
                })()
                """, in: web, world: .page, check: check) as? [String: [String]]
            else { return try fail(.styleRead, .wrongShape, bound: pinned != nil) }
            evidence?.mark(.styleRead, .ok, bound: pinned != nil)
            return localStyle.mapValues(Set.init)
        }
        return PreparationProbe(page: page, href: href, plan: provePlan, context: sameContext, styles: readStyles)
    }

    @MainActor private func copySelection(_ expected: String, from web: WKWebView, in host: InteractionTestWindow,
                                          method: String, sample: PreviewCopySample,
                                          gate: PreviewHostGate?, launch: PreviewHostedLaunch?) throws -> Bool {
        let admission = try copyAdmission(sample, method: method)
        try admission.requireGate(gate)
        let intent = launch != nil ? "hosted" : (admission.supervised ? "supervised" : "ordinary")
        func trace(_ stage: String) {
            print("MD2_PREVIEW sample=\(sample.rawValue) intent=\(intent) stage=\(stage)")
        }
        trace("planned")
        let evidence = admission.supervised ? PreviewPreparationEvidence() : nil
        let hostedCode = sample == .code && launch != nil
        let probe = try NativeTestClipboard.preparePreview(method) {
            try preparationProbe(expected, web: web, host: host, sample: sample,
                                 supervised: admission.supervised, evidence: evidence, hostedCode: hostedCode)
        }
        let page = probe.page
        let href = probe.href
        let timingToken = UUID().uuidString
        let coordinator = launch == nil ? nil : web.navigationDelegate as? MarkdownPreviewView.Coordinator
        let navigation = coordinator?.documentLoader.currentNavigation
        let appearance = launch == nil ? nil : web.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        var prepared: DedicatedContentPlan?
        var validateBeforeBoard: (() throws -> Void)?

        @MainActor func checkHostedContext() throws {
            guard let launch else { return }
            do { try launch.check() } catch {
                if hostedCode { Self.reportHostedCode(.native, .launch) }
                throw error
            }
            guard ForegroundTestWindow.isReady(host.window, target: web), ownsCopyFocus(web, window: host.window),
                  web.window === host.window else {
                if hostedCode { Self.reportHostedCode(.native, .focus) }
                throw ClipboardFault.context
            }
            guard let coordinator, web.navigationDelegate === coordinator,
                  let navigation, coordinator.documentLoader.currentNavigation === navigation,
                  coordinator.documentLoader.documentPageURL == page, web.url == page else {
                if hostedCode { Self.reportHostedCode(.native, .navigation) }
                throw ClipboardFault.context
            }
            guard coordinator.resourceContextIsActive, coordinator.viewportIsReady, !coordinator.hasContentInFlight else {
                if hostedCode { Self.reportHostedCode(.native, .viewport) }
                throw ClipboardFault.context
            }
            guard let appearance, web.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == appearance else {
                if hostedCode { Self.reportHostedCode(.native, .theme) }
                throw ClipboardFault.context
            }
        }

        return try NativeTestClipboard.run(method, preview: { [self] witness in
            let limit = deadline()
            @MainActor func check() throws {
                try gate?.check()
                try checkHostedContext()
                try limit()
                if let witness {
                    do { try witness.ensureLive() } catch { throw ClipboardFault.witness }
                }
            }
            if launch != nil {
                try admission.checkPeer(witness)
                var policy = try PreviewPolicyFactory.makeHosted(sample: sample, text: expected, href: href, page: page,
                    check: check, context: { try probe.context({ 0 }, check) }, plan: { try probe.plan(check) },
                    reference: { plan, bound in
                        trace("reference-start")
                        let bytes = try hostedRTF(plan, check: check, binding: bound)
                        trace("reference-verified")
                        return bytes
                    }, install: {
                        try installCopyTiming(token: timingToken, page: page, expected: expected, selector: sample.selector,
                                              web: web, check: check, strictRange: true)
                    })
                policy.hostedRejection = { print($0.observation) }
                let content = policy.hosted?.plan
                validateBeforeBoard = {
                    guard try probe.context({ 0 }, check), try probe.plan(check) == content
                    else { throw ClipboardFault.context }
                }
                trace("prepared")
                return policy
            }
            evidence?.mark(.factory, .ok)
            let policy = try PreviewPolicyFactory.make(supervised: admission.supervised, sample: sample,
                text: expected, href: href, page: page, styles: { try probe.styles(check) },
                peer: { try admission.checkPeer(witness) }, version: {
                    let version = Bundle(for: WKWebView.self)
                    return (version.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                            version.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
                }, context: { try probe.context({ 0 }, check) },
                plan: { try probe.plan(check) },
                reference: {
                    do {
                        let bytes = try serviceRTF(expected, href: href, web: web,
                                                   context: { try probe.context({ 0 }, check) }, check: check)
                        evidence?.mark(.reference, .ok, bound: true)
                        return bytes
                    } catch {
                        evidence?.mark(.reference, .rejected, bound: true)
                        throw error
                    }
                },
                install: {
                    let installed = try installCopyTiming(token: timingToken, page: page, expected: expected,
                                                          selector: sample.selector, web: web, check: check)
                    evidence?.mark(.listener, installed ? .ok : .rejected, bound: true)
                    return installed
                },
                reject: { rejection in
                    let missing = rejection.notReached.map(\.rawValue).joined(separator: ",")
                    print("MD2_PREVIEW_REJECT cause=\(rejection.cause.rawValue) field=\(rejection.field?.rawValue ?? "notReached") " +
                          "notReached=\(missing) board=\(rejection.boardShape.map(String.init) ?? "notReached") " +
                          "row=\(rejection.rowShape.map(String.init) ?? "notReached")")
                })
            prepared = policy.dedicatedContent
            if policy.isDedicated {
                validateBeforeBoard = {
                    guard try probe.context({ 0 }, check) else { throw ClipboardFault.context }
                    evidence?.emitting = false
                }
            }
            if policy.isDedicated { print("MD2_TIMING installed=true") }
            trace("prepared")
            return policy
        }, previewEvent: trace, previewCancellation: {
            try gate?.check()
            try checkHostedContext()
        },
           previewRevalidation: { try validateBeforeBoard?() }) { scope, _ in
            @MainActor func current() throws -> Bool {
                try gate?.check()
                try checkHostedContext()
                if admission.supervised, prepared == nil { return false }
                return try probe.context({ scope.operation }, scope.ensureCurrentOperation)
            }
            let operation = scope.operation + 1
            @MainActor func checkTimingBoundary() throws {
                try gate?.check()
                try checkHostedContext()
                try scope.ensureCurrentOperation()
                guard scope.operation == operation, ownsCopyFocus(web, window: host.window) else {
                    throw ClipboardFault.context
                }
            }
            var timing: ControlledPasteboard.PreviewTiming?
            if admission.supervised || launch != nil {
                timing = ControlledPasteboard.PreviewTiming(arm: { [self] in
                    let armed = try callCopyTiming("return globalThis.__md2TrialCopyTiming?.arm(token) === true",
                                                  token: timingToken, web: web, check: checkTimingBoundary) as? Bool == true
                    if admission.supervised { print("MD2_TIMING armed=\(armed)") }
                    return armed
                }, awaitSignal: { [self] in
                    if launch != nil {
                        _ = try callCopyTiming("return await globalThis.__md2TrialCopyTiming?.wait(token) ?? null",
                                               token: timingToken, web: web, check: checkTimingBoundary,
                                               beforeCompletion: { result in
                            guard self.verifyCopyTiming(result, phase: "beforeRead", log: false, requireExited: true)
                            else { throw ClipboardFault.context }
                            try scope.bindHostedCompletion(operation: operation)
                        })
                        return true
                    }
                    let result = try callCopyTiming("return await globalThis.__md2TrialCopyTiming?.wait(token) ?? null",
                                                    token: timingToken, web: web, check: checkTimingBoundary)
                    return verifyCopyTiming(result, phase: "beforeRead", log: admission.supervised)
                }, valid: { [self] in
                    let result = try callCopyTiming("return globalThis.__md2TrialCopyTiming?.peek(token) ?? null",
                                                    token: timingToken, web: web, check: checkTimingBoundary)
                    guard verifyCopyTiming(result, phase: "recheck", log: admission.supervised,
                                           requireExited: launch != nil) else { return false }
                    if launch != nil { return true }
                    return try current()
                })
            }
            try scope.beginCopy(context: current, timing: timing)
            try scope.dispatchCopy(context: current) {
                if let gate, (try? gate.requireForeground()) == nil { return false }
                if admission.supervised { print("MD2_TIMING send=called") }
                let sent = NSApp.sendAction(#selector(NSText.copy(_:)), to: web, from: nil)
                if admission.supervised { print("MD2_TIMING sendReturned=\(sent)") }
                return sent
            }
            if launch != nil { trace("dispatched") }
            while try !scope.pollPreviewCopy() {
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            try scope.observeCopy(context: current)
            return try scope.consumeCopy(expected: expected)
        }
    }


    private func hostedLaunch(_ admission: PreviewCopyAdmission, sample: PreviewCopySample) throws -> PreviewHostedLaunch? {
        try PreviewHostedLaunch.open(admission: admission, sample: sample, source: #filePath,
            bundle: Bundle(for: NarrowPreviewGUITests.self).bundleURL, environment: ProcessInfo.processInfo.environment)
    }

    @MainActor private final class HostedHTMLImport {
        enum State { case waiting, completed(NSAttributedString?), closed }
        var state = State.waiting

        func complete(_ value: NSAttributedString?) {
            guard case .waiting = state else { return }
            state = .completed(value)
        }
    }

    // Created and unwrapped on the main thread within one completion call.
    private struct HostedHTMLValue: @unchecked Sendable {
        let attributedString: NSAttributedString?
    }

    @MainActor private func hostedRTF(_ plan: DedicatedContentPlan, check: () throws -> Void,
                                      binding: () throws -> Void) throws -> Data {
        let fixture = HostedRTFFixture(sample: plan.sample, theme: plan.theme)
        return try PreviewRTFReference.hosted(fixture) { html in
            try binding()
            let result = HostedHTMLImport()
            defer { result.state = .closed }
            NSAttributedString.loadFromHTML(string: html, options: [:]) { value, _, error in
                guard Thread.isMainThread else { return }
                let received = HostedHTMLValue(attributedString: error == nil ? value : nil)
                MainActor.assumeIsolated {
                    result.complete(received.attributedString)
                }
            }
            while case .waiting = result.state {
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                // Keep checking the native host while this independent import
                // completes. The DOM proof runs at either side of the call.
                try check()
            }
            try binding()
            guard case let .completed(value?) = result.state else { throw ClipboardFault.preparation }
            return value
        }
    }

    @MainActor private func installCopyTiming(token: String, page: URL, expected: String, selector: String,
                                              web: WKWebView, check: @escaping () throws -> Void, strictRange: Bool = false) throws -> Bool {
        let result = try callCopyTiming(Self.copyTimingListener, token: token, web: web,
                                        arguments: ["page": page.absoluteString, "expected": expected, "selector": selector,
                                                    "strictRange": strictRange],
                                        check: check)
        return result as? Bool == true
    }

    @MainActor private func callCopyTiming(_ source: String, token: String, web: WKWebView,
                                           arguments: [String: Any] = [:], check: @escaping () throws -> Void,
                                           beforeCompletion: ((Any) throws -> Void)? = nil) throws -> Any {
        var completed: Result<Any, Error>?
        var open = true
        var handlingCompletion = false
        defer { open = false }
        try check()
        web.callAsyncJavaScript(source, arguments: arguments.merging(["token": token]) { _, value in value },
                                in: nil, in: Self.copyWorld, completionHandler: { reply in
            guard open else { return }
            if let beforeCompletion {
                guard completed == nil, !handlingCompletion else {
                    completed = .failure(ClipboardFault.reentry)
                    return
                }
                handlingCompletion = true
                let result = Result {
                    try check()
                    guard case let .success(value) = reply else { throw ClipboardFault.context }
                    try beforeCompletion(value)
                    return value
                }
                handlingCompletion = false
                if completed == nil { completed = result }
            } else {
                completed = reply
            }
        })
        while completed == nil {
            try check()
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        guard let completed else { throw ClipboardFault.context }
        if beforeCompletion != nil, case let .failure(error) = completed { throw error }
        try check()
        if beforeCompletion != nil { return try completed.get() }
        guard case let .success(value) = completed else { throw ClipboardFault.context }
        return value
    }

    private func verifyCopyTiming(_ value: Any, phase: String, log: Bool = true, requireExited: Bool = false) -> Bool {
        let result = value as? [String: Any] ?? [:]
        let known = ["none", "early", "duplicate", "untrusted", "cancelled", "context", "blur"]
        let reason = (result["failure"] as? String).flatMap { known.contains($0) ? $0 : nil } ?? "unavailable"
        func bit(_ field: String) -> Bool { result[field] as? Bool == true }
        let valid = bit("ok") && bit("unique") && bit("trusted") && bit("uncancelled") &&
            bit("context") && bit("signalled") && (!requireExited || bit("dispatchExited")) && reason == "none"
        if log { print("MD2_TIMING phase=\(phase) readyAtRequest=\(bit("readyAtRequest")) signal=\(bit("signalled")) " +
              "unique=\(bit("unique")) trusted=\(bit("trusted")) uncancelled=\(bit("uncancelled")) " +
              "context=\(bit("context")) accepted=\(valid) category=\(reason)") }
        return valid
    }

    private static let copyTimingListener = #"""
const slot = "__md2TrialCopyTiming";
if (globalThis[slot] || typeof MessageChannel !== "function" || window !== top ||
    document.readyState !== "complete" || document.URL !== page) return false;
const doc = document;
const target = doc.querySelector(selector);
const selection = doc.getSelection();
if (!target || !selection || selection.rangeCount !== 1 || selection.toString() !== expected) return false;
const initial = selection.getRangeAt(0);
const start = initial.startContainer, end = initial.endContainer;
const startOffset = initial.startOffset, endOffset = initial.endOffset;
const {anchorNode, anchorOffset, focusNode, focusOffset} = selection;
const href = target.getAttribute("href");
if (!target.contains(start) || !target.contains(end) || !doc.hasFocus()) return false;
let armed = false, event = null, events = 0, signalled = false, failure = "none", channel = null;
let settle;
const ready = new Promise(resolve => { settle = resolve; });

function sameContext() {
    if (window !== top || document !== doc || doc.URL !== page || doc.readyState !== "complete" ||
        !doc.hasFocus() || doc.querySelector(selector) !== target) return false;
    const current = doc.getSelection();
    if (!current || current.rangeCount !== 1 || current.toString() !== expected) return false;
    const range = current.getRangeAt(0);
    if (strictRange && (range !== initial || current.anchorNode !== anchorNode || current.anchorOffset !== anchorOffset ||
        current.focusNode !== focusNode || current.focusOffset !== focusOffset || target.getAttribute("href") !== href)) return false;
    return range.startContainer === start && range.startOffset === startOffset &&
        range.endContainer === end && range.endOffset === endOffset;
}
function stop(reason) {
    if (failure === "none") failure = reason;
    if (channel) {
        channel.port1.close();
        channel.port2.close();
        channel = null;
    }
    settle(false);
}
function copied(candidate) {
    events++;
    if (!armed) return stop("early");
    if (events !== 1) return stop("duplicate");
    if (failure !== "none") return;
    event = candidate;
    if (!event.isTrusted) return stop("untrusted");
    if (event.defaultPrevented) return stop("cancelled");
    if (!sameContext()) return stop("context");
    channel = new MessageChannel();
    channel.port1.onmessage = () => {
        if (failure !== "none") return;
        if (events !== 1 || event !== candidate) return stop("duplicate");
        if (event.defaultPrevented) return stop("cancelled");
        if (strictRange && event.eventPhase !== Event.NONE) return stop("context");
        if (!sameContext()) return stop("context");
        signalled = true;
        channel.port1.close();
        channel.port2.close();
        channel = null;
        settle(true);
    };
    channel.port2.postMessage(null);
}
function snapshot() {
    const context = sameContext();
    const trusted = event?.isTrusted === true;
    const uncancelled = event !== null && !event.defaultPrevented;
    return {ok: failure === "none" && context && events === 1 && trusted && uncancelled && signalled,
            unique: events === 1, trusted, uncancelled, context, signalled, failure,
            dispatchExited: event?.eventPhase === Event.NONE};
}
window.addEventListener("copy", copied, {capture: true, passive: true});
window.addEventListener("blur", event => { if (event.target === window) stop("blur"); }, {passive: true});
globalThis[slot] = Object.freeze({
    arm(value) {
        if (value !== token) return false;
        if (armed || events !== 0 || failure !== "none") return false;
        if (!sameContext()) { stop("context"); return false; }
        armed = true;
        return true;
    },
    async wait(value) {
        if (value !== token || !armed) return null;
        const readyAtRequest = signalled || failure !== "none";
        await ready;
        return {...snapshot(), readyAtRequest};
    },
    peek(value) { return value === token ? snapshot() : null; }
});
return true;
"""#

    @MainActor private static let copyWorld = WKContentWorld.world(name: "MD2PreviewCopyOrigin")

    @MainActor private func evaluateCopyCheck(_ script: String, in web: WKWebView, world: WKContentWorld,
                                             check: () throws -> Void) throws -> Any {
        var completed: Result<Any, Error>?
        web.evaluateJavaScript(script, in: nil, in: world) { completed = $0 }
        while completed == nil {
            try check()
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        try check()
        guard case let .success(value)? = completed else { throw ClipboardFault.context }
        return value
    }

    @MainActor private func serviceRTF(_ text: String, href: String?, web: WKWebView,
                                       context: () throws -> Bool, check: () throws -> Void) throws -> Data {
        let legacyRTF = NSPasteboard.PasteboardType("NeXT Rich Text Format v1.0 pasteboard type")
        let selector = #selector(NSServicesMenuRequestor.writeSelection(to:types:))
        func isRequestor() -> Bool {
            (web.validRequestor(forSendType: legacyRTF, returnType: nil) as AnyObject?) === web
        }
        while !isRequestor() {
            try check()
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        guard web.responds(to: selector), let implementation = web.method(for: selector)
        else { throw ClipboardFault.preparation }
        // The documented Services selector is optional. WKWebView responds to it
        // without declaring formal protocol conformance.
        typealias Service = @convention(c) (AnyObject, Selector, NSPasteboard, NSArray) -> ObjCBool
        let writeSelection = unsafeBitCast(implementation, to: Service.self)
        func namedReference() throws -> Data {
            try check()
            guard try context(), isRequestor() else { throw ClipboardFault.preparation }
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            guard writeSelection(web, selector, board, [legacyRTF.rawValue] as NSArray).boolValue
            else { throw ClipboardFault.preparation }
            let generation = board.changeCount
            guard let bytes = board.data(forType: .rtf), board.changeCount == generation,
                  try context() else { throw ClipboardFault.preparation }
            try check()
            return bytes
        }
        let first = try namedReference()
        guard try namedReference() == first, Self.serviceReferenceMatches(first, text: text, href: href)
        else { throw ClipboardFault.preparation }
        return first
    }

    @MainActor private static func serviceReferenceMatches(_ bytes: Data, text: String, href: String?) -> Bool {
        PreviewRTFReference.matches(bytes, text: text, href: href)
    }

    @MainActor private func ownsCopyFocus(_ web: WKWebView, window: NSWindow) -> Bool {
        guard web.window === window, window.isKeyWindow, !web.isLoading,
              let responder = window.firstResponder as? NSView else { return false }
        return responder === web || responder.isDescendant(of: web)
    }

    @MainActor private func previewCopyContext(_ expectedJS: String, from web: WKWebView, in window: NSWindow,
                                               operation: () -> Int, checkCurrent: () throws -> Void,
                                               fixedSelector: String? = nil, fixedURL: String? = nil,
                                               expectedHref: String? = nil, reportFailure: Bool = false,
                                               hostedCode: Bool = false) throws -> Bool {
        guard ownsCopyFocus(web, window: window) else {
            if hostedCode { Self.reportHostedCode(.context, .focus) }
            if reportFailure { print("MD2_GUI_RANGE stage=initialFocus sameWindow=\(web.window === window) keyWindow=\(window.isKeyWindow) loading=\(web.isLoading)") }
            return false
        }
        let started = operation()
        let selector = try fixedSelector.map(json) ?? "null"
        let href = try expectedHref.map(json) ?? "null"
        let url = fixedURL ?? "null"
        var completed = false
        var matches = false
        var reason = "notReached"
        web.evaluateJavaScript("""
            (() => {
                const report = \(reportFailure || hostedCode);
                const reject = reason => report ? {matches: false, reason} : false;
                const w = window.__md2TestCopy, s = window.getSelection();
                if (!w || w.document !== document || document.readyState !== 'complete') return reject('document');
                if (\(hostedCode) && !document.hasFocus()) return reject('focus');
                if (!w.target.isConnected) return reject('targetDisconnected');
                if (s.rangeCount !== 1) return reject('rangeCount');
                const selector = \(selector), page = \(url), href = \(href);
                if ((selector !== null && w.target !== document.querySelector(selector)) ||
                    (page !== null && (document.URL !== page || w.url !== page)) ||
                    (href !== null && w.target.getAttribute('href') !== href)) return reject('targetIdentity');
                const r = s.getRangeAt(0);
                if (\(hostedCode) && (r !== w.range || s.anchorNode !== w.start || s.anchorOffset !== w.startOffset ||
                    s.focusNode !== w.end || s.focusOffset !== w.endOffset || r.toString() !== \(expectedJS)))
                    return reject('rangeEndpoints');
                if (r.startContainer !== w.start || r.endContainer !== w.end) return reject('rangeEndpoints');
                if (r.startOffset !== w.startOffset || r.endOffset !== w.endOffset) return reject('rangeOffsets');
                if (!w.target.contains(r.startContainer) || !w.target.contains(r.endContainer)) return reject('rangeOutsideTarget');
                if (s.toString() !== \(expectedJS)) return reject('textMismatch');
                return report ? {matches: true, reason: 'none'} : true;
            })()
            """) { value, error in
            if reportFailure || hostedCode {
                let fields = value as? [String: Any]
                matches = error == nil && fields?["matches"] as? Bool == true
                let allowed = ["document", "focus", "targetDisconnected", "rangeCount", "targetIdentity",
                               "rangeEndpoints", "rangeOffsets", "rangeOutsideTarget", "textMismatch", "none"]
                reason = error != nil ? "javascript" : ((fields?["reason"] as? String).flatMap {
                    allowed.contains($0) ? $0 : nil
                } ?? "responseShape")
            } else {
                matches = error == nil && (value as? Bool == true)
            }
            completed = true
        }
        while !completed {
            try checkCurrent()
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        try checkCurrent()
        let sameOperation = operation() == started
        guard sameOperation && matches else {
            if hostedCode {
                let failure: HostedCodeReason
                switch reason {
                case "javascript", "responseShape": failure = .bridge
                case "document": failure = .navigation
                case "focus": failure = .focus
                default: failure = .range
                }
                Self.reportHostedCode(.context, failure)
            }
            if reportFailure { print("MD2_GUI_RANGE stage=measurement reason=\(reason) sameOperation=\(sameOperation)") }
            return false
        }
        let focused = ownsCopyFocus(web, window: window)
        if hostedCode && !focused { Self.reportHostedCode(.context, .focus) }
        if reportFailure && !focused { print("MD2_GUI_RANGE stage=finalFocus") }
        return focused
    }
}
