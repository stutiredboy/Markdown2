import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import MD2App


/// Observe the real WebKit highlight registry. A match spanning multiple
/// inline text nodes contributes one range per painted fragment.
enum PreviewFindRanges {
    static let all = "Array.from(CSS.highlights.get('md2-find') ?? [])"
    static let count = "(CSS.highlights.get('md2-find')?.size ?? 0)"
    static let currentCount = "(CSS.highlights.get('md2-find-current')?.size ?? 0)"
    static let firstText = "\(all)[0]?.toString()"
    static let currentIndex = "\(all).findIndex(range => CSS.highlights.get('md2-find-current')?.has(range))"
}

enum PageWaitObservation {
    case narrow(PreviewCopySample, activationRequested: Bool = false)
    case footnoteBottom
    case footnoteAbove
    case mermaidKeyboardPan

    var label: String {
        switch self {
        case .narrow(let sample, _): "narrow-\(sample.rawValue)"
        case .footnoteBottom: "footnoteBottom"
        case .footnoteAbove: "footnoteAbove"
        case .mermaidKeyboardPan: "mermaidKeyboardPan"
        }
    }

    var fields: [(name: String, expression: String)] {
        switch self {
        case .narrow(let sample, _):
            [
                ("width420", "innerWidth === 420"),
                ("bodyFont16", "!!document.body && getComputedStyle(document.body).fontSize === '16px'"),
                ("targetExists", "!!document.querySelector('\(sample.selector)')"),
                ("singleRange", "getSelection()?.rangeCount === 1"),
                ("contextSaved", "!!window.__md2TestCopy")
            ]
        case .footnoteBottom, .footnoteAbove:
            [
                ("typeset", "!!document.querySelector('section.footnotes .katex')"),
                ("nearBottom", "referenceBox !== undefined && referenceBox.bottom > innerHeight - 20"),
                ("referenceVisible", "referenceBox !== undefined && referenceBox.top >= 0 && referenceBox.bottom <= innerHeight"),
                ("scrolled", "scrollY > 0"),
                ("tooltipExists", "!!tooltip"),
                ("aboveReference", "!!tooltip && referenceBox !== undefined && tooltip.getBoundingClientRect().bottom < referenceBox.top")
            ]
        case .mermaidKeyboardPan:
            [
                ("canvasExists", "!!diagramCanvas"),
                ("canvasFocused", "!!diagramCanvas && document.activeElement === diagramCanvas"),
                ("originalSVG", "diagramCanvas?.contains(window.originalDiagram) === true"),
                ("horizontalRoom", "!!diagramCanvas && diagramCanvas.scrollWidth > diagramCanvas.clientWidth"),
                ("panned", "!!diagramCanvas && diagramCanvas.scrollLeft > 0")
            ]
        }
    }

    func script(predicate: String) -> String {
        let expressions = fields.map { "\($0.name): (\($0.expression))" }.joined(separator: ",")
        return """
            (() => {
                const matches = (\(predicate)) === true;
                const ready = document.readyState;
                try {
                    const referenceBox = document.querySelector('sup.footnote-ref a')?.getBoundingClientRect();
                    const tooltip = document.querySelector('body > .md2-footnote-tooltip');
                    const diagramCanvas = document.querySelector('.md2-diagram-canvas');
                    return {matches, ready, \(expressions)};
                } catch (_) { return {matches, ready}; }
            })()
            """
    }

    func summary(_ values: [String: Any]) -> String {
        let knownStates = ["loading", "interactive", "complete"]
        let ready = (values["ready"] as? String).flatMap { knownStates.contains($0) ? $0 : nil }
        return "subject=\(label) ready=\(ready ?? "unknown") " + fields.map { field in
            "\(field.name)=\((values[field.name] as? Bool).map(String.init) ?? "unavailable")"
        }.joined(separator: " ")
    }
}

