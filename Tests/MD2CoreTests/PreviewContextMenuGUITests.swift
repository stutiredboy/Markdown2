import AppKit
import WebKit
import XCTest
@testable import MD2App

/// These exercise WebKit's displayed default menu, including its undocumented
/// item identifiers. Adapter-only tests cannot prove those items still exist.
final class PreviewContextMenuGUITests: XCTestCase, RenderedPageTesting {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
                          "Set MD2_RUN_GUI_TESTS=1 to run this WebKit-backed test.")
    }

    @MainActor func testDefaultLinkMenuOpensExactTargetAndKeepsNativeCopy() throws {
        let destination = URL(string: "https://example.com/menu?literal=%26copy%3B#target")!
        var opened: [URL] = []
        try withPage("[**Menu link**](\(destination.absoluteString))", on: .preview,
                     requiresForegroundWindow: true,
                     onOpenWithSystem: { opened.append($0) }) { webView in
            let page = webView.url
            try recordInput(in: webView)
            try useNativeMenu(on: "document.querySelector('main a strong')", in: webView,
                              action: .openLink, copyIdentifiers: ["WKMenuItemIdentifierCopyLink"],
                              holdRightClick: true, waitForTarget: true)
            XCTAssertTrue(spin(5) { opened == [destination] }, "the selected native Open item did not hand off its URL")
            try assertContextEvent(in: webView, link: destination.absoluteString, image: "")
            XCTAssertEqual(webView.url, page, "a context-menu action replaced the preview")
        }
        XCTAssertEqual(opened, [destination])
    }

    @MainActor func testControlClickMenuOpensExactTargetAndKeepsNativeCopy() throws {
        let destination = URL(string: "https://example.com/control-click-menu#target")!
        var opened: [URL] = []
        try withPage("[**Control-click menu**](\(destination.absoluteString))", on: .preview,
                     requiresForegroundWindow: true,
                     onOpenWithSystem: { opened.append($0) }) { webView in
            let page = webView.url
            try recordInput(in: webView, observeControlClick: true)
            try useNativeMenu(on: "document.querySelector('main a strong')", in: webView,
                              action: .openLink, copyIdentifiers: ["WKMenuItemIdentifierCopyLink"], controlClick: true)
            XCTAssertTrue(spin(5) { opened == [destination] }, "Control-click did not bind the native Open action")
            try assertContextEvent(in: webView, link: destination.absoluteString, image: "")
            XCTAssertEqual(webView.url, page)
        }
        XCTAssertEqual(opened, [destination])
    }

    @MainActor func testLinkedImageMenuOpensImageInsteadOfOuterLinkAndKeepsNativeCopy() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("md2-menu-image-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("context-image.png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
                                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                   isPlanar: false, colorSpaceName: .deviceRGB,
                                                   bytesPerRow: 0, bitsPerPixel: 0))
        let imageColor = NSColor(deviceRed: 0.1, green: 0.4, blue: 0.8, alpha: 1)
        for x in 0..<32 {
            for y in 0..<32 { bitmap.setColor(imageColor, atX: x, y: y) }
        }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: image)
        let outerLink = URL(string: "https://example.com/outer-image-link")!
        var opened: [URL] = []
        try withPage("[![Linked image](context-image.png)](\(outerLink.absoluteString))", on: .preview,
                     baseURL: directory, requiresForegroundWindow: true,
                     onOpenWithSystem: { opened.append($0) }) { webView in
            let page = webView.url
            XCTAssertTrue(spin(5) {
                (try? self.evaluate("document.querySelector('main img')?.complete && document.querySelector('main img')?.naturalWidth > 0",
                                    in: webView)) as? Bool == true
            }, "a broken image cannot prove that the normal image menu works")
            _ = try evaluate("document.querySelector('main img').style.width = '80px'; true", in: webView)
            let imageSource = try XCTUnwrap(try evaluate("document.querySelector('main img').currentSrc", in: webView) as? String)
            try recordInput(in: webView)
            try useNativeMenu(on: "document.querySelector('main img')", in: webView,
                              action: .openImage, copyIdentifiers: ["WKMenuItemIdentifierCopyImage", "WKMenuItemIdentifierCopyLink"],
                              holdRightClick: true)
            XCTAssertTrue(spin(5) { opened == [image] },
                          "Open Image must resolve the image resource to its file, not the enclosing link")
            try assertContextEvent(in: webView, link: outerLink.absoluteString, image: imageSource)

            // The very same linked image also retains its ordinary Open Link.
            try useNativeMenu(on: "document.querySelector('main img')", in: webView,
                              action: .openLink, copyIdentifiers: ["WKMenuItemIdentifierCopyImage", "WKMenuItemIdentifierCopyLink"],
                              holdRightClick: true)
            XCTAssertTrue(spin(5) { opened == [image, outerLink] })
            try assertContextEvent(in: webView, link: outerLink.absoluteString, image: imageSource, count: 2)
            XCTAssertEqual(webView.url, page)
        }
        XCTAssertTrue(opened == [image, outerLink], "Open Image and Open Link must preserve the two exact destinations")
    }

    @MainActor func testCancellingNativeMenuDoesNotAuthorizeScriptedNavigation() throws {
        let destination = URL(string: "https://example.com/cancelled-menu-link")!
        let popup = URL(string: "https://example.com/after-cancel-window-open")!
        let control = URL(string: "https://example.com/after-cancel-trusted-click")!
        var opened: [URL] = []
        try withPage("[Cancel menu](\(destination))\n\n[Control](\(control))", on: .preview,
                     edit: RenderedPageEdit.removingPolicy,
                     onOpenWithSystem: { opened.append($0) }) { webView in
            let page = webView.url
            let coordinator = try XCTUnwrap(webView.navigationDelegate as? MarkdownPreviewView.Coordinator)
            // Isolate the menu/activation boundary, as removingPolicy does for
            // CSP above. Native HTTP(S) rules otherwise stop window.open before
            // the exact-URL navigation barrier; their denial is tested separately
            // with counted production-path requests in RemoteResourcePolicyGUITests.
            webView.configuration.userContentController.removeAllContentRuleLists()
            let recorder = ContextMenuNavigationRecorder(coordinator)
            webView.navigationDelegate = recorder
            webView.uiDelegate = recorder
            defer { webView.navigationDelegate = coordinator; webView.uiDelegate = coordinator }
            webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
            try recordInput(in: webView)
            XCTAssertEqual(try evaluate("typeof window.__md2TakeContextMenu", in: webView) as? String, "undefined")
            try useNativeMenu(on: "document.querySelector('main a')", in: webView,
                              action: .cancel, copyIdentifiers: ["WKMenuItemIdentifierCopyLink"])
            try assertContextEvent(in: webView, link: destination.absoluteString, image: "")
            XCTAssertTrue(opened.isEmpty, "merely showing and cancelling the menu opened its link")

            _ = try evaluate("document.querySelector('main a').click(); true", in: webView)
            XCTAssertTrue(spin(5) { recorder.completed.contains(destination) },
                          "the synthetic click did not reach a navigation decision: \(recorder.diagnostics)")
            XCTAssertTrue(opened.isEmpty, "a cancelled menu authorized a later synthetic click")
            _ = try evaluate("window.open('\(popup.absoluteString)', '_blank'); true", in: webView)
            XCTAssertTrue(spin(5) { recorder.completed.contains(popup) },
                          "window.open did not reach a navigation decision: \(recorder.diagnostics)")
            XCTAssertTrue(opened.isEmpty, "a cancelled menu authorized a later script-created window")
            XCTAssertFalse(recorder.createdWindow)
            XCTAssertEqual(webView.url, page)

            try click("document.querySelectorAll('main a')[1]", in: webView)
            XCTAssertTrue(spin(5) { opened == [control] }, "the trusted positive-control click missed")
            XCTAssertEqual(try evaluate("window.__contextMenuClicks", in: webView) as? [[String: String]], [
                ["trusted": "false", "link": destination.absoluteString],
                ["trusted": "true", "link": control.absoluteString]
            ])
        }
        XCTAssertEqual(opened, [control])
    }

    @MainActor func testSuppressedMainFrameContextCannotAuthorizeAnIframeMenuAtTheSamePoint() throws {
        let original = URL(string: "https://example.com/suppressed-main-frame-menu")!
        let frameLink = URL(string: "https://example.com/iframe-menu")!
        var opened: [URL] = []
        try withPage("[**Suppressed main-frame menu**](\(original.absoluteString))", on: .preview,
                     edit: RenderedPageEdit.removingPolicy, requiresForegroundWindow: true, loadInForegroundWindow: true,
                     onOpenWithSystem: { opened.append($0) }) { web in
            let window = try XCTUnwrap(web.window)
            let firstDeadline = ContinuousClock.now + .seconds(5)
            let page = try PreviewInteraction(web: web, window: window, deadline: firstDeadline)
            let first = try page.request(.suppressed, until: firstDeadline, script: """
                const fixture = window.__md2InteractionPage;
                const link = document.querySelector('main a');
                if (!link) throw Error();
                fixture.link = link;
                \(Self.samePointCheck)
                fixture.point = await observe(() => center(link));
                fixture.events = [];
                document.addEventListener('contextmenu', event => {
                    fixture.events.push(event.isTrusted && event.target.closest('a') === link &&
                        link.href === '\(original.absoluteString)');
                }, true);
                document.addEventListener('contextmenu', function suppressOnce(event) {
                    event.preventDefault();
                    fixture.suppressed = event.isTrusted && event.defaultPrevented;
                    document.removeEventListener('contextmenu', suppressOnce, true);
                }, true);
                return fixture.point;
                """)
            let point = try XCTUnwrap(first as? [Double])
            try page.requireReady(.suppressed)
            let events = try checkedClickEvents(at: point, in: web, window: window, controlClick: false)
            do {
                let unexpectedMenu = NativeMenuSession(action: .cancel, copyIdentifiers: [], webView: web)
                unexpectedMenu.start()
                defer { unexpectedMenu.stop() }
                web.rightMouseDown(with: events.down)
                web.rightMouseUp(with: events.up)
                let suppressed = try page.request(.suppressed, until: firstDeadline, script: """
                    const fixture = window.__md2InteractionPage;
                    return await observe(() => fixture.suppressed === true ? fixture.events.length === 1 &&
                        fixture.events[0] === true : null);
                    """)
                _ = try XCTUnwrap(suppressed as? Bool == true && !unexpectedMenu.began ? true : nil,
                                  "the first trusted context event must be suppressed without a native menu")
            }
            _ = try XCTUnwrap(opened.isEmpty ? true : nil, "the suppressed context event invoked Open")

            let iframeDeadline = ContinuousClock.now + .seconds(5)
            // This insertion can briefly set WKWebView.isLoading. The original
            // main frame stays bound and the next request requires native loaded
            // state before it measures either frame or attempts a mouse event.
            _ = try page.request(.iframeReject, until: iframeDeadline, allowsFrameLoad: true, script: """
                const fixture = window.__md2InteractionPage;
                if (!fixture.link?.isConnected) throw Error();
                const [x, y] = fixture.point;
                const frame = document.createElement('iframe');
                frame.style.cssText = 'position:fixed;width:200px;height:60px;border:0;z-index:9999';
                frame.style.left = (x - 100) + 'px';
                frame.style.top = (y - 30) + 'px';
                frame.srcdoc = '<body style="margin:0"><a href="\(frameLink.absoluteString)" style="display:block;width:200px;height:60px">Frame link</a></body>';
                fixture.frame = frame;
                document.body.appendChild(frame);
                return true;
                """)
            try page.waitForNative(.iframeReject, until: iframeDeadline)
            let covered = try page.request(.iframeReject, until: iframeDeadline, script: """
                const fixture = window.__md2InteractionPage;
                const {frame, link, point} = fixture;
                \(Self.samePointCheck)
                let child, childLink;
                await observe(() => {
                    if (!frame.isConnected || !link.isConnected) throw Error();
                    const current = frame.contentDocument;
                    if (!current || current.URL !== 'about:srcdoc') {
                        if (child) throw Error();
                        return null;
                    }
                    if (child && current !== child) throw Error();
                    child = current;
                    if (child.readyState !== 'complete') return null;
                    const candidate = child.querySelector('a');
                    if (!candidate || (childLink && childLink !== candidate)) throw Error();
                    childLink = candidate;
                    const outer = frame.getBoundingClientRect();
                    const x = point[0] - outer.left, y = point[1] - outer.top;
                    const hit = child.elementFromPoint(x, y);
                    if (candidate.href !== '\(frameLink.absoluteString)' || !candidate.contains(hit)) {
                        previous = undefined;
                        return null;
                    }
                    return center(frame, link, candidate);
                });
                child.addEventListener('contextmenu', event => {
                    fixture.iframeClicks = (fixture.iframeClicks ?? 0) + 1;
                    fixture.iframeHit = event.isTrusted && event.target.closest('a') === childLink &&
                        childLink.href === '\(frameLink.absoluteString)';
                }, true);
                fixture.child = child;
                fixture.childLink = childLink;
                return true;
                """)
            _ = try XCTUnwrap(covered as? Bool == true ? true : nil)
            try useNativeMenu(on: "", in: web, action: .rejectOpen,
                              copyIdentifiers: ["WKMenuItemIdentifierCopyLink"], holdRightClick: true,
                              boundPage: (page, .iframeReject, point))
            let rejected = try page.request(.iframeReject, until: .now + .seconds(5), script: """
                const fixture = window.__md2InteractionPage;
                return fixture.frame.contentDocument === fixture.child && fixture.childLink.isConnected &&
                    fixture.iframeClicks === 1 && fixture.iframeHit === true && fixture.events.length === 1 &&
                    fixture.events[0] === true;
                """)
            _ = try XCTUnwrap(rejected as? Bool == true ? true : nil, "the real iframe context click missed or changed its page")
            _ = try XCTUnwrap(opened.isEmpty ? true : nil, "an iframe menu reused the suppressed main-frame target")
            try page.requireReady(.iframeReject)

            let positiveDeadline = ContinuousClock.now + .seconds(5)
            let uncovered = try page.request(.mainPositive, until: positiveDeadline, script: """
                const fixture = window.__md2InteractionPage;
                if (!fixture.frame.isConnected) throw Error();
                fixture.frame.remove();
                \(Self.samePointCheck)
                await observe(() => center(fixture.link, fixture.link));
                return true;
                """)
            _ = try XCTUnwrap(uncovered as? Bool == true ? true : nil)
            try useNativeMenu(on: "", in: web, action: .openLink,
                              copyIdentifiers: ["WKMenuItemIdentifierCopyLink"], holdRightClick: true,
                              boundPage: (page, .mainPositive, point))
            let checked = try page.request(.mainPositive, until: .now + .seconds(5), script: """
                const events = window.__md2InteractionPage.events;
                return events.length === 2 && events.every(hit => hit === true);
                """)
            XCTAssertTrue(checked as? Bool == true, "both original main-frame clicks must be trusted and hit the link")
            XCTAssertTrue(spin(5) { opened == [original] }, "the main-frame native-menu positive control failed")
            try page.requireReady(.mainPositive)
        }
        XCTAssertTrue(opened == [original])
    }

    static let samePointCheck = """
        let previous;
        const geometry = rect => [rect.x, rect.y, rect.width, rect.height];
        const middle = rect => [rect.left + rect.width / 2, rect.top + rect.height / 2];
        const coincides = (a, b) => a.every((value, index) => Math.abs(value - b[index]) < 0.5);
        function center(target, original, child) {
            if (!target?.isConnected || (original && !original.isConnected)) throw Error();
            const bounds = target.getBoundingClientRect();
            const point = fixture.point ?? middle(bounds);
            const [x, y] = point;
            const hit = document.elementFromPoint(x, y);
            const originalBounds = original?.getBoundingClientRect();
            const measured = [...geometry(bounds), ...(originalBounds ? geometry(originalBounds) : []),
                              ...(child ? geometry(child.getBoundingClientRect()) : [])];
            if (!measured.every(Number.isFinite) || bounds.width <= 0 || bounds.height <= 0 ||
                x < 0 || x >= innerWidth || y < 0 || y >= innerHeight || !target.contains(hit) ||
                !coincides(point, middle(bounds)) || (originalBounds && !coincides(point, middle(originalBounds)))) {
                previous = undefined;
                return null;
            }
            if (previous && measured.every((value, index) => value === previous[index])) return point;
            previous = measured;
            return null;
        }
        """

    @MainActor func testEditingTheSecondHighlightedParagraphUsesTheClickedCaretWithTheGutterHidden() throws {
        let sentence = "今天的任务是核对任务状态。"
        let source = "# 标题 🧭\n\n" + sentence + "\n\n## 两段之间\n\n" + sentence
        let query = "核对任务"
        let expected = (source as NSString).range(of: query, options: .backwards).location + 1
        for mode in [EditorMode.read, .split] {
            for useMenu in [false, true] {
                let h = InteractionTestWindow()
                defer { h.close() }
                h.settings.newDocumentMode = mode
                h.settings.showsLineNumbersInPreview = false
                h.settings.language = mode == .read ? .english : .zhHans
                h.store.text = source
                h.host(ContentView(document: h.store, settings: h.settings, onOpen: {}), width: 980)
                let web = try XCTUnwrap(h.descendants(WKWebView.self).first)
                try h.waitForPage("document.querySelectorAll('main p').length === 2", in: web,
                                  context: "two identical paragraphs in \(mode)")
                let find = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: h.window.windowNumber, context: nil,
                    characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
                XCTAssertTrue(web.performKeyEquivalent(with: find))
                h.spin(until: { h.queryField != nil })
                try h.enterQuery(query)
                try h.waitForPage("""
                    (() => {
                        const hits = Array.from(CSS.highlights.get('md2-find') || []);
                        const paragraphs = document.querySelectorAll('main p');
                        return hits.length === 2 && hits.every((hit, i) =>
                            paragraphs[i].contains(hit.startContainer) && hit.toString() === '\(query)') &&
                            !document.querySelector('.md2-line-gutter span');
                    })()
                    """, in: web, context: "both hits highlighted with line numbers hidden")

                // Click a specific insertion boundary inside the second highlighted range.
                // The expected UTF-16 offset above comes from the original source.
                let target = """
                    (() => {
                        const hit = Array.from(CSS.highlights.get('md2-find'))[1];
                        const range = hit.cloneRange();
                        range.setStart(hit.startContainer, hit.startOffset + 1);
                        range.collapse(true); return range;
                    })()
                    """
                if useMenu {
                    let title = mode == .read ? "Edit This Paragraph in Source" : "在源码中编辑此段"
                    try useNativeMenu(on: target, in: web, action: .editParagraph(title), copyIdentifiers: [])
                } else {
                    try commandDoubleClick(on: target, in: web)
                }

                let caret = NSRange(location: expected, length: 0)
                h.spin(until: {
                    guard let editor = h.store.editorSession.textView else { return false }
                    return h.window.firstResponder === editor && editor.selectedRange() == caret
                })
                let editor = try XCTUnwrap(h.store.editorSession.textView)
                XCTAssertTrue(h.window.firstResponder === editor)
                XCTAssertEqual(editor.selectedRange(), caret, "mode=\(mode), menu=\(useMenu)")
                XCTAssertEqual(h.store.text, source)
                XCTAssertEqual(editor.string, source)
                XCTAssertFalse(h.store.undoManager.canUndo)
                XCTAssertEqual(h.descendants(WKWebView.self).isEmpty, mode == .read)
            }
        }
    }

    @MainActor func testEditingTheSecondHTMLBlockOpensItsSourceWithTheGutterHidden() throws {
        let block = "<div>同样的区块</div>"
        let source = "# 标题 🧭\n\n\(block)\n\n\(block)"
        let location = (source as NSString).range(of: block, options: .backwards).location
        let caret = NSRange(location: location, length: 0)
        let blocks = """
            Array.from(document.querySelectorAll('main div')).filter(div =>
                !div.firstElementChild && div.textContent === '同样的区块')
            """
        let target = """
            (() => {
                const range = document.createRange();
                range.selectNodeContents((\(blocks))[1]);
                return range;
            })()
            """
        for mode in [EditorMode.read, .split] {
            for useMenu in [false, true] {
                let h = InteractionTestWindow()
                defer { h.close() }
                h.settings.newDocumentMode = mode
                h.settings.showsLineNumbersInPreview = false
                h.settings.language = .zhHans
                h.store.text = source
                h.host(ContentView(document: h.store, settings: h.settings, onOpen: {}), width: 980)
                let web = try XCTUnwrap(h.descendants(WKWebView.self).first)
                try h.waitForPage("(\(blocks)).length === 2 && !document.querySelector('.md2-line-gutter span')",
                                  in: web, context: "two visible HTML blocks in \(mode)")

                if useMenu {
                    try useNativeMenu(on: target, in: web, action: .editParagraph("在源码中编辑此段"), copyIdentifiers: [])
                } else {
                    try commandDoubleClick(on: target, in: web)
                }

                h.spin(until: {
                    guard let editor = h.store.editorSession.textView else { return false }
                    return h.window.firstResponder === editor && editor.selectedRange() == caret
                })
                let editor = try XCTUnwrap(h.store.editorSession.textView)
                XCTAssertTrue(h.window.firstResponder === editor)
                XCTAssertEqual(editor.selectedRange(), caret, "mode=\(mode), menu=\(useMenu)")
                XCTAssertEqual(h.store.text, source)
                XCTAssertEqual(editor.string, source)
                XCTAssertFalse(h.store.undoManager.canUndo)
                XCTAssertEqual(h.descendants(WKWebView.self).isEmpty, mode == .read)
            }
        }
    }

    @MainActor func testEditingTextImmediatelyAfterAnHTMLBlockUsesItsOwnSourceLine() throws {
        let source = "Plain above\n<div>Mixed HTML</div>\nPlain after XYZ"
        let original = source as NSString
        let xyzOffset = original.range(of: "XYZ").location + 1
        let htmlOffset = original.range(of: "<div>").location
        for mode in [EditorMode.read, .split] {
            for useMenu in [true, false] {
                for (text, expectedOffset) in [("XYZ", xyzOffset), ("Mixed HTML", htmlOffset)] {
                    let foreground = try ForegroundTestWindow()
                    defer { foreground.restore() }
                    let host = InteractionTestWindow()
                    defer { host.close() }
                    host.settings.newDocumentMode = mode
                    host.settings.showsLineNumbersInEditor = false
                    host.settings.showsLineNumbersInPreview = false
                    host.settings.language = .zhHans
                    host.store.text = source
                    host.host(ContentView(document: host.store, settings: host.settings, onOpen: {}), width: 980,
                              orderKey: false)
                    let web = try XCTUnwrap(host.descendants(WKWebView.self).first)
                    try foreground.prepare(host.window, target: web)
                    try host.waitForPage("""
                        Array.from(document.querySelectorAll('main div')).some(div => div.textContent === 'Mixed HTML')
                            && document.querySelector('main').innerText.includes('Plain after XYZ')
                            && !document.querySelector('.md2-line-gutter span')
                        """, in: web, context: "the three contiguous source lines rendered with line numbers hidden")

                    // Use the displayed text, independent of whether it is a
                    // direct child of main or has its own source-mapped block.
                    let target = """
                        (() => {
                            const walker = document.createTreeWalker(document.querySelector('main'), NodeFilter.SHOW_TEXT);
                            for (let node; (node = walker.nextNode());) {
                                const offset = node.data.indexOf('\(text)');
                                if (offset < 0) continue;
                                const range = document.createRange();
                                range.setStart(node, offset + 1);
                                range.collapse(true);
                                return range;
                            }
                        })()
                        """
                    let gesture = useMenu ? "context menu" : "Cmd double-click"
                    let stage = "\(mode.rawValue), \(gesture), \(text)"
                    if useMenu {
                        try useNativeMenu(on: target, in: web, action: .editParagraph("在源码中编辑此段"),
                                          copyIdentifiers: [], holdRightClick: true, waitForTarget: true)
                    } else {
                        try commandDoubleClick(on: target, in: web)
                    }

                    let expected = NSRange(location: expectedOffset, length: 0)
                    host.spin(until: {
                        guard let editor = host.store.editorSession.textView else { return false }
                        return host.window.firstResponder === editor && editor.selectedRange() == expected
                    })
                    guard let editor = host.store.editorSession.textView else {
                        XCTFail("\(stage): source editor did not open")
                        print("HTML block source navigation (\(stage)): no source editor")
                        continue
                    }
                    let selection = editor.selectedRange()
                    var sourceIndex = EditorSourceIndex()
                    let position = sourceIndex.position(at: selection.location, in: editor.string as NSString)
                    let finalMode = host.descendants(WKWebView.self).isEmpty ? "Write" : "Side by Side"
                    print("HTML block source navigation (\(stage) → \(finalMode)): line \(position.line), column \(position.column), selection \(selection)")
                    XCTAssertEqual(selection, expected, stage)
                    XCTAssertTrue(host.window.firstResponder === editor, stage)
                    XCTAssertEqual(host.descendants(WKWebView.self).isEmpty, mode == .read, stage)
                    XCTAssertEqual(host.store.text, source, stage)
                    XCTAssertEqual(editor.string, source, stage)
                    XCTAssertFalse(host.store.undoManager.canUndo, stage)
                }
            }
        }
    }

    @MainActor private func commandDoubleClick(on target: String, in webView: WKWebView) throws {
        let window = try XCTUnwrap(webView.window)
        let location = try windowPoint(on: target, in: webView)
        for clicks in 1...2 {
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: location,
                    modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                    clickCount: clicks, pressure: kind == .leftMouseDown ? 1 : 0))
                if kind == .leftMouseDown { webView.mouseDown(with: event) }
                else { webView.mouseUp(with: event) }
            }
        }
    }

    @MainActor private func recordInput(in webView: WKWebView, observeControlClick: Bool = false) throws {
        _ = try evaluate("""
            window.__contextMenuEvents = [];
            window.__contextMenuClicks = [];
            document.addEventListener('contextmenu', function (event) {
                var link = event.target.closest('a'), image = event.target.closest('img');
                window.__contextMenuEvents.push({
                    trusted: String(event.isTrusted), link: link ? link.href : '',
                    image: image ? image.currentSrc : ''
                });
            }, true);
            document.addEventListener('click', function (event) {
                var link = event.target.closest('a');
                window.__contextMenuClicks.push({trusted: String(event.isTrusted), link: link ? link.href : ''});
            }, true);
            true;
            """, in: webView)
        if observeControlClick {
            _ = try evaluate("""
                window.__controlClickTrace = [];
                for (const type of ['mousedown', 'contextmenu', 'mouseup']) {
                    document.addEventListener(type, event => {
                        const target = event.target;
                        if (window.__controlClickTrace.length < 12) {
                            window.__controlClickTrace.push([type, event.isTrusted, event.ctrlKey,
                                event.button === 0, event.button === 2, event.defaultPrevented,
                                !!target.closest?.('a'), target === document.elementFromPoint(event.clientX, event.clientY)]);
                        }
                    }, true);
                }
                true;
                """, in: webView)
        }
    }

    @MainActor private func assertContextEvent(in webView: WKWebView, link: String, image: String,
                                              count: Int = 1, file: StaticString = #filePath, line: UInt = #line) throws {
        let expected = Array(repeating: ["trusted": "true", "link": link, "image": image], count: count)
        let events = try evaluate("window.__contextMenuEvents", in: webView) as? [[String: String]]
        XCTAssertTrue(events == expected,
                      "real context event count=\(events?.count ?? -1) expectedCount=\(count) "
                      + "trusted=\(events?.map { $0["trusted"] == "true" } ?? []) "
                      + "linkMatches=\(events?.map { $0["link"] == link } ?? []) "
                      + "imageMatches=\(events?.map { $0["image"] == image } ?? [])",
                      file: file, line: line)
    }

    /// No synthetic DOM event or manually constructed NSMenu can satisfy this:
    /// the right click must make WebKit enter and leave real native menu tracking.
    /// Only then do we select an actual displayed item via NSMenu's public API.
    @MainActor private func useNativeMenu(on element: String, in webView: WKWebView,
                                         action: NativeMenuSession.Action, copyIdentifiers: Set<String>,
                                         controlClick: Bool = false, holdRightClick: Bool = false,
                                         waitForTarget: Bool = false, sameCenterAs: String? = nil,
                                         boundPage: (page: PreviewInteraction, stage: PreviewInteraction.Stage, point: [Double])? = nil,
                                         file: StaticString = #filePath, line: UInt = #line) throws {
        let window = try XCTUnwrap(webView.window)
        let origin = window.frame.origin
        let holdPress = controlClick || holdRightClick
        if !holdPress {
            window.setFrameOrigin(NSPoint(x: 80, y: 80))
            window.makeKeyAndOrderFront(nil)
        }
        defer { if !holdPress { window.setFrameOrigin(origin) } }
        let events: (down: NSEvent, up: NSEvent)?
        if let boundPage {
            try boundPage.page.requireReady(boundPage.stage)
            events = try checkedClickEvents(at: boundPage.point, in: webView, window: window, controlClick: controlClick)
        } else {
            events = try holdPress ? trackedClickEvents(on: element, in: webView, window: window,
                controlClick: controlClick, waitForTarget: waitForTarget, sameCenterAs: sameCenterAs) : nil
        }
        var pressed = false
        var released = false
        var stopped = false
        let session = NativeMenuSession(action: action, copyIdentifiers: copyIdentifiers, webView: webView,
                                        waitsForEvaluation: holdPress, boundPage: boundPage.map { ($0.page, $0.stage) })
        func stop() {
            if !stopped {
                stopped = true
                session.stop()
            }
        }
        func release() {
            if pressed, let events {
                pressed = false
                if controlClick { webView.mouseUp(with: events.up) }
                else { webView.rightMouseUp(with: events.up) }
                released = true
            }
        }
        let outerDeadline = ContinuousClock.now + .seconds(8)
        session.start()
        defer { stop(); release() }
        if let events {
            pressed = true
            if controlClick { webView.mouseDown(with: events.down) }
            else { webView.rightMouseDown(with: events.down) }
        } else {
            try sendContextClick(on: element, in: webView)
        }
        if boundPage != nil {
            while !session.finished && !session.interactionFailed && .now < outerDeadline {
                PreviewInteraction.yield()
            }
            release()
            try session.verifyBoundEnd(until: outerDeadline, released: released, file: file, line: line)
            stop()
            return
        } else {
            XCTAssertTrue(spin(8) { session.finished },
                          "the native menu did not finish: \(session.diagnostics)", file: file, line: line)
        }
        if controlClick && !session.performed {
            let events = (try? evaluate("window.__controlClickTrace", in: webView)) as? [[Any]] ?? []
            let names = ["trusted", "control", "primary", "secondary", "prevented", "onLink", "onHit"]
            let sequence = events.compactMap { row -> String? in
                guard row.count == names.count + 1, let name = row.first as? String,
                      ["mousedown", "contextmenu", "mouseup"].contains(name),
                      let bits = Array(row.dropFirst()) as? [Bool] else { return nil }
                return name + "(" + zip(names, bits).map { "\($0)=\($1)" }.joined(separator: ",") + ")"
            }
            print("MD2_CONTROL_MENU began=\(session.began) finished=\(session.finished) events=\(sequence)")
        }
        XCTAssertTrue(session.began, "WebKit never displayed its native menu", file: file, line: line)
        let actionMissing = action == .rejectOpen ? "the isolated context lookup did not complete"
            : "the requested native action never became usable"
        XCTAssertTrue(session.performed, "\(actionMissing): \(session.diagnostics)",
                      file: file, line: line)
        XCTAssertEqual(session.preservedCopyIdentifiers, copyIdentifiers,
                       "the normal native Copy items lost their actions: \(session.diagnostics)", file: file, line: line)
        if action == .rejectOpen {
            XCTAssertTrue(session.rejectedOpenItems,
                          "stale main-frame metadata enabled an iframe Open item: \(session.diagnostics)", file: file, line: line)
        }
    }

    @MainActor private func trackedClickEvents(on element: String, in webView: WKWebView,
                                              window: NSWindow, controlClick: Bool,
                                              waitForTarget: Bool, sameCenterAs: String?)
        throws -> (down: NSEvent, up: NSEvent) {
        let preview = try XCTUnwrap(webView.navigationDelegate as? MarkdownPreviewView.Coordinator)
        let page = try XCTUnwrap(preview.documentLoader.documentPageURL)
        let navigation = try XCTUnwrap(preview.documentLoader.currentNavigation)
        func samePage() -> Bool {
            webView.window === window && webView.url == page && webView.navigationDelegate === preview
                && preview.documentLoader.currentNavigation === navigation && preview.documentLoader.documentPageURL == page
                && preview.resourceContextIsActive
        }
        func ready() -> Bool {
            ForegroundTestWindow.isReady(window, target: webView) && !webView.isLoading
                && preview.viewportIsReady && !preview.hasContentInFlight
        }
        let center: [Double]
        if waitForTarget {
            center = try interactiveMenuCenter(on: element, sameCenterAs: sameCenterAs, in: webView,
                                               page: page, samePage: samePage, ready: ready)
        } else {
            center = try XCTUnwrap(try evaluate("""
                (() => {
                    const target = (\(element)), bounds = target?.getBoundingClientRect();
                    const owner = target instanceof Range
                        ? (target.commonAncestorContainer instanceof Element
                            ? target.commonAncestorContainer : target.commonAncestorContainer.parentElement)
                        : target;
                    if (!bounds || !owner?.isConnected || document.visibilityState !== 'visible') return null;
                    const x = bounds.left + bounds.width / 2, y = bounds.top + bounds.height / 2;
                    return owner.contains(document.elementFromPoint(x, y)) ? [x, y] : null;
                })()
                """, in: webView) as? [Double])
            InteractionTestWindow.deliverWindowEvents()
        }
        _ = try XCTUnwrap(samePage() && ready() ? webView : nil, "The context click lost the original foreground page")
        return try checkedClickEvents(at: center, in: webView, window: window, controlClick: controlClick)
    }

    @MainActor private func checkedClickEvents(at center: [Double], in webView: WKWebView, window: NSWindow,
                                              controlClick: Bool) throws -> (down: NSEvent, up: NSEvent) {
        _ = try XCTUnwrap(center.count == 2 && center.allSatisfy(\.isFinite) ? true : nil)
        let point = webView.convert(NSPoint(x: center[0], y: center[1]), to: nil)
        let root = try XCTUnwrap(window.contentView)
        let hit = try XCTUnwrap(root.hitTest(root.convert(point, from: nil)))
        _ = try XCTUnwrap(hit === webView || hit.isDescendant(of: webView) ? hit : nil)
        func event(_ type: NSEvent.EventType, pressure: Float) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: controlClick ? .control : [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: pressure))
        }
        return try (event(controlClick ? .leftMouseDown : .rightMouseDown, pressure: 1),
                    event(controlClick ? .leftMouseUp : .rightMouseUp, pressure: 0))
    }

    @MainActor private func interactiveMenuCenter(on element: String, sameCenterAs reference: String?, in webView: WKWebView,
                                                  page: URL, samePage: () -> Bool, ready: () -> Bool) throws -> [Double] {
        let deadline = ContinuousClock.now + .seconds(5)
        func yieldWindow() {
            InteractionTestWindow.deliverWindowEvents()
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        while samePage() && !ready() && ContinuousClock.now < deadline {
            yieldWindow()
        }
        _ = try XCTUnwrap(samePage() && ready() ? webView : nil, "The original foreground page did not become ready")

        var reply: Result<Any, Error>?
        webView.callAsyncJavaScript("""
            const deadline = performance.now() + 4800;
            const sample = () => {
                const target = (\(element));
                if (!target) return null;
                const isRange = target instanceof Range;
                const container = isRange ? target.commonAncestorContainer : target;
                const owner = container instanceof Element ? container : container.parentElement;
                const original = (\(reference ?? "null"));
                return {target, owner, original, endpoints: isRange
                    ? [target.startContainer, target.startOffset, target.endContainer, target.endOffset] : [target]};
            };
            let first = null, previous = null;
            while (performance.now() < deadline) {
                await new Promise(resolve => requestAnimationFrame(resolve));
                if (document.URL !== page) return null;
                const measured = sample();
                if (!measured) {
                    if (first) return null;
                    continue;
                }
                if (!first) first = measured;
                if (first.owner !== measured.owner || first.original !== measured.original ||
                    first.endpoints.some((value, i) => value !== measured.endpoints[i])) return null;
                const {target, owner, original} = measured;
                const bounds = target.getBoundingClientRect();
                const x = bounds.left + bounds.width / 2, y = bounds.top + bounds.height / 2;
                const hit = document.elementFromPoint(x, y);
                const point = [x, y];
                const originalBounds = original?.getBoundingClientRect();
                const sameCenter = \(reference == nil) || (originalBounds && original.isConnected &&
                    Math.abs(x - (originalBounds.left + originalBounds.width / 2)) < 0.5 &&
                    Math.abs(y - (originalBounds.top + originalBounds.height / 2)) < 0.5);
                if (!owner?.isConnected || document.readyState !== "complete" || document.visibilityState !== "visible" ||
                    !point.every(Number.isFinite) || x < 0 || y < 0 || x >= innerWidth || y >= innerHeight ||
                    bounds.height <= 0 || !hit || !owner.contains(hit) || !sameCenter) {
                    previous = null;
                    continue;
                }
                if (previous?.[0] === x && previous[1] === y) return point;
                previous = point;
            }
            return null;
            """, arguments: ["page": page.absoluteString], in: nil, in: .page) { reply = $0 }
        while reply == nil && samePage() && ready() && ContinuousClock.now < deadline {
            yieldWindow()
        }
        _ = try XCTUnwrap(samePage() && ready() && ContinuousClock.now < deadline ? reply : nil,
                          "The original foreground page did not return an interactive position in time")
        let center = try XCTUnwrap(try reply?.get() as? [Double], "The original target never yielded a stable hit point")
        return try XCTUnwrap(center.count == 2 && center.allSatisfy(\.isFinite) ? center : nil)
    }

    @MainActor private func windowPoint(on element: String, in webView: WKWebView) throws -> NSPoint {
        let point = try XCTUnwrap(try evaluate("""
            (() => { const r = (\(element)).getBoundingClientRect();
                return [r.left + r.width / 2, r.top + r.height / 2]; })()
            """, in: webView) as? [Double])
        return webView.convert(NSPoint(x: point[0], y: point[1]), to: nil)
    }

    @MainActor private func sendContextClick(on element: String, in webView: WKWebView) throws {
        let window = try XCTUnwrap(webView.window)
        let location = try windowPoint(on: element, in: webView)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        webView.rightMouseDown(with: try event(.rightMouseDown))
        webView.rightMouseUp(with: try event(.rightMouseUp))
    }
}

