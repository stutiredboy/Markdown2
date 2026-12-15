import AppKit
import Foundation
import MD2Core
import Testing
import WebKit
import XCTest
@testable import MD2App

@MainActor
struct PDFNavigationPolicyTests {
    @Test func selectorAndPolicyMatrix() throws {
        let policySelector = NSSelectorFromString("webView:decidePolicyForNavigationAction:decisionHandler:")
        #expect(PDFExporter.instancesRespond(to: policySelector))
        #expect(PDFExporter.instancesRespond(to: NSSelectorFromString("webView:didFinishNavigation:")))
        #expect(MarkdownPreviewView.Coordinator.instancesRespond(to: policySelector))
        let page = try #require(URL(string: "md2-document://document/current/index.html"))
        for (finished, main, request, current, expected) in [
            (false, true, page, page, WKNavigationActionPolicy.allow),
            (false, true, URL(string: page.absoluteString + "#heading"), page, .allow),
            (false, true, nil, page, .cancel),
            (false, true, page, nil, .cancel),
            (false, nil, page, page, .cancel),
            (false, false, page, page, .cancel),
            (false, true, URL(string: page.absoluteString + "?other=1"), page, .cancel),
            (false, true, URL(string: "md2-document://other/current/index.html"), page, .cancel),
            (false, true, URL(string: "md2-document://document/older/index.html"), page, .cancel),
            (false, true, URL(string: "md2-document://document/current/other.html"), page, .cancel),
            (false, true, URL(string: "https://document/current/index.html"), page, .cancel),
            (true, true, page, page, .cancel)
        ] {
            #expect(PDFExporter.navigationPolicy(hasFinished: finished, isMainFrame: main,
                                                  requestedURL: request, pageURL: current) == expected)
        }
    }
}

final class PDFNavigationPolicyGUITests: XCTestCase {
    @MainActor
    func testOptionalDelegateReceivesAllowAndCancelOnce() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
                          "Requires exclusive WebKit GUI lease")
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("policy.pdf")
        let exporter = PDFExporter(destinationURL: destination)
        defer { exporter.cancel() }
        let web = try XCTUnwrap(exporter.hostWindow.contentView as? WKWebView)
        XCTAssertTrue(web.navigationDelegate === exporter)
        let initial = expectation(description: "initial main-frame action")
        let changed = expectation(description: "same path with a different query")
        let proxy = PDFPolicyRecorder(delegate: exporter, expectations: [initial, changed])
        web.navigationDelegate = proxy
        defer { withExtendedLifetime(proxy) {} }

        let rendered = MarkdownRenderer().render("# Policy check", assetMode: .appScheme)
        exporter.export(html: rendered.html, outline: [], baseURL: nil) { _ in }
        wait(for: [initial], timeout: 10)
        let original = try XCTUnwrap(proxy.urls.first)
        var components = try XCTUnwrap(URLComponents(url: original, resolvingAgainstBaseURL: false))
        components.query = "other=1"
        web.load(URLRequest(url: try XCTUnwrap(components.url)))
        wait(for: [changed], timeout: 10)
        XCTAssertEqual(proxy.calls, [1, 1])
        XCTAssertEqual(proxy.policies, [.allow, .cancel])
        XCTAssertEqual(proxy.urls.last, components.url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }
}

@MainActor
private final class PDFPolicyRecorder: NSObject, WKNavigationDelegate {
    let delegate: any WKNavigationDelegate
    let expectations: [XCTestExpectation]
    var urls: [URL] = []
    var calls: [Int] = []
    var policies: [WKNavigationActionPolicy] = []

    init(delegate: any WKNavigationDelegate, expectations: [XCTestExpectation]) {
        self.delegate = delegate
        self.expectations = expectations
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let position = calls.count
        var handlers = 0
        let entered: Void? = delegate.webView?(webView, decidePolicyFor: action) { policy in
            handlers += 1
            self.policies.append(policy)
        }
        XCTAssertNotNil(entered)
        XCTAssertEqual(handlers, 1)
        XCTAssertEqual(action.targetFrame?.isMainFrame, true)
        if let url = action.request.url { urls.append(url) }
        calls.append(handlers)
        decisionHandler(.cancel)
        if position < expectations.count { expectations[position].fulfill() }
        else { XCTFail("Unexpected navigation policy callback") }
    }
}