@MainActor
final class InteractionTestWindow {
    let store: DocumentStore
    let window: NSWindow
    let suite = "FindInteractionGUITests-\(UUID().uuidString)"
    let settings: AppSettings
    private var exercisedPreviewTrack = false
    init(store: DocumentStore = DocumentStore(), window: NSWindow? = nil) {
        _ = NSApplication.shared
        self.store = store
        settings = AppSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.newDocumentMode = .write
        settings.defaultMode = .write
        settings.showsOutlineByDefault = false
        self.window = window ?? NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 650),
                                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        self.window.isReleasedWhenClosed = false
        self.window.animationBehavior = .none
    }
    func host<V: View>(_ root: V, width: CGFloat = 900, height: CGFloat = 650, orderKey: Bool = true) {
        window.title = store.displayTitle
        window.representedURL = store.fileURL
        window.setContentSize(NSSize(width: width, height: height))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let host = NSHostingView(rootView: root)
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        window.contentView = container
        if orderKey {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
        spin(for: 0.4)
    }
    var screenBounds: NSRect { window.convertToScreen(window.contentView!.bounds) }
    var queryField: NSTextField? { descendants(NSTextField.self).first { $0.placeholderString == settings.text(.findPlaceholder) } }
    func descendants<T: NSView>(_ type: T.Type, in root: NSView? = nil) -> [T] {
        func visit(_ view: NSView) -> [T] { ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap(visit) }
        guard let content = root ?? window.contentView else { return [] }
        return visit(content)
    }
    func press(_ key: L10nKey) throws {
        XCTAssertEqual(key, .closeFind)
        let query = try XCTUnwrap(queryField)
        var responder: NSResponder? = query
        while let current = responder, !(current is NativeFindPaneOwner) {
            responder = current.nextResponder
        }
        let owner = try XCTUnwrap(responder as? NSViewController, "the native query must have a Find bar owner")
        let queryCenterY = query.convert(query.bounds, to: nil).midY
        let queryRowButtons = descendants(NSButton.self, in: owner.view).filter {
            let frame = $0.convert($0.bounds, to: nil)
            return frame.minY <= queryCenterY && queryCenterY <= frame.maxY
        }
        // Close follows Previous and Next in the query row. Replace All may
        // extend farther right on the replacement row at narrow widths.
        XCTAssertEqual(queryRowButtons.count, 3)
        let button = try XCTUnwrap(queryRowButtons.max {
            $0.convert($0.bounds, to: nil).midX < $1.convert($1.bounds, to: nil).midX
        })
        button.performClick(nil)
        spin(until: { queryField == nil })
        XCTAssertNil(queryField, "closing Find must remove its native query field")
    }

    func findOwner(of field: NSTextField) -> (NSViewController & NativeFindPaneOwner)? {
        var responder: NSResponder? = field
        while let current = responder, current !== window {
            if let owner = current as? (NSViewController & NativeFindPaneOwner) { return owner }
            responder = current.nextResponder
        }
        return nil
    }

    func closeNarrowFind(query: NSTextField, lastField: NSTextField, owner: NSViewController & NativeFindPaneOwner,
                         root: NSView, pane: SplitPane, focusTarget: NSView, mode: EditorMode,
                         language: AppLanguage) throws {
        let phase = "MD2_FIND_CLOSE language=\(language.rawValue) mode=\(mode)"
        let deadline = ContinuousClock.now + .seconds(5)
        var matchCount = 0
        var attempted = false
        func queries() -> [NSTextField] {
            descendants(NSTextField.self, in: root).filter { $0.placeholderString == settings.text(.findPlaceholder) }
        }
        func sampleWindow() -> Bool {
            Self.deliverWindowEvents()
            root.layoutSubtreeIfNeeded()
            return window.contentView === root && ForegroundTestWindow.isReady(window, target: root)
        }
        func sourceVisible() -> Bool? { pane == .editor ? store.editorSession.find.isSourceFindVisible : nil }
        func require(_ ready: Bool, _ first: String) throws {
            _ = try XCTUnwrap(ready ? true : nil, "\(phase) first=\(first) matches=\(matchCount) attempted=\(attempted)")
        }
        try require(sampleWindow() && owner.view.window === window && owner.view.isDescendant(of: root)
            && NarrowFindClose.sameOwner(ObjectIdentifier(owner), [findOwner(of: query), findOwner(of: lastField)]
                .map { $0.map(ObjectIdentifier.init) }) && owner.findPane == pane, "owner")
        let candidates = queries()
        try require(candidates.count == 1 && candidates.first === query
            && query.window === window && lastField.window === window
            && !query.isHiddenOrHasHiddenAncestor && !lastField.isHiddenOrHasHiddenAncestor
            && lastField.currentEditor() != nil && lastField.currentEditor() === window.firstResponder
            && NativeFindFocus.pane(in: window) == pane && sourceVisible() != false, "field")

        let matches = descendants(NSButton.self, in: owner.view).filter { $0.accessibilityIdentifier() == "findClose" }
        matchCount = matches.count
        try require(matchCount == 1, matchCount == 0 ? "missing" : "duplicate")
        let close = matches[0]
        let visibleFrame = close.convert(close.visibleRect, to: owner.view)
        try require(close.isEnabled && close.window === window && close.isDescendant(of: owner.view)
            && !close.isHiddenOrHasHiddenAncestor && !visibleFrame.isEmpty
            && owner.view.visibleRect.contains(visibleFrame) && close.target != nil && close.action != nil
            && .now < deadline, "disabled")
        attempted = true
        close.performClick(nil)

        var last = "refocus"
        repeat {
            PreviewInteraction.yield()
            if sampleWindow() {
                if let removal = NarrowFindClose.removal(sourceVisible: sourceVisible(),
                        originalAttached: query.window != nil || query.isDescendant(of: root), allQueries: queries().count) {
                    last = removal.rawValue
                } else if let responder = window.firstResponder as? NSView, focusTarget.window === window,
                          NativeFindFocus.pane(in: window) == nil,
                          responder === focusTarget || responder.isDescendant(of: focusTarget), .now < deadline {
                    print("\(phase) result=detached refocused=true matches=\(matchCount) attempted=\(attempted)")
                    return
                } else {
                    last = "refocus"
                }
            } else {
                last = "refocus"
            }
        } while .now < deadline
        try require(false, last)
    }
    func findKey(previous: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero,
                         modifierFlags: previous ? [.command, .shift] : .command,
                         timestamp: 0, windowNumber: window.windowNumber, context: nil,
                         characters: "g", charactersIgnoringModifiers: "g", isARepeat: false, keyCode: 5)!
    }
    func enterQuery(_ value: String) throws {
        let field = try XCTUnwrap(queryField)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor())
        editor.selectAll(nil)
        editor.insertText(value)
    }
    func js(_ script: String, _ web: WKWebView) throws -> Any? {
        var done = false
        var result: Any?
        var error: Error?
        web.evaluateJavaScript(script) { value, failure in result = value; error = failure; done = true }
        spin(until: { done })
        XCTAssertTrue(done)
        if let error { throw error }
        return result
    }
    /// Observe the page the user will act on; a WKWebView in the hierarchy can
    /// still contain about:blank or an outgoing render. Never run find ourselves
    /// to satisfy the condition: the product must restore its own query.
    func waitForPage(_ predicate: String, in web: WKWebView, context: String,
                     requireLoaded: Bool = true, requireKeyWindow: Bool = false,
                     supervisedCheck: (() throws -> Void)? = nil,
                     activateOrdinaryWindow: (() -> Void)? = nil,
                     observation: PageWaitObservation? = nil,
                     fixtureReady: (() throws -> Bool)? = nil,
                     file: StaticString = #filePath, line: UInt = #line) throws {
        var satisfied = false
        var lastError: Error?
        var stopped: Error?
        let observationScript = observation?.script(predicate: predicate)
        var attempts = 0
        var lastObservation = ""
        let initiallyKey = window.isKeyWindow
        var activation = OrdinaryWindowActivation()
        spin(until: {
            do { try supervisedCheck?() } catch { stopped = error; return true }
            do {
                if let fixtureReady, try !fixtureReady() { return false }
            } catch {
                stopped = error
                return true
            }
            if requireKeyWindow {
                if let activateOrdinaryWindow {
                    activation.update(deliverEvents: deliverTrackWindowEvents, windowState: {
                        (web.window === window && window.isVisible, NSApp.isActive && window.isKeyWindow)
                    }, activate: activateOrdinaryWindow)
                } else {
                    deliverTrackWindowEvents()
                }
            }
            attempts += 1
            do {
                let result = try js(observationScript ?? predicate, web)
                let values = result as? [String: Any]
                let matches = observation == nil ? result as? Bool == true : values?["matches"] as? Bool == true
                let loaded = (web.navigationDelegate as? MarkdownPreviewView.Coordinator)?.isLoaded == true
                let loading = web.isLoading
                let sameWindow = web.window === window
                let keyWindow = window.isKeyWindow
                satisfied = matches && (!requireLoaded || (loaded && !loading))
                    && (!requireKeyWindow || (sameWindow && keyWindow && (activateOrdinaryWindow == nil || NSApp.isActive)))
                if let observation {
                    lastObservation = "\(observation.summary(values ?? [:])) matches=\(matches) loaded=\(loaded) "
                        + "loading=\(loading) sameWindow=\(sameWindow) keyWindow=\(keyWindow)"
                    if case .narrow(_, let wasRequested) = observation, !satisfied {
                        lastObservation += " initiallyKey=\(initiallyKey) activationRequested=\(wasRequested || activation.requested) appActive=\(NSApp.isActive)"
                            + " ownWindowVisible=\(window.isVisible) canBecomeKey=\(window.canBecomeKey)"
                            + " otherAppWindowKey=\(NSApp.keyWindow.map { $0 !== window } ?? false)"
                    }
                }
            } catch {
                lastError = error
                if let observation { lastObservation = "subject=\(observation.label) javascriptFailed=true" }
            }
            do {
                if let fixtureReady, try !fixtureReady() { satisfied = false }
            } catch {
                stopped = error
                return true
            }
            return satisfied
        })
        if let stopped { throw stopped }
        try supervisedCheck?()
        guard !satisfied else { return }
        if supervisedCheck != nil { throw ClipboardFault.context }
        if observation != nil {
            _ = try XCTUnwrap(nil as Bool?, "MD2_GUI_WAIT attempts=\(attempts) \(lastObservation)", file: file, line: line)
            return
        }
        let page = try? js("""
            JSON.stringify({url:location.href,ready:document.readyState,
              text:document.querySelector('main')?.textContent.slice(0,600),
              paragraphs:document.querySelectorAll('p').length,
              findAPI:typeof window.__md2Find,matches:\(PreviewFindRanges.count),
              index:\(PreviewFindRanges.currentIndex)})
            """, web)
        let coordinator = web.navigationDelegate as? MarkdownPreviewView.Coordinator
        _ = try XCTUnwrap(satisfied ? true : nil,
            "\(context): isLoading=\(web.isLoading), loaded=\(String(describing: coordinator?.isLoaded)), query=\(String(describing: coordinator?.lastFindQuery)), page=\(String(describing: page)), error=\(String(describing: lastError))",
            file: file, line: line)
    }

    struct OrdinaryWindowActivation {
        private(set) var requested = false

        @MainActor mutating func update(deliverEvents: () -> Void,
                                        windowState: () -> (sameWindow: Bool, key: Bool),
                                        activate: () -> Void) {
            if requested {
                deliverEvents()
            } else {
                requested = InteractionTestWindow.prepareOrdinaryKeyWindow(
                    deliverEvents: deliverEvents, windowState: windowState, activate: activate)
            }
        }
    }

    static func prepareOrdinaryKeyWindow(deliverEvents: () -> Void,
                                         windowState: () -> (sameWindow: Bool, key: Bool),
                                         activate: () -> Void) -> Bool {
        // The first event drain can revoke the key status seen after mounting.
        // Sample after it, using the fixture's original one activation opportunity.
        deliverEvents()
        let state = windowState()
        guard state.sameWindow, !state.key else { return false }
        activate()
        return true
    }


    private struct PreviewMountPage: Equatable {
        let coordinator: MarkdownPreviewView.Coordinator
        let navigation: WKNavigation
        let url: URL

        static func == (left: Self, right: Self) -> Bool {
            left.coordinator === right.coordinator && left.navigation === right.navigation && left.url == right.url
        }
    }

    func waitForSupervisedPreview(_ predicate: String, in web: WKWebView, check: () throws -> Void,
                                  authorize: (SupervisedPreviewMountActivation) throws -> Void,
                                  activate: (SupervisedPreviewMountActivation) -> Void) throws {
        let mount = SupervisedPreviewMount<PreviewMountPage>()

        func state() -> SupervisedPreviewMount<PreviewMountPage>.WindowState {
            let coordinator = web.navigationDelegate as? MarkdownPreviewView.Coordinator
            let page: PreviewMountPage?
            if let coordinator, let navigation = coordinator.documentLoader.currentNavigation,
               let url = coordinator.documentLoader.documentPageURL {
                page = PreviewMountPage(coordinator: coordinator, navigation: navigation, url: url)
            } else {
                page = nil
            }
            return .init(page: page, owned: web.window === window, visible: window.isVisible,
                         ready: coordinator?.isLoaded == true && !web.isLoading && web.url == page?.url,
                         key: window.isKeyWindow)
        }

        func advance(_ deadline: ContinuousClock.Instant) {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return }
            let parts = remaining.components
            let delay = min(0.01, Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(delay))
        }

        try mount.activateInitiallyIfNeeded(state: state, check: check, authorize: authorize, activate: activate)
        try mount.waitForKey(state: state, evaluate: { deadline in
            deliverTrackWindowEvents()
            try check()
            guard ContinuousClock.now < deadline else { throw ClipboardFault.expired }
            var reply: Result<Any, Error>?
            web.evaluateJavaScript(predicate, in: nil, in: .page) { reply = $0 }
            while reply == nil, ContinuousClock.now < deadline {
                try check()
                advance(deadline)
            }
            guard case let .success(value)? = reply else { return false }
            return value as? Bool == true
        }, check: check, authorize: authorize, activate: activate, advance: advance)
    }

    func measurePreviewScrollTrack(_ trial: PreviewScrollTrackGroup.Trial, in web: WKWebView,
                                   from start: Double, past target: Double, reposition: Bool = false) throws
        -> PreviewScrollTrackGroup.Sample {
        exercisedPreviewTrack = true
        // The contained WebKit instance must be drawable even when XCTest is
        // not the active application. Deliver no desktop mouse or key events.
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        deliverTrackWindowEvents()
        do {
            return try PreviewScrollTrackProbe(host: self, web: web).measure(trial, from: start, past: target, reposition: reposition)
        } catch {
            NSLog("Scroll track %@ %@: %@", trial.input.rawValue, trial.role.rawValue, String(describing: error))
            throw error
        }
    }

    /// Deliver only window-system notifications queued for the XCTest host.
    /// AppKit's run loop alone may leave visibility notifications unread.
    func deliverTrackWindowEvents() {
        Self.deliverWindowEvents()
    }

    static func deliverWindowEvents() {
        for _ in 0..<8 {
            guard let event = NSApp.nextEvent(matching: .appKitDefined, until: .now, inMode: .default,
                                             dequeue: true) else { break }
            NSApp.sendEvent(event)
        }
    }

    /// WebKit receives the native events at the CSS viewport coordinates.
    func drag(from start: NSPoint, to end: NSPoint, in web: WKWebView) throws {
        try moveMouse(to: start, in: web)
        web.mouseDown(with: try previewMouseEvent(.leftMouseDown, at: start, in: web))
        for step in 1...6 {
            let fraction = CGFloat(step) / 6
            let point = NSPoint(x: start.x + (end.x - start.x) * fraction,
                                y: start.y + (end.y - start.y) * fraction)
            try dragMouse(to: point, in: web)
            spin(for: 0.025)
        }
        web.mouseUp(with: try previewMouseEvent(.leftMouseUp, at: end, in: web))
    }

    func moveMouse(to point: NSPoint, in web: WKWebView) throws {
        web.mouseMoved(with: try previewMouseEvent(.mouseMoved, at: point, in: web))
    }

    func dragMouse(to point: NSPoint, in web: WKWebView) throws {
        web.mouseDragged(with: try previewMouseEvent(.leftMouseDragged, at: point, in: web))
    }

    func click(at point: NSPoint, count: Int = 1, modifiers: NSEvent.ModifierFlags = [], in web: WKWebView) throws {
        for click in 1...count {
            web.mouseDown(with: try previewMouseEvent(.leftMouseDown, at: point, in: web, count: click, modifiers: modifiers))
            web.mouseUp(with: try previewMouseEvent(.leftMouseUp, at: point, in: web, count: click, modifiers: modifiers))
        }
    }

    func previewMouseEvent(_ type: NSEvent.EventType, at point: NSPoint, in web: WKWebView,
                                   count: Int = 1, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let y = web.isFlipped ? point.y : web.bounds.height - point.y
        let location = web.convert(NSPoint(x: point.x, y: y), to: nil)
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : count,
            pressure: type == .leftMouseDown || type == .leftMouseDragged ? 1 : 0))
    }

    func targetRect(_ range: NSRange, in editor: NSTextView) -> NSRect {
        guard let layout = editor.layoutManager, let container = editor.textContainer else { return .zero }
        var rect = layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: container)
        rect.origin.x += editor.textContainerOrigin.x
        rect.origin.y += editor.textContainerOrigin.y
        return rect
    }

    func waitForTarget(_ range: NSRange, in editor: NSTextView, context: String,
                       file: StaticString = #filePath, line: UInt = #line) throws {
        var visible = false
        spin(until: {
            visible = editor.window != nil && !store.editorSession.revealSelectionOnNextHost
                && editor.visibleRect.intersects(targetRect(range, in: editor))
            return visible
        })
        _ = try XCTUnwrap(visible ? true : nil,
            "\(context): pending=\(store.editorSession.revealSelectionOnNextHost), window=\(editor.window != nil), clip=\(String(describing: editor.enclosingScrollView?.contentView.bounds)), frame=\(editor.frame), visible=\(editor.visibleRect), target=\(targetRect(range, in: editor)), selection=\(editor.selectedRange())",
            file: file, line: line)
    }
    func capture(_ name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["MD2_INTERACTION_EVIDENCE_DIR"],
              let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }
    func close(retainMountedPreview: Bool = false) {
        let keepPreview = retainMountedPreview && descendants(WKWebView.self).contains { $0.window === window }
        if retainMountedPreview { print("MD2_READ_MOUNT cleanup=orderOut retainingRoot=\(keepPreview)") }
        window.orderOut(nil)
        if !exercisedPreviewTrack && !keepPreview { window.contentView = nil }
        // Keep the hosting view attached while outstanding WebKit callbacks
        // finish. The window retains it until the fixture releases the window.
        if keepPreview { Self.deliverWindowEvents() }
        spin()
        if retainMountedPreview { print("MD2_READ_MOUNT cleanup=runLoopDrained") }
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
    func spin(for duration: TimeInterval = 0.2) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    }
    func spin(until predicate: () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    }
}