/// NSObject callbacks avoid crossing Swift concurrency boundaries while AppKit
/// runs its nested menu loop. A timer in both modes also bounds a broken menu.
@MainActor private final class NativeMenuSession: NSObject {
    enum Action: Equatable { case openLink, openImage, cancel, rejectOpen, editParagraph(String) }
    private let action: Action
    private let copyIdentifiers: Set<String>
    private let waitsForEvaluation: Bool
    private let boundPage: (page: PreviewInteraction, stage: PreviewInteraction.Stage)?
    private var interaction = BoundPreviewMenu()
    private var evaluationState: BoundPreviewMenu.Evaluation = .awaiting
    private var hostClosed = false
    var interactionFailed: Bool { interaction.failure != nil }
    private var menu: NSMenu?
    private var timer: Timer?
    private var deadline = Date.distantPast
    private weak var webView: WKWebView?
    private(set) var began = false
    private(set) var finished = false
    private(set) var performed = false
    private var dispatched = false
    private(set) var rejectedOpenItems = false
    private(set) var preservedCopyIdentifiers: Set<String> = []
    private(set) var diagnostics = "no native menu notification"
    private var usableMatchesSeen = 0

    init(action: Action, copyIdentifiers: Set<String>, webView: WKWebView, waitsForEvaluation: Bool = false,
         boundPage: (page: PreviewInteraction, stage: PreviewInteraction.Stage)? = nil) {
        self.action = action
        self.copyIdentifiers = copyIdentifiers
        self.webView = webView
        self.waitsForEvaluation = waitsForEvaluation
        self.boundPage = boundPage
    }

