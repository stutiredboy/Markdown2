import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import MD2App

final class FindBarLayoutGUITests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
                          "Set MD2_RUN_GUI_TESTS=1 to run interaction GUI tests.")
    }

    @MainActor
    func testFindReplaceControlsFitAtMinimumEditorWidthInBothLanguages() throws {
        for language in [AppLanguage.english, .zhHans] {
            for query in ["", "needle", "missing"] {
                let harness = InteractionTestWindow()
                defer { harness.close() }
                harness.settings.language = language
                var pressed = Set<String>()
                var closeCalls = 0
                let bar = makeBar(harness, query: query, onAction: { pressed.insert($0) },
                                  onClose: { closeCalls += 1; pressed.insert("close") })
                let measurement = NativeFindBarController(rootView: bar)
                let widths: [CGFloat?] = [nil, .infinity, DocumentLayoutMetrics.splitEditorMinWidth]
                for width in widths {
                    let size = measurement.barSize(for: width)
                    XCTAssertTrue(size.width.isFinite && size.height.isFinite && size.height > 0,
                                  "\(language) query=\(query): invalid native bar measurement \(size) at width \(String(describing: width))")
                }
                harness.host(NativeFindBar(pane: .editor) { bar }.frame(width: DocumentLayoutMetrics.splitEditorMinWidth),
                             width: 360, height: 150)
                let buttons = harness.descendants(NSButton.self)
                _ = try checkClose(harness, language: language, context: "initial query=\(query)")
                for (index, button) in buttons.enumerated() {
                    let frame = harness.window.convertToScreen(button.convert(button.bounds, to: nil))
                    XCTAssertFalse(frame.isEmpty)
                    XCTAssertTrue(harness.screenBounds.insetBy(dx: -1, dy: -1).contains(frame),
                                  "\(language) query=\(query): button \(index) \(frame) outside \(harness.screenBounds)")
                    if button.isEnabled { button.performClick(nil); harness.spin() }
                }
                XCTAssertEqual(pressed, query.isEmpty ? ["close"] : ["previous", "next", "close", "replace", "all"])
                XCTAssertEqual(closeCalls, 1)
                for field in harness.descendants(NSTextField.self).filter({ $0.isEditable }) {
                    let frame = harness.window.convertToScreen(field.convert(field.bounds, to: nil))
                    XCTAssertTrue(harness.screenBounds.insetBy(dx: -1, dy: -1).contains(frame),
                                  "\(language) field clipped: \(frame)")
                    XCTAssertGreaterThan(frame.width, 35)
                    XCTAssertTrue(harness.window.makeFirstResponder(field))
                }
            }
        }

        let harness = InteractionTestWindow()
        defer { harness.close() }
        harness.settings.language = .english
        let update = FindPressHostState()
        let bar = makeBar(harness, query: "needle", onAction: { _ in update.otherActions += 1 }, onClose: update.close)
        harness.host(FindPressHost(state: update, bar: bar), width: 360, height: 150)
        let root = try XCTUnwrap(harness.window.contentView)
        var (close, element) = try checkClose(harness, language: .english, context: "before language update")
        let original = close
        let originalCell = close.cell
        let query = try XCTUnwrap(harness.queryField)
        func stillMounted() -> Bool {
            harness.window.contentView === root && root.window === harness.window && harness.window.isVisible
                && original.window === harness.window && original.isDescendant(of: root)
                && query.window === harness.window && query.isDescendant(of: root)
        }
        for language in [AppLanguage.zhHans, .english] {
            harness.settings.language = language
            let title = closeTitle(language)
            harness.spin(until: {
                let exposed = NSAccessibility.unignoredChildrenForOnlyChild(from: original)
                let publicButton = exposed.first as? any NSAccessibilityProtocol
                return original.toolTip == title && publicButton?.accessibilityLabel() == title
                    && publicButton?.accessibilityHelp() == title
            })
            (close, element) = try checkClose(harness, language: language, context: "after language update")
            XCTAssertTrue(close === original && stillMounted())
            XCTAssertEqual(update.responses, 0)
            XCTAssertEqual(update.otherActions, 0)
        }
        let exposed = NSAccessibility.unignoredChildrenForOnlyChild(from: close)
        let target = element as AnyObject
        let correctTarget = exposed.count == 1 && exposed.first.map { ($0 as AnyObject) === target } == true
            && (target === close || target === close.cell) && close === original && stillMounted()
            && element.isAccessibilityElement() && element.isAccessibilityEnabled()
            && element.accessibilityRole() == .button
            && (element.accessibilityWindow() as AnyObject?) === harness.window
        let before = update.responses
        guard correctTarget, before == 0, update.otherActions == 0 else {
            return XCTFail("Find close lost its unique original target or responded before the press")
        }
        let sameCell = close.cell === originalCell
        update.beginPress()
        let raw = element.accessibilityPerformPress()
        let atReturn = update.responses
        func removedFromSameRoot() -> Bool {
            harness.window.contentView === root && root.window === harness.window && harness.window.isVisible
                && original.window == nil && !original.isDescendant(of: root)
                && query.window == nil && !query.isDescendant(of: root)
                && !harness.descendants(NSButton.self).contains { $0.accessibilityIdentifier() == "findClose" }
                && !harness.descendants(NSTextField.self).contains(where: \.isEditable)
        }
        harness.spin(until: removedFromSameRoot)
        update.endPress()
        let proof = FindPressEvidence(raw: raw, calls: update.calls, before: before, atReturn: atReturn,
                                      after: update.responses, otherActions: update.otherActions,
                                      originalTarget: correctTarget, unmountedInSameWindow: removedFromSameRoot())
        let detail = "rawPress=\(proof.raw) calls=\(proof.calls) responses=\(proof.before)/\(proof.atReturn)/\(proof.after) "
            + "otherActions=\(proof.otherActions) originalTarget=\(proof.originalTarget) sameCell=\(sameCell) "
            + "unmountedInSameWindow=\(proof.unmountedInSameWindow) executed=\(proof.executed)"
        print("MD2_FIND_AX_UPDATE \(detail)")
        XCTAssertTrue(proof.executed, detail)
    }

    @MainActor
    private func makeBar(_ harness: InteractionTestWindow, query: String,
                         onAction: @escaping (String) -> Void, onClose: @escaping () -> Void) -> EditorFindBar {
        var queryValue = query
        var replacement = "replacement"
        let status = query.isEmpty ? "" : (query == "missing" ? harness.settings.text(.noResults) : "999 of 999")
        return EditorFindBar(
            query: Binding(get: { queryValue }, set: { queryValue = $0 }),
            replacement: Binding(get: { replacement }, set: { replacement = $0 }),
            showsReplace: true, focusToken: UUID(), statusText: status,
            settings: harness.settings, onSubmitQuery: {},
            onNext: { onAction("next") }, onPrevious: { onAction("previous") },
            onReplace: { onAction("replace") }, onReplaceAll: { onAction("all") }, onClose: onClose)
    }

    private func closeTitle(_ language: AppLanguage) -> String {
        language == .english ? "Close find bar" : "关闭查找栏"
    }

    @MainActor
    private func checkClose(_ harness: InteractionTestWindow, language: AppLanguage, context: String)
        throws -> (NSButton, any NSAccessibilityProtocol) {
        let buttons = harness.descendants(NSButton.self)
        let matches = buttons.filter { $0.accessibilityIdentifier() == "findClose" }
        let scene = "\(language) \(context) buttons=\(buttons.count) closeButtons=\(matches.count)"
        XCTAssertEqual(buttons.count, 5, scene)
        let close = try XCTUnwrap(matches.count == 1 ? matches.first : nil, scene)
        let sameWindow = close.window === harness.window
        let exposed = NSAccessibility.unignoredChildrenForOnlyChild(from: close)
        let entity = "\(scene) closeIsElement=\(close.isAccessibilityElement()) exposed=\(exposed.count) "
            + "sameWindow=\(sameWindow) label=\(close.accessibilityLabel() ?? "missing") "
            + "help=\(close.accessibilityHelp() ?? "missing") tooltip=\(close.toolTip ?? "missing") "
            + "image=\(close.image?.accessibilityDescription ?? "missing") enabled=\(close.isEnabled)"
        let element = try XCTUnwrap(exposed.count == 1 ? exposed.first as? any NSAccessibilityProtocol : nil, entity)
        let isCell = (element as AnyObject) === close.cell
        let role = element.accessibilityRole()
        let axWindow = (element.accessibilityWindow() as AnyObject?) === harness.window
        let detail = "\(entity) originalCell=\(isCell) role=\(role?.rawValue ?? "missing") axWindow=\(axWindow) "
            + "axLabel=\(element.accessibilityLabel() ?? "missing") axHelp=\(element.accessibilityHelp() ?? "missing") "
            + "axEnabled=\(element.isAccessibilityEnabled())"
        let title = closeTitle(language)
        XCTAssertEqual(harness.settings.text(.closeFind), title, detail)
        XCTAssertTrue(sameWindow, detail)
        XCTAssertTrue((element as AnyObject) === close || isCell, detail)
        XCTAssertTrue(element.isAccessibilityElement(), detail)
        XCTAssertTrue(axWindow, detail)
        XCTAssertEqual(role, .button, detail)
        XCTAssertEqual(element.accessibilityLabel(), title, detail)
        XCTAssertEqual(element.accessibilityHelp(), title, detail)
        XCTAssertTrue(element.isAccessibilityEnabled(), detail)
        XCTAssertEqual(close.accessibilityLabel(), title, detail)
        XCTAssertEqual(close.accessibilityHelp(), title, detail)
        XCTAssertEqual(close.toolTip, title, detail)
        XCTAssertEqual(close.image?.accessibilityDescription, title, detail)
        XCTAssertTrue(close.isEnabled, detail)
        print("MD2_FIND_AX \(detail)")
        return (close, element)
    }

    @MainActor
    func testSplitWithOutlineKeepsFindControlsInside360PointEditor() throws {
        var outlierDiagnostics: [String] = []
        defer {
            if !outlierDiagnostics.isEmpty {
                FileHandle.standardError.write(Data((outlierDiagnostics.joined(separator: "\n") + "\n").utf8))
            }
        }
        for language in [AppLanguage.english, .zhHans] {
            let harness = InteractionTestWindow()
            defer { harness.close() }
            harness.settings.language = language
            harness.settings.newDocumentMode = .split
            harness.settings.showsOutlineByDefault = true
            harness.store.text = "# Heading\n\nneedle one\n\nneedle two"
            harness.host(ContentView(document: harness.store, settings: harness.settings, onOpen: {}), width: 1046)
            let split = try XCTUnwrap(harness.descendants(NSSplitView.self).first)
            split.setPosition(360, ofDividerAt: 0)
            harness.spin()
            harness.store.requestFind(.showReplace)
            harness.spin()
            for query in ["", "needle", "missing"] {
                try harness.enterQuery(query)
                harness.spin(for: 0.4)
                let editor = try XCTUnwrap(harness.store.editorSession.textView)
                let pane = try XCTUnwrap(split.subviews.first)
                let bounds = harness.window.convertToScreen(pane.convert(pane.bounds, to: nil))
                let scroll = try XCTUnwrap(editor.enclosingScrollView)
                let sourceBounds = harness.window.convertToScreen(scroll.convert(scroll.bounds, to: nil))
                XCTAssertEqual(bounds.width, 360, accuracy: 1)
                // Document-wide controls can live above the split. Identify the
                // native find owner, then measure every control in that bar;
                // geometry must never decide which find controls are tested.
                let controls = try editorFindControls(in: harness)
                for control in harness.descendants(NSButton.self).map({ $0 as NSView }) + harness.descendants(NSTextField.self).filter({ $0.isEditable }) {
                    let frame = harness.window.convertToScreen(control.convert(control.bounds, to: nil))
                    if !bounds.insetBy(dx: -1, dy: -1).contains(frame) {
                        outlierDiagnostics.append(controlIdentity(control, frame: frame, editorBounds: bounds,
                            language: language.rawValue, query: query))
                    }
                }
                for control in controls {
                    let frame = harness.window.convertToScreen(control.convert(control.bounds, to: nil))
                    XCTAssertTrue(bounds.insetBy(dx: -1, dy: -1).contains(frame), "\(language) query=\(query): \(frame) outside editor \(bounds)")
                    XCTAssertGreaterThanOrEqual(frame.minY, sourceBounds.maxY - 1, "the bar must not obscure source text")
                }
                try harness.capture("split-\(language.rawValue)-\(query.isEmpty ? "empty" : query)")
            }
        }
    }

    @MainActor func testPreviewFindLeavesTheHeadingMatchAndScrollbarAccessibleAt980Points() throws {
        for mode in [EditorMode.read, .split] {
            _ = try checkPreviewFind(mode, trial: nil)
            try PreviewScrollTrackGroup.verify(mode == .read ? .findRead : .findSplit) { trial in
                let sample = try checkPreviewFind(mode, trial: trial)
                return try XCTUnwrap(sample)
            }
        }
    }

    @MainActor private func checkPreviewFind(_ mode: EditorMode, trial: PreviewScrollTrackGroup.Trial?) throws
        -> PreviewScrollTrackGroup.Sample? {
        let isLong = trial != nil
        let filler = String(repeating: "Filler paragraph.\n\n", count: 65)
        let h = InteractionTestWindow()
        defer { h.close() }
        h.settings.newDocumentMode = mode
        if isLong { h.settings.language = PreviewScrollTrackGroup.reviewedPreviewLanguage }
        h.window.appearance = NSAppearance(named: mode == .read ? .aqua : .darkAqua)
        h.store.text = isLong
            ? filler + "# Middle section\n\nNeedle in this section.\n\n" + filler
            : "# Needle in the heading\n\nFirst line below it."
        h.host(ContentView(document: h.store, settings: h.settings, onOpen: {}), width: 980)
        let web = try XCTUnwrap(h.descendants(WKWebView.self).first)
        try h.waitForPage("document.querySelector('h1')?.nextElementSibling?.tagName === 'P'",
                          in: web, context: "fixture loaded")
        let show = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: h.window.windowNumber,
            context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
        XCTAssertTrue(web.performKeyEquivalent(with: show))
        h.spin(until: { h.queryField != nil })
        try h.enterQuery("Needle")
        let visible = """
            (() => {
                const heading = document.querySelector('main h1');
                const current = Array.from(CSS.highlights.get('md2-find-current') || [])[0];
                return !!current && [heading, heading.nextElementSibling, current].every(element => {
                    const r = element.getBoundingClientRect();
                    return r.height > 0 && r.top >= 0 && r.bottom <= innerHeight;
                });
            })()
            """
        try h.waitForPage(visible, in: web, context: "visible heading, first line and hit in \(mode), long=\(isLong)")
        var responder: NSResponder? = h.queryField
        while let current = responder, !(current is NativeFindPaneOwner) { responder = current.nextResponder }
        XCTAssertEqual((responder as? NativeFindPaneOwner)?.findPane, .preview)
        let bar = try XCTUnwrap((responder as? NSViewController)?.view)
        let viewport = web.convert(web.bounds, to: nil)
        let findBounds = bar.convert(bar.bounds, to: nil)
        XCTAssertGreaterThan(findBounds.height, 20)
        XCTAssertGreaterThanOrEqual(findBounds.minY, viewport.maxY - 0.5,
            "Find covers the WebKit viewport in \(mode): \(findBounds) vs \(viewport)")
        let root = try XCTUnwrap(h.window.contentView)
        for y in [viewport.minY + 2, viewport.midY, viewport.maxY - 2] {
            let edge = NSPoint(x: viewport.maxX - 2, y: y)
            let hit = try XCTUnwrap(root.hitTest(root.convert(edge, from: nil)))
            XCTAssertTrue(hit === web || hit.isDescendant(of: web),
                          "preview scrollbar lane hits \(hit) instead of WebKit in \(mode)")
        }
        let isDark = try XCTUnwrap(try h.js("matchMedia('(prefers-color-scheme: dark)').matches", web) as? Bool)
        XCTAssertEqual(isDark, mode == .split)
        try verifyPaintedMatch(in: web, h, expectedRGB: isDark ? [255, 189, 92] : [255, 172, 66], name: "preview-find-\(mode.rawValue)-\(isLong ? "middle" : "first-line")")
        guard let trial else { return nil }
        let foundAt = try XCTUnwrap(try h.js("scrollY", web) as? Double)
        XCTAssertGreaterThan(foundAt, 0, "Find must reach the middle of the document")
        let sample = try h.measurePreviewScrollTrack(trial, in: web, from: foundAt, past: foundAt + 10)
        XCTAssertNotNil(h.queryField)
        return sample
    }

    /// AppKit can cache an earlier frame of WebKit's remote layer even after a
    /// DOM geometry read. Inspect the painted match in WebKit's own snapshot.
    @MainActor private func verifyPaintedMatch(in web: WKWebView, _ h: InteractionTestWindow,
                                                expectedRGB: [Int], name: String) throws {
        let metrics = try XCTUnwrap(try h.js("""
            (() => {
                const range = Array.from(CSS.highlights.get('md2-find-current'))[0];
                const r = range.getBoundingClientRect();
                return [r.left, r.top, r.width, r.height];
            })()
            """, web) as? [CGFloat])
        XCTAssertEqual(metrics.count, 4)
        guard metrics.count == 4 else { return }
        let rect = CGRect(x: metrics[0], y: metrics[1], width: metrics[2], height: metrics[3])
        // The outline and the font paint can be delivered in different WebKit
        // frames. Poll actual painted pixels while the native bar is open.
        let deadline = Date().addingTimeInterval(2)
        var paint = try captureMatch(in: web, rect: rect, expectedRGB: expectedRGB)
        while paint.fills <= 12 && Date() < deadline {
            h.spin(for: 1.0 / 60)
            paint = try autoreleasepool { try captureMatch(in: web, rect: rect, expectedRGB: expectedRGB) }
        }
        guard paint.fills > 12 else {
            return XCTFail("only \(paint.fills) of 96 points paint the match background at \(rect) in \(name)")
        }
        if let dir = ProcessInfo.processInfo.environment["MD2_INTERACTION_EVIDENCE_DIR"] {
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: paint.frame).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
        }
    }

    @MainActor private func captureMatch(in web: WKWebView, rect: CGRect, expectedRGB: [Int]) throws
        -> (frame: CGImage, fills: Int) {
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = true
        let done = expectation(description: "WebKit paints the located match")
        var image: NSImage?
        web.takeSnapshot(with: config) { value, _ in image = value; done.fulfill() }
        wait(for: [done], timeout: 8)
        let frame = try XCTUnwrap(image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let sx = CGFloat(frame.width) / web.bounds.width, sy = CGFloat(frame.height) / web.bounds.height
        let box = rect.applying(CGAffineTransform(scaleX: sx, y: sy))
        let crop = try XCTUnwrap(frame.cropping(to: box.integral))
        // Render into a known sRGB byte layout. AppKit's colorAt may label RGB
        // bytes as calibrated RGB and convert them a second time on readback.
        let width = 12, height = 8, bytesPerPixel = 4
        let colors = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let sample = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * bytesPerPixel, space: colors, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        sample.interpolationQuality = .none
        sample.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = try XCTUnwrap(sample.data).assumingMemoryBound(to: UInt8.self)
        let matching = (0..<(width * height)).filter { index in
            (0..<3).allSatisfy { channel in
                abs(Int(bytes[index * bytesPerPixel + channel]) - expectedRGB[channel]) < 10
            }
        }
        return (frame, matching.count)
    }

    @MainActor
    private func editorFindControls(in harness: InteractionTestWindow) throws -> [NSView] {
        let query = try XCTUnwrap(harness.queryField)
        var owners: [NSViewController] = []
        var responder: NSResponder? = query
        while let current = responder, current !== harness.window {
            if let owner = current as? NativeFindPaneOwner {
                XCTAssertTrue(owner.findPane == .editor)
                owners.append(try XCTUnwrap(current as? NSViewController))
            }
            responder = current.nextResponder
        }
        XCTAssertEqual(owners.count, 1, "the query must belong to exactly one native editor find bar")
        let root = try XCTUnwrap(owners.first).view
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let views = descendants(root)
        let buttons = views.compactMap { $0 as? NSButton }
        let fields = views.compactMap { $0 as? NSTextField }.filter { $0.isEditable }
        XCTAssertEqual(buttons.count, 9, "previous, next, close, four options, replace, replace all")
        XCTAssertEqual(buttons.filter { $0.accessibilityIdentifier() == "findRegex" }.count, 1)
        XCTAssertEqual(fields.count, 2, "query and replacement must both be measured")
        XCTAssertTrue(fields.contains { $0 === query })
        XCTAssertEqual(fields.filter { $0.placeholderString == harness.settings.text(.replaceWith) }.count, 1)
        return buttons.map { $0 as NSView } + fields
    }

    /// Keep unrelated whole-window outliers visible in CI evidence. This does
    /// not determine membership or change any find-control geometry assertion.
    @MainActor
    private func controlIdentity(_ control: NSView, frame: NSRect, editorBounds: NSRect,
                                 language: String, query: String) -> String {
        var owner = "none"
        var responder: NSResponder? = control
        while let current = responder {
            if let paneOwner = current as? NativeFindPaneOwner { owner = String(describing: paneOwner.findPane) }
            responder = current.nextResponder
        }
        let row: [String: String] = ["language": language, "query": query,
            "class": String(describing: type(of: control)), "title": (control as? NSButton)?.title ?? "",
            "identifier": control.accessibilityIdentifier() ?? "", "owner": owner,
            "frame": NSStringFromRect(frame), "editor": NSStringFromRect(editorBounds)]
        let data = try! JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
        return "MD2_FIND_LAYOUT_OUTLIER " + String(decoding: data, as: UTF8.self)
    }


}

struct FindPressEvidence {
    let raw: Bool
    let calls: Int
    let before: Int
    let atReturn: Int
    let after: Int
    let otherActions: Int
    let originalTarget: Bool
    let unmountedInSameWindow: Bool

    var executed: Bool {
        originalTarget && calls == 1 && before == 0 && (0...1).contains(atReturn) && after == 1
            && otherActions == 0 && unmountedInSameWindow
    }
}

@MainActor
private final class FindPressHostState: ObservableObject {
    @Published private(set) var showsFind = true
    private(set) var calls = 0
    private(set) var responses = 0
    var otherActions = 0
    private var pressing = false

    func beginPress() {
        calls += 1
        pressing = true
    }

    func endPress() { pressing = false }

    func close() {
        responses += 1
        guard pressing, responses == 1 else {
            return XCTFail("Find close responded more than once or outside the authorized press")
        }
        showsFind = false
    }
}

private struct FindPressHost: View {
    @ObservedObject var state: FindPressHostState
    let bar: EditorFindBar

    var body: some View {
        if state.showsFind {
            NativeFindBar(pane: .editor) { bar }.frame(width: DocumentLayoutMetrics.splitEditorMinWidth)
        }
    }
}