enum NarrowFindClose {
    enum Failure: String { case sourceVisible, originalAttached, remainingFields }

    static func sameOwner(_ original: ObjectIdentifier, _ owners: [ObjectIdentifier?]) -> Bool {
        owners.allSatisfy { $0 == original }
    }

    static func removal(sourceVisible: Bool?, originalAttached: Bool, allQueries: Int) -> Failure? {
        if sourceVisible == true { return .sourceVisible }
        if originalAttached { return .originalAttached }
        return allQueries == 0 ? nil : .remainingFields
    }
}

/// Explicit opt-in for native input tests that need a key, active fixture.
@MainActor
final class ForegroundTestWindow {
    private let previousPolicy: NSApplication.ActivationPolicy
    private var requestedActivation = false

    init() throws {
        let app = NSApplication.shared
        let original = app.activationPolicy()
        previousPolicy = original
        do {
            let regular = app.setActivationPolicy(.regular) && app.activationPolicy() == .regular
            _ = try XCTUnwrap(regular ? true : nil, "Could not prepare the foreground fixture's activation policy")
        } catch {
            _ = app.setActivationPolicy(original)
            throw error
        }
        app.finishLaunching()
    }

    func prepare(_ window: NSWindow, target: NSView, timeout: TimeInterval = 5) throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        _ = try XCTUnwrap(target.window === window && window.canBecomeKey ? target : nil)
        window.orderFront(nil)
        if !requestedActivation {
            requestedActivation = InteractionTestWindow.prepareOrdinaryKeyWindow(
                deliverEvents: InteractionTestWindow.deliverWindowEvents,
                windowState: { (target.window === window, Self.isReady(window, target: target)) },
                activate: {
                    NSApp.activate(ignoringOtherApps: true)
                    window.makeKeyAndOrderFront(nil)
                })
        }
        repeat {
            InteractionTestWindow.deliverWindowEvents()
            guard window.isVisible, target.window === window else { break }
            if Self.isReady(window, target: target) { return }
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        } while ContinuousClock.now < deadline
        _ = try XCTUnwrap(nil as NSView?, "The foreground fixture lost its original window or native target")
    }

    static func isReady(_ window: NSWindow, target: NSView) -> Bool {
        NSApp.isActive && window.isVisible && window.isKeyWindow && NSApp.keyWindow === window
            && target.window === window && !target.isHiddenOrHasHiddenAncestor
    }

    func restore() {
        XCTAssertTrue(NSApp.setActivationPolicy(previousPolicy), "Could not restore the fixture activation policy")
    }
}