    func start() {
        NotificationCenter.default.addObserver(self, selector: #selector(didBegin(_:)),
                                                name: NSMenu.didBeginTrackingNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(didEnd(_:)),
                                                name: NSMenu.didEndTrackingNotification, object: nil)
        if let boundPage {
            NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                                    name: NSWindow.willCloseNotification, object: boundPage.page.window)
        }
        deadline = Date().addingTimeInterval(6)
        let timer = Timer(timeInterval: 0.02, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        self.timer = timer
        RunLoop.main.add(timer, forMode: .default)
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    func stop() {
        timer?.invalidate()
        NotificationCenter.default.removeObserver(self)
        if boundPage == nil || (interaction.bound && !finished) { menu?.cancelTracking() }
    }

    @objc private func windowWillClose(_ notification: Notification) {
        hostClosed = true
        interaction.fail(.closed)
    }

    @objc private func didBegin(_ notification: Notification) {
        guard let shown = notification.object as? NSMenu else { return }
        if let menu {
            if boundPage != nil && shown !== menu && !finished {
                interaction.fail(.differentMenu)
                if interaction.bound { menu.cancelTracking() }
            }
            return
        }
        menu = shown
        began = true
        if let boundPage {
            let sample = boundPage.page.menuWindowState(closed: hostClosed)
            _ = interaction.observe(sample, evaluation: .awaiting)
            print("MD2_PREVIEW_MENU phase=\(boundPage.stage.rawValue) event=begin visible=\(sample.visible) key=\(sample.key.rawValue)")
        }
    }

    @objc private func didEnd(_ notification: Notification) {
        guard let ended = notification.object as? NSMenu, ended === menu else { return }
        finished = true
        if let boundPage {
            let sample = boundPage.page.menuWindowState(closed: hostClosed)
            _ = interaction.observe(sample, evaluation: evaluationState)
            interaction.end()
            print("MD2_PREVIEW_MENU phase=\(boundPage.stage.rawValue) event=end visible=\(sample.visible) key=\(sample.key.rawValue)")
        }
    }

    @objc private func tick() {
        guard !finished else { return }
        guard let menu else {
            if let boundPage {
                _ = interaction.observe(boundPage.page.menuWindowState(closed: hostClosed), evaluation: .awaiting)
                if Date() >= deadline { interaction.fail(.deadline) }
            }
            return
        }
        let items = menu.items
        let identifiers: Set<String> = action == .openImage ? ["WKMenuItemIdentifierOpenImageInNewWindow"] :
            ["WKMenuItemIdentifierOpenLink", "WKMenuItemIdentifierOpenLinkInNewWindow"]
        let requested: [NSMenuItem]
        if case .editParagraph(let title) = action {
            requested = items.filter { $0.title == title }
        } else {
            requested = items.filter { identifiers.contains($0.identifier?.rawValue ?? "") }
        }
        let first = requested.first
        let evaluation = webView.map { MarkdownPreviewView.contextMenuEvaluation(of: menu, in: $0) } ?? .noMatch
        usableMatchesSeen = max(usableMatchesSeen, requested.filter { $0.isEnabled && $0.action != nil && $0.target != nil }.count)
        diagnostics = "items=\(items.count) requested=\(requested.count) enabled=\(first?.isEnabled == true) "
            + "actionPresent=\(first?.action != nil) targetPresent=\(first?.target != nil) "
            + "usableMatchesSeen=\(usableMatchesSeen) isolatedEvaluation=\(evaluation.rawValue)"
        // Copy remains a separate assertion even when Open never binds. Inspect
        // the actual native items on every tick, including the timeout tick.
        preservedCopyIdentifiers = Set(items.compactMap { copyItem in
            guard let identifier = copyItem.identifier?.rawValue, copyIdentifiers.contains(identifier),
                  copyItem.isEnabled, copyItem.action != nil,
                  copyItem.action != NSSelectorFromString("openMenuTarget:") else { return nil }
            return identifier
        })
        if let boundPage {
            let previous = evaluationState
            evaluationState = BoundPreviewMenu.Evaluation(rawValue: evaluation.rawValue) ?? .failed
            let sample = boundPage.page.menuWindowState(closed: hostClosed)
            let allowed = interaction.observe(sample, evaluation: evaluationState)
            if previous != evaluationState {
                print("MD2_PREVIEW_MENU phase=\(boundPage.stage.rawValue) evaluation=\(evaluationState.rawValue) "
                    + "visible=\(sample.visible) key=\(sample.key.rawValue)")
            }
            if Date() >= deadline { interaction.fail(.deadline) }
            if interactionFailed {
                if interaction.bound { menu.cancelTracking() }
                return
            }
            guard allowed else { return }
        } else {
            guard Date() < deadline else { menu.cancelTracking(); return }
        }
        guard !performed else { return }
        if case .editParagraph = action {
            guard let item = first,
                  !waitsForEvaluation || evaluation == .completed,
                  item.isEnabled, item.action != nil, item.target != nil else { return }
            performed = true
            menu.performActionForItem(at: menu.index(of: item))
            menu.cancelTracking()
            return
        }
        if action == .rejectOpen {
            // Only the real isolated lookup for this tracked menu separates a
            // verified refusal from Open's initial disabled state.
            guard !requested.isEmpty, evaluation == .completed else { return }
            rejectedOpenItems = usableMatchesSeen == 0 && requested.allSatisfy { !$0.isEnabled && $0.action == nil && $0.target == nil }
            performed = true
            menu.cancelTracking()
            return
        }
        guard let item = first,
              !waitsForEvaluation || evaluation == .completed,
              item.isEnabled, item.action == NSSelectorFromString("openMenuTarget:"), item.target != nil else { return }
        performed = true
        if action != .cancel {
            dispatched = true
            menu.performActionForItem(at: menu.index(of: item))
        }
        menu.cancelTracking()
    }

    func verifyBoundEnd(until deadline: ContinuousClock.Instant, released: Bool, file: StaticString, line: UInt) throws {
        guard let boundPage else { return }
        if !finished || !released || !performed { interaction.fail(.unfinished) }
        var snapshot: PreviewMenuWindowState
        var restored = false
        repeat {
            InteractionTestWindow.deliverWindowEvents()
            snapshot = boundPage.page.menuWindowState(closed: hostClosed)
            restored = interaction.restore(snapshot, expired: .now >= deadline)
            if restored || interactionFailed { break }
            PreviewInteraction.yield()
        } while true
        let validItems = preservedCopyIdentifiers == copyIdentifiers
            && (action == .rejectOpen ? rejectedOpenItems && !dispatched : dispatched)
        let first = interaction.failure?.rawValue ?? (validItems ? "none" : "items")
        print("MD2_PREVIEW_MENU phase=\(boundPage.stage.rawValue) first=\(first) began=\(began) "
            + "evaluation=\(evaluationState.rawValue) performed=\(performed) dispatched=\(dispatched) ended=\(finished) released=\(released) "
            + "finalVisible=\(snapshot.visible) finalKey=\(snapshot.key.rawValue) restored=\(restored)")
        _ = try XCTUnwrap(began && restored && validItems ? true : nil,
                          "bound preview menu \(first): \(diagnostics)", file: file, line: line)
    }
}

/// A policy completion is a barrier for each exact attempted URL. JavaScript
/// evaluation completion alone can precede WebKit's navigation callback.
@MainActor private final class ContextMenuNavigationRecorder: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let coordinator: MarkdownPreviewView.Coordinator
    private(set) var completed: [URL] = []
    private(set) var diagnostics: [String] = []
    private(set) var createdWindow = false

    init(_ coordinator: MarkdownPreviewView.Coordinator) { self.coordinator = coordinator }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        coordinator.webView(webView, decidePolicyFor: navigationAction) { policy in
            if let url = navigationAction.request.url { self.completed.append(url) }
            self.diagnostics.append("\(navigationAction.request.url?.absoluteString ?? "nil") policy=\(policy.rawValue)")
            decisionHandler(policy)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let created = coordinator.webView(webView, createWebViewWith: configuration,
                                          for: navigationAction, windowFeatures: windowFeatures)
        if let url = navigationAction.request.url { completed.append(url) }
        diagnostics.append("new-window \(navigationAction.request.url?.absoluteString ?? "nil")")
        createdWindow = createdWindow || created != nil
        return created
    }
}
