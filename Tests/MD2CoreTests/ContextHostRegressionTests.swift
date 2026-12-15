import AppKit
import MD2Core
import SwiftUI
import WebKit
import XCTest
@testable import MD2App

final class ContextHostRegressionTests: XCTestCase {
    private enum Rejected: String, Error { case mount, page, javascript, selection, legacy, sheetOrder, html, drift }

    @MainActor func testDetachedPreviewContextMatchesSourceOwnedHostStyles() throws {
        let app = NSApplication.shared
        let activationPolicy = app.activationPolicy()
        defer { XCTAssertEqual(app.activationPolicy(), activationPolicy) }
        for sample in PreviewCopySample.allCases {
            for theme in DedicatedContentPlan.Theme.allCases {
                do { try check(sample, theme: theme) }
                catch {
                    print("MD2_CONTEXT_MODEL sample=\(sample.rawValue) theme=\(theme.rawValue) first=\((error as? Rejected)?.rawValue ?? "unexpected")")
                    throw ClipboardFault.context
                }
            }
        }
    }

    @MainActor private func check(_ sample: PreviewCopySample, theme: DedicatedContentPlan.Theme) throws {
        let reference = try OffscreenPreviewReference.measure()
        let renderer = MarkdownRenderer()
        let rendered = renderer.render(DedicatedContentPlan.markdown(sample), assetMode: .appScheme)
        let settings = TypographySettings(fontSize: 16)
        let preview = MarkdownPreviewView(html: rendered.html, bodyHTML: rendered.body, baseURL: nil,
                                          jumpHeadingID: .constant(nil), jumpFraction: .constant(nil), jumpAnchor: .constant(nil),
                                          findQuery: .constant(""), findNavigation: .constant(nil), focusToken: nil,
                                          typography: settings)
        let host = NSHostingView(rootView: preview)
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 650)
        host.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        func spin(_ fault: Rejected) throws {
            guard DispatchTime.now().uptimeNanoseconds < deadline, host.window == nil
            else { throw fault }
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        func find(_ view: NSView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            return view.subviews.lazy.compactMap(find).first
        }
        var view = find(host)
        while view == nil {
            host.layoutSubtreeIfNeeded()
            try spin(.mount)
            view = find(host)
        }
        guard let web = view, web.window == nil else { throw Rejected.mount }
        func script(_ source: String, _ arguments: [String: Any] = [:]) throws -> Any {
            var returned: Result<Any, Error>?
            web.callAsyncJavaScript(source, arguments: arguments, in: nil, in: .page) { returned = $0 }
            while returned == nil { try spin(.javascript) }
            guard case let .success(value)? = returned else { throw Rejected.javascript }
            return value
        }
        while web.isLoading || (web.navigationDelegate as? MarkdownPreviewView.Coordinator)?.isLoaded != true {
            try spin(.page)
        }
        guard let page = web.url, PreviewCopyRepresentations.isPreviewPage(page),
              let author = PreviewCopyDOM.authorCSS(rendered.html),
              let styles = PreviewCopyDOM.hostStyles(gutter: MarkdownPreviewView.lineNumberGutterScript(showsLineNumbers: false),
                                                       search: PreviewTextSearch.script)
        else { throw Rejected.page }
        // Production coordinator may apply typography after didFinish. The
        // readiness check matches the live fixture, without changing styles.
        while try script("return innerWidth === 420 && getComputedStyle(document.body).fontSize === '16px'") as? Bool != true {
            try spin(.page)
        }
        let plan = DedicatedContentPlan(sample: sample, page: page, theme: theme)
        let validation = OffscreenPreviewValidation(reference: reference, plan: plan)
        let selected = try script("""
            const target = document.querySelector(selector), range = document.createRange();
            range.selectNodeContents(target);
            const selection = document.getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
            window.__md2TestCopy = {document, target, range, url: document.URL,
                start: range.startContainer, end: range.endContainer,
                startOffset: range.startOffset, endOffset: range.endOffset,
                text: target.firstChild, parent: target.parentElement};
            return selection.toString() === expected;
            """, ["selector": sample.selector, "expected": plan.text])
        guard selected as? Bool == true else { throw Rejected.selection }
        let bridge = [PreviewBridgeStyleContract.tableResize, PreviewBridgeStyleContract.footnote]
        let args: [String: Any] = [
            "selector": sample.selector, "sample": sample.rawValue, "page": page.absoluteString,
            "expected": plan.text, "author": author, "keys": DedicatedContentPlan.fontKeys,
            "typography": settings.previewCSS, "asset": BundledWebAsset.katexCSS.url.absoluteString,
            "hostStyles": styles, "bridgeStyles": bridge
        ]
        func inspect(_ binding: String, _ changes: [String: Any] = [:]) throws -> PreviewCopyInspection {
            let input = args.merging(validation.arguments) { _, next in next }.merging(["binding": binding]) { _, next in next }
            let raw = try script(PreviewCopyDOM.probe, input.merging(changes) { _, next in next })
            return validation.inspect(raw, diagnose: changes["diagnose"] as? Bool == true,
                                      detailed: changes["diagnoseDetails"] as? Bool == true)
        }
        let label = "sample=\(sample.rawValue) theme=\(theme.rawValue)"
        let diagnostics = ["diagnose": true, "diagnoseDetails": true]
        let pin = try inspect("pin", diagnostics)
        guard let value = pin.proof else {
            print("MD2_621_DETACHED \(label) binding=pin \(pin.rejection ?? "phase=proofShape")")
            throw Rejected.html
        }
        guard let order = value["order"], ["gj", "jg"].contains(order) else {
            print("MD2_621_DETACHED \(label) binding=pin phase=sheetOrder")
            throw Rejected.html
        }
        guard value["theme"] == theme.rawValue else {
            print("MD2_621_DETACHED \(label) order=\(order) binding=pin phase=theme")
            throw Rejected.html
        }
        if let difference = pin.htmlDifference(expected: validation.expectedHTML) {
            print("MD2_621_DETACHED \(label) order=\(order) binding=pin \(difference)")
            throw Rejected.html
        }
        let check = try inspect("check", diagnostics)
        guard check.proof == value else {
            let reason = check.rejection ?? check.htmlDifference(expected: validation.expectedHTML) ?? "phase=proofDrift"
            print("MD2_621_DETACHED \(label) order=\(order) binding=check \(reason)")
            throw Rejected.html
        }
        if sample == .link {
            let observation = try script(StyleOrderSyntheticTests.geometryObservation,
                                         ["selector": sample.selector, "expected": plan.text]) as? [String: String]
            StyleOrderSyntheticTests.reportGeometry(observation ?? [:], host: "production",
                                                     label: "\(label) order=\(order)", web: web)
            XCTAssertEqual(observation?["stable"], "true", "\(label) read-only link observation")
            XCTAssertEqual(try inspect("check").proof, value, "\(label) binding after measurement")
        }
        for invalid: [String: Any] in [["bridgeStyles": []], ["bridgeStyles": bridge + bridge],
                 ["bridgeStyles": Array(bridge.reversed())], ["bridgeStyles": [bridge[0] + " ", bridge[1]]],
                 ["expected": "different"],
                 ["page": "md2-doc://document/BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB/index.html"]] {
            guard try inspect("audit", invalid).fields == nil else { throw Rejected.drift }
        }
        guard try script("""
            const owner = [...document.styleSheets].map(s => s.ownerNode)
                .find(node => node.textContent === frozen);
            if (!owner) return false;
            const next = owner.nextSibling;
            owner.remove();
            document.head.insertBefore(owner, next);
            return owner.isConnected;
            """, ["frozen": bridge[1]]) as? Bool == true,
            try inspect("check", ["diagnose": true]).fields == ["failure": "sheetIdentity"],
            try inspect("audit").proof == value
        else { throw Rejected.drift }
        print("MD2_621_DETACHED sample=\(sample.rawValue) theme=\(theme.rawValue) order=\(order) model=\(reference.rawValue) typography=true hBytes=true rejects=7")
    }
}