struct PreviewInteractionIdentity: Equatable {
    let window: ObjectIdentifier
    let web: ObjectIdentifier
    let coordinator: ObjectIdentifier
    let navigation: ObjectIdentifier
    let documentURL: URL
    let webURL: URL
    let active: Bool
    let textRevision: Int
    let sourceRevision: Int
}

struct PreviewMenuWindowState {
    enum Key: String { case original, none, other }
    let samePage: Bool
    let mounted: Bool
    let active: Bool
    let visible: Bool
    let hidden: Bool
    let loaded: Bool
    let key: Key
    var closed = false
    var otherDocument = false

    var trackingFailure: BoundPreviewMenu.Failure? {
        if closed { return .closed }
        if !samePage || !mounted { return .page }
        if !active || hidden { return .foreground }
        if !loaded { return .loading }
        return otherDocument ? .key : nil
    }

    var ready: Bool { trackingFailure == nil && visible && key == .original }
}

struct BoundPreviewMenu {
    enum Evaluation: String { case awaiting, noMatch, pending, completed, failed }
    enum Failure: String { case page, foreground, loading, key, closed, differentMenu, evaluation, unfinished, notRestored, deadline }
    private(set) var failure: Failure?
    private(set) var bound = false
    private(set) var completed = false

    mutating func fail(_ reason: Failure) {
        if failure == nil { failure = reason }
    }

