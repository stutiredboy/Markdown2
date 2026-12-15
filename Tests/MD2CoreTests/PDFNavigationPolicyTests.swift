import Foundation
import Testing
import WebKit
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