    mutating func observe(_ window: PreviewMenuWindowState, evaluation: Evaluation) -> Bool {
        if let reason = window.trackingFailure { fail(reason) }
        switch evaluation {
        case .awaiting: break
        case .noMatch: fail(.differentMenu)
        case .failed: bound = true; fail(.evaluation)
        case .pending, .completed:
            bound = true
            completed = evaluation == .completed
        }
        return failure == nil && completed
    }

    mutating func end() {
        if !bound || !completed { fail(.unfinished) }
    }

    mutating func restore(_ window: PreviewMenuWindowState, expired: Bool) -> Bool {
        if let reason = window.trackingFailure { fail(reason) }
        if expired { fail(.notRestored) }
        return failure == nil && window.ready
    }
}

struct PreviewInteractionReply {
    let token: String
    let deadline: ContinuousClock.Instant
    private(set) var sample: (value: Any, frames: Int)?
    private(set) var framesObserved = 0
    private(set) var sawProgress = false

    mutating func receive(_ packet: [String: Any], mainFrame: Bool, now: ContinuousClock.Instant) {
        guard sample == nil, mainFrame, now < deadline, packet["token"] as? String == token,
              let frames = packet["frames"] as? Int, frames >= 0 else { return }
        framesObserved = max(framesObserved, frames)
        if let value = packet["value"] { sample = (value, frames) }
        else { sawProgress = true }
    }
}

/// Opt-in for the writing and same-point menu tests. One native page and one
/// DOM document are bound for the entire interaction, even across JS requests.
@MainActor
final class PreviewInteraction: NSObject, WKScriptMessageHandler {
    enum Stage: String { case mount, find, splitSettle, offset, readReady, readScroll, suppressed, iframeReject, mainPositive }
    private enum Issue: String, Error { case host, foreground, loading, document, javascript, reply, timeout }
    private static let message = "md2InteractionReply"
    private let pageToken = UUID().uuidString
    let web: WKWebView
    let window: NSWindow
    let coordinator: MarkdownPreviewView.Coordinator
    private let root: NSView
    private var identity: PreviewInteractionIdentity?
    private var mountingNavigation: WKNavigation?
    private var mountingPage: URL?
    private var reply: PreviewInteractionReply?

    private var currentIdentity: PreviewInteractionIdentity? {
        guard let window = web.window, let owner = web.navigationDelegate as? MarkdownPreviewView.Coordinator,
              let navigation = owner.documentLoader.currentNavigation, let page = owner.documentLoader.documentPageURL,
              let url = web.url else { return nil }
        return PreviewInteractionIdentity(window: ObjectIdentifier(window), web: ObjectIdentifier(web),
            coordinator: ObjectIdentifier(owner), navigation: ObjectIdentifier(navigation),
            documentURL: page, webURL: url, active: owner.resourceContextIsActive,
            textRevision: owner.textRevision, sourceRevision: owner.sourceLineRevision)
    }

    init(web: WKWebView, window: NSWindow, deadline: ContinuousClock.Instant,
         mount: (mode: EditorMode, sequence: Int, marker: String)? = nil) throws {
        self.web = web
        self.window = window
        root = try XCTUnwrap(window.contentView)
        coordinator = try XCTUnwrap(web.navigationDelegate as? MarkdownPreviewView.Coordinator,
                                     "preview fixture has no coordinator")
        super.init()
        // Initial attachment may precede loadPrepared. Once an identity is
        // available, do not replace it while waiting for the viewport.
        let nativeStart = ContinuousClock.now
        do {
            try waitForNative(.mount, until: deadline)
        } catch {
            if let mount {
                print("MD2_READ_MOUNT mode=\(mount.mode) sequence=\(mount.sequence) nativeReady=false "
                    + "nativeMs=\(Self.milliseconds(since: nativeStart)) bindSent=false")
            }
            throw error
        }
        if let mount {
            let marker = String(decoding: try JSONEncoder().encode(mount.marker), as: UTF8.self)
            let context = "mode=\(mount.mode) sequence=\(mount.sequence) nativeReady=true nativeMs=\(Self.milliseconds(since: nativeStart))"
            let result = try request(.mount, until: deadline, bind: true, early: true, mountContext: context, script: """
                const containsMarker = () => doc.querySelector('main')?.textContent.includes(\(marker)) === true;
                if (!sameDocument() || doc.readyState !== 'complete' || !containsMarker()) throw Error();
                if (!usableDocument()) {
                    window.webkit.messageHandlers.\(Self.message).postMessage({token, frames: 0});
                    await new Promise((resolve, reject) => {
                        const cancel = request => { if (request === token) fail(); };
                        let timer;
                        function stop() {
                            doc.removeEventListener('visibilitychange', check);
                            window.removeEventListener('resize', check);
                            window.removeEventListener('pagehide', fail);
                            clearTimeout(timer);
                            if (page.cancel === cancel) delete page.cancel;
                        }
                        function fail() { stop(); reject(Error()); }
                        function check() {
                            if (!sameDocument() || doc.readyState !== 'complete' || !containsMarker()) { fail(); return; }
                            if (usableDocument()) { stop(); resolve(); }
                        }
                        page.cancel = cancel;
                        doc.addEventListener('visibilitychange', check);
                        window.addEventListener('resize', check);
                        window.addEventListener('pagehide', fail);
                        timer = setTimeout(fail, milliseconds);
                    });
                }
                const value = containsMarker() ? true : null;
                """)
            guard result as? Bool == true else { throw Issue.document }
            return
        }
        let result = try request(.mount, until: deadline, bind: true, script: """
            return await observe(() => usableDocument() ? true : null);
            """)
        guard result as? Bool == true else { throw Issue.document }
    }

    static func afterWindowEvents<T>(_ deliver: () -> Void, sample: () -> T) -> T {
        deliver()
        return sample()
    }

    private func nativeIssue() -> Issue? {
        Self.afterWindowEvents(InteractionTestWindow.deliverWindowEvents, sample: sampleNative)
    }

    private func sampleNative() -> Issue? {
        guard web.window === window, window.contentView === root, web.isDescendant(of: root),
              web.navigationDelegate === coordinator,
              coordinator.resourceContextIsActive else { return .host }
        if let identity, currentIdentity != identity { return .host }
        guard ForegroundTestWindow.isReady(window, target: web) else { return .foreground }
        if identity == nil, let navigation = coordinator.documentLoader.currentNavigation,
           let page = coordinator.documentLoader.documentPageURL, mountingNavigation == nil {
            mountingNavigation = navigation
            mountingPage = page
        }
        if let mountingNavigation, coordinator.documentLoader.currentNavigation !== mountingNavigation
            || coordinator.documentLoader.documentPageURL != mountingPage { return .host }
        if identity == nil, let current = currentIdentity,
           URLComponents(url: current.webURL, resolvingAgainstBaseURL: false).map({ parts in
               var base = parts
               base.fragment = nil
               return base.url == current.documentURL
           }) == true {
            identity = current
        }
        guard identity != nil, coordinator.isLoaded, !web.isLoading,
              coordinator.viewportIsReady, !coordinator.hasContentInFlight else { return .loading }
        return nil
    }

    func requireReady(_ stage: Stage) throws {
        if let issue = nativeIssue() {
            print("MD2_PREVIEW phase=\(stage.rawValue) first=\(issue.rawValue)")
            throw issue
        }
    }

    /// Menu tracking owns its run loop. This sampler must not dequeue AppKit
    /// events or attempt to activate or raise any window from a tracking timer.
    func menuWindowState(closed: Bool) -> PreviewMenuWindowState {
        let key: PreviewMenuWindowState.Key
        let current = NSApp.keyWindow
        if current === window && window.isKeyWindow { key = .original }
        else { key = current == nil ? .none : .other }
        return PreviewMenuWindowState(samePage: identity != nil && currentIdentity == identity,
            mounted: web.window === window && window.contentView === root && web.isDescendant(of: root)
                && web.navigationDelegate === coordinator,
            active: NSApp.isActive, visible: window.isVisible, hidden: web.isHiddenOrHasHiddenAncestor,
            loaded: coordinator.isLoaded && !web.isLoading && coordinator.viewportIsReady && !coordinator.hasContentInFlight,
            key: key, closed: closed,
            otherDocument: key == .other && (current?.windowController?.document != nil || current?.representedURL != nil))
    }

    func waitForNative(_ stage: Stage, until deadline: ContinuousClock.Instant) throws {
        let attaching = identity == nil
        var last: Issue?
        repeat {
            last = nativeIssue()
            if last == nil, .now < deadline { return }
            if last == .host || (!attaching && last == .foreground) { break }
            Self.yield()
        } while .now < deadline
        let issue = last ?? .timeout
        print("MD2_PREVIEW phase=\(stage.rawValue) first=\(issue.rawValue)")
        throw issue
    }

    static func yield() {
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int64 {
        let elapsed = start.duration(to: .now).components
        return elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
    }

    static let scrollStability = """
        function stableScroll() {
            let previous, stableSince;
            return {
                reset() { previous = undefined; },
                sample(now, offset) {
                    if (!Number.isFinite(now) || !Number.isFinite(offset)) throw Error();
                    if (previous !== offset) { previous = offset; stableSince = now; }
                    return now - stableSince >= 350 ? offset : null;
                }
            };
        }
        """

    /// callAsyncJavaScript targets the main frame. The optional early message
    /// and the normal result carry the very same sample and request identifier.
    func request(_ stage: Stage, until deadline: ContinuousClock.Instant, bind: Bool = false,
                 early: Bool = false, allowsFrameLoad: Bool = false, mountContext: String? = nil,
                 script: String) throws -> Any {
        var sent = false
        var returned = false
        var sawProgress = false
        var sawValue = false
        var markerMatched = false
        var frames = 0
        defer {
            if let mountContext {
                let sameWindow = window.contentView === root && web.window === window
                let sameNavigation = identity != nil && identity?.navigation == currentIdentity?.navigation
                print("MD2_READ_MOUNT \(mountContext) bindSent=\(sent) progress=\(sawProgress) value=\(sawValue) "
                    + "returned=\(returned) marker=\(markerMatched) frames=\(frames) "
                    + "sameWindow=\(sameWindow) sameNavigation=\(sameNavigation)")
            }
        }
        try requireReady(stage)
        let start = ContinuousClock.now
        guard start < deadline, let identity else { throw Issue.timeout }
        let token = UUID().uuidString
        let messages = web.configuration.userContentController
        if early { messages.add(self, contentWorld: .page, name: Self.message) }
        reply = PreviewInteractionReply(token: token, deadline: deadline)
        var failed = false
        var completed = false
        defer {
            sawProgress = reply?.sawProgress == true
            sawValue = reply?.sample != nil
            frames = reply?.framesObserved ?? 0
            if early { messages.removeScriptMessageHandler(forName: Self.message, contentWorld: .page) }
            reply = nil
            if !completed {
                web.evaluateJavaScript("window.__md2InteractionPage?.cancel?.('\(token)')", completionHandler: nil)
            }
        }
        let remaining = start.duration(to: deadline).components
        let evaluate = mountContext == nil ? "const value = await (async () => { \(script) })();" : script
        sent = true
        web.callAsyncJavaScript("""
            const doc = document;
            if (window !== top || location.href !== url) throw Error();
            if (bind) window.__md2InteractionPage = {doc, pageToken};
            const page = window.__md2InteractionPage;
            const sameDocument = () => page?.doc === document && page.pageToken === pageToken
                && window.__md2InteractionPage === page && location.href === url;
            if (!sameDocument()) throw Error();
            const usableDocument = () => sameDocument() && doc.readyState === 'complete'
                && doc.visibilityState === 'visible' && innerWidth > 0 && innerHeight > 0;
            let frames = 0;
            async function observe(sample, scroll) {
                return await new Promise((resolve, reject) => {
                    let id, timer;
                    function stop() {
                        cancelAnimationFrame(id);
                        clearTimeout(timer);
                        if (scroll) removeEventListener('scroll', scroll);
                        delete page.cancel;
                    }
                    function fail() { stop(); reject(Error()); }
                    function frame(now) {
                        try {
                            if (!sameDocument() || (!bind && !usableDocument())) { fail(); return; }
                            frames++;
                            if (early && (frames === 1 || frames % 30 === 0))
                                window.webkit.messageHandlers.\(Self.message).postMessage({token, frames});
                            const result = sample(now);
                            if (result != null) { stop(); resolve(result); return; }
                            id = requestAnimationFrame(frame);
                        } catch (_) { fail(); }
                    }
                    page.cancel = request => { if (request === token) fail(); };
                    if (scroll) addEventListener('scroll', scroll, {passive: true});
                    timer = setTimeout(fail, milliseconds);
                    id = requestAnimationFrame(frame);
                });
            }
            if (!bind && !usableDocument()) throw Error();
            \(evaluate)
            if (!usableDocument() || value == null) throw Error();
            const packet = {token, value, frames};
            if (early) window.webkit.messageHandlers.\(Self.message).postMessage(packet);
            return packet;
            """, arguments: ["url": identity.webURL.absoluteString, "pageToken": pageToken, "token": token,
                             "bind": bind, "early": early,
                             "milliseconds": Double(remaining.seconds) * 1000 + Double(remaining.attoseconds) / 1e15],
            in: nil, in: .page) { [weak self] result in
                guard let self, self.reply?.token == token else { return }
                returned = true
                if case let .success(raw) = result, let packet = raw as? [String: Any] {
                    self.reply?.receive(packet, mainFrame: true, now: .now)
                } else {
                    failed = true
                }
            }
        var issue = Issue.timeout
        repeat {
            if let native = nativeIssue() {
                if native != .loading || !allowsFrameLoad { issue = native; break }
            }
            if failed { issue = .javascript; break }
            if let sample = reply?.sample, .now < deadline {
                completed = true
                if mountContext != nil { markerMatched = sample.value as? Bool == true }
                if sample.frames > 0 {
                    print("MD2_PREVIEW phase=\(stage.rawValue) frames=\(sample.frames)")
                }
                return sample.value
            }
            if returned { issue = .reply; break }
            Self.yield()
        } while .now < deadline
        print("MD2_PREVIEW phase=\(stage.rawValue) first=\(issue.rawValue) returned=\(returned) "
            + "frames=\(reply?.framesObserved ?? 0) ms=\(Self.milliseconds(since: start))")
        throw issue
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === web, message.world == .page, message.name == Self.message,
              let packet = message.body as? [String: Any] else { return }
        reply?.receive(packet, mainFrame: message.frameInfo.isMainFrame, now: .now)
    }
}

enum SupervisedPreviewMountActivation: String { case initial, waiting }

/// One activation allowance for the window's entire supervised mount.
@MainActor
final class SupervisedPreviewMount<Page: Equatable> {
    typealias Activation = SupervisedPreviewMountActivation

    struct WindowState {
        let page: Page?
        let owned: Bool
        let visible: Bool
        let ready: Bool
        let key: Bool
    }

    private let now: () -> ContinuousClock.Instant
    private var usedActivation = false
    private var began = false

    init(now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
    }

    func activateInitiallyIfNeeded(state: () -> WindowState, check: () throws -> Void,
                                   authorize: (Activation) throws -> Void, activate: (Activation) -> Void) throws {
        guard !began else { throw ClipboardFault.reentry }
        guard !state().key, !usedActivation else { return }
        usedActivation = true
        try authorize(.initial)
        try check()
        let current = state()
        guard current.owned, current.visible else { throw ClipboardFault.context }
        if !current.key { activate(.initial) }
    }

    func waitForKey(state: () -> WindowState, evaluate: (ContinuousClock.Instant) throws -> Bool,
                    check: () throws -> Void, authorize: (Activation) throws -> Void,
                    activate: (Activation) -> Void, advance: (ContinuousClock.Instant) -> Void) throws {
        guard !began else { throw ClipboardFault.reentry }
        began = true
        let deadline = now() + .seconds(5)
        var pinnedPage: Page?

        func withinBudget() throws {
            guard now() < deadline else { throw ClipboardFault.expired }
        }

        func verify() throws {
            try withinBudget()
            try check()
            try withinBudget()
        }

        func requireOriginal(_ current: WindowState) throws {
            guard current.owned, current.visible else { throw ClipboardFault.context }
            if let pinnedPage {
                guard current.page == pinnedPage else { throw ClipboardFault.context }
            } else {
                pinnedPage = current.page
            }
        }

        while true {
            try verify()
            let before = state()
            try requireOriginal(before)
            try withinBudget()
            let matches = try evaluate(deadline)
            try verify()
            let after = state()
            try requireOriginal(after)
            if matches, let page = before.page, after.page == page, after.ready {
                try withinBudget()
                if after.key { return }
                if !usedActivation {
                    usedActivation = true
                    try authorize(.waiting)
                    try verify()
                    let current = state()
                    try requireOriginal(current)
                    guard current.page == page, current.ready else { throw ClipboardFault.context }
                    try withinBudget()
                    if !current.key { activate(.waiting) }
                }
            }
            advance(deadline)
        }
    }
}
