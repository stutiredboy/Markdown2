import Foundation
import Testing
@testable import MD2Core

@Suite(.serialized)
struct MarkdownPasteResidualRegressionTests {
    @Test(arguments: [
        (#"{\rtf1 A\u13?B}"#, "A\nB"),
        (#"{\rtf1\uc0 A\u13 B}"#, "A\nB"),
        (#"{\rtf1 A\u13?\u10?B}"#, "A\nB"),
        (#"{\rtf1 A\'0dB}"#, "A\nB"),
        (#"{\rtf1 A\u13?\b \u10?B\b0}"#, "A\n**B**"),
        (#"{\rtf1\b A\u13?\b0 \u10?B}"#, "**A**\nB"),
        (#"{\rtf1{\b A\u13?}\u10?B}"#, "**A**\nB"),
        (#"{\rtf1 A\line B}"#, "A\nB"),
        (#"{\rtf1 A\par B}"#, "A\n\nB")
    ])
    func pC4RTFLineBoundariesSurviveLiteralEscaping(_ input: String, _ expected: String) throws {
        let output = try MarkdownPaste.convert(.markdown, payload: .init(plainText: "fallback sentinel", rtf: Data(input.utf8))).get()
        #expect(output.fallbackReason == nil)
        #expect(output.text == expected)
        let body = MarkdownRenderer().render(output.text).body
        #expect(RenderedPlainText.extract(from: body) == (input.contains("\\par") ? "A\n\nB" : "A\nB"))
        if expected.contains("**") { #expect(body.contains("<strong>")) }
    }

    @Test func richLiteralCallersKeepCRBoundariesWithoutChangingPlainSource() throws {
        #expect(PasteLiteral.escape("A\rB\r\nC") == "A\nB\nC")
        #expect(PasteLiteral.escape("A\rB\r\nC", table: true) == "A<br>B<br>C")
        for (html, expected) in [("<p>A\rB</p>", "A B"), ("<p>A&#13;B</p>", "A B"), ("<code>A\r\nB</code>", "`A B`"), ("<pre>A\rB\r\nC</pre>", "```\nA\nB\nC\n```")] {
            let output = try MarkdownPaste.convert(.markdown, payload: .init(html: Data(html.utf8))).get()
            #expect(output.fallbackReason == nil)
            #expect(output.text == expected)
        }
        let source = "A\rB\r\nC"
        for kind in [MarkdownPaste.Kind.plainText, .markdown] {
            let output = try MarkdownPaste.convert(kind, payload: .init(plainText: source)).get()
            #expect(Array(output.text.utf16) == Array(source.utf16))
        }
    }

    @Test func finalHTMLBytesAreInclusiveAfterOuterWhitespaceRemoval() {
        for controlled in [false, true] {
            for bytes in [2_097_151, 2_097_152, 2_097_153] {
                // '[' expands to the five ASCII bytes of &#91;, below raw-rich cap.
                let suffix = String(repeating: "x", count: bytes - 2_097_150)
                let html = Data(("<p>" + String(repeating: "[", count: 419_430) + suffix + "</p>").utf8)
                let payload = MarkdownPaste.Payload(plainText: "fallback sentinel", html: html)
                let start = ContinuousClock.now
                let budget = controlled ? PasteBudget(.init(), now: { start }) : PasteBudget(.init())
                let result = MarkdownPaste.convert(.markdown, payload: payload, budget: budget)
                let elapsed = start.duration(to: .now)
                let hit = budget.firstLimit
                let category: String
                switch result {
                case .success(let output):
                    category = output.fallbackReason == nil ? "success" : "fallback"
                    #expect(bytes <= budget.limits.outputBytes)
                    #expect(hit == nil)
                    #expect(output.fallbackReason == nil)
                    #expect(output.text.utf8.count == bytes)
                    let expected = String(repeating: "&#91;", count: 419_430) + suffix
                    #expect(output.text.utf8.elementsEqual(expected.utf8))
                case .failure(let failure):
                    category = String(describing: failure)
                    #expect(bytes == 2_097_153)
                    #expect(failure == .limit)
                    #expect(hit?.reason == .effectiveBytes)
                    #expect(hit?.actual == 2_097_153)
                    #expect(hit?.cap == 2_097_152)
                }
                let actual = hit?.actual.map { String($0) } ?? hit?.elapsed.map { String(describing: $0) } ?? "none"
                let cap = hit?.cap.map { String($0) } ?? (hit?.reason == .deadline ? "\(budget.limits.seconds)s" : "none")
                print("MD2_PASTE_BOUNDARY mode=\(controlled ? "bytes" : "real") target=\(bytes) inputBytes=\(html.count) "
                      + "elapsed=\(elapsed) result=\(category) firstLimit=\(hit?.reason.rawValue ?? "none") "
                      + "stage=\(hit?.stage ?? "none") actual=\(actual) cap=\(cap)")
            }
        }
    }

    @Test func pasteBudgetFirstLimit() async throws {
        let payload = MarkdownPaste.Payload(plainText: "fallback sentinel", html: Data("<p>[</p>".utf8))
        let start = ContinuousClock.now
        #expect(MarkdownPaste.Limits().seconds == 1)
        let publicOutput = try MarkdownPaste.convert(.markdown, payload: payload).get()
        #expect(publicOutput.text == "&#91;")
        #expect(publicOutput.fallbackReason == nil)

        for ms in [999, 1000, 1001] {
            var reads = 0
            let budget = PasteBudget(.init(), now: {
                reads += 1
                return reads == 1 ? start : start + .milliseconds(ms)
            })
            let result = MarkdownPaste.convert(.markdown, payload: payload, budget: budget)
            if ms < 1000 { #expect(result == .success(publicOutput)); #expect(budget.firstLimit == nil) }
            else {
                #expect(result == .failure(.limit))
                #expect(budget.firstLimit?.reason == .deadline)
                #expect(budget.firstLimit?.stage == "start")
                #expect(budget.firstLimit?.elapsed == .milliseconds(ms))
            }
        }

        typealias Limits = MarkdownPaste.Limits
        let caps: [(WritableKeyPath<Limits, Int>, Int, PasteBudget.Reason, Int)] = [
            (\.depth, 0, .depth, 1), (\.tokens, 2, .tokens, 3), (\.richBytes, 7, .rawHTML, 8),
            (\.plainBytes, 1, .plain, 17), (\.outputBytes, 4, .effectiveBytes, 5),
            (\.outputBytes, -1, .invalidBudget, -1), (\.tokens, .max, .overflow, 0),
            (\.richBytes, .max, .overflow, 0),
        ]
        for (key, cap, reason, actual) in caps {
            var limits = Limits()
            limits[keyPath: key] = cap
            let budget = PasteBudget(limits, now: { start })
            #expect(MarkdownPaste.convert(.markdown, payload: payload, budget: budget) == .failure(.limit))
            #expect(budget.firstLimit?.reason == reason)
            if reason != .overflow { #expect(budget.firstLimit?.actual == actual) }
            _ = budget.limit(.finalBytes, stage: "later")
            #expect(budget.firstLimit?.reason == reason)
        }

        var expired = Limits()
        expired.seconds = 0
        expired.depth = -1
        expired.tokens = -1
        expired.plainBytes = 0
        let deadline = PasteBudget(expired, now: { start })
        #expect(MarkdownPaste.convert(.markdown, payload: payload, budget: deadline) == .failure(.limit))
        #expect(deadline.firstLimit?.reason == .deadline)
        var reads = 0
        let later = PasteBudget(.init(), now: {
            reads += 1
            return reads < 3 ? start : start + .seconds(1)
        })
        #expect(MarkdownPaste.convert(.markdown, payload: payload, budget: later) == .failure(.limit))
        #expect(later.firstLimit?.reason == .deadline)
        #expect(later.firstLimit?.stage == "htmlParse")

        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let budget = PasteBudget(expired)
            #expect(MarkdownPaste.convert(.markdown, payload: payload, budget: budget) == .failure(.cancelled))
            #expect(budget.firstLimit == nil)
        }.value
    }

    @Test func htmlCollapsePreservesScalars() throws {
        let html = "<div><p>A \t\n\u{C}\r  B\u{B} C\u{A0}  D中文e\u{301}&nbsp;[x]</p><p><b>Y\t\r Z</b></p></div>"
        // Each adjacent paragraph contributes its own pair of boundary LFs.
        let expected = "A B\u{B} C\u{A0} D中文e\u{301}\u{A0}&#91;x&#93;\n\n\n\n**Y Z**"
        let output = try MarkdownPaste.convert(.markdown, payload: .init(plainText: "fallback", html: Data(html.utf8))).get()
        #expect(output.fallbackReason == nil)
        #expect(output.text.utf8.elementsEqual(expected.utf8))
    }

    @Test func nestedHTMLScratchWhitespaceDoesNotChangeTheFinalCap() throws {
        for cap in [5, 6, 7] {
            var limits = MarkdownPaste.Limits()
            limits.outputBytes = cap
            let result = MarkdownPaste.convert(.markdown, payload: .init(html: Data("<p>[x</p>".utf8)), limits: limits)
            if cap == 5 {
                #expect(result == .failure(.limit))
            } else {
                let output = try result.get()
                #expect(output.text == "&#91;x")
                #expect(output.fallbackReason == nil)
            }
        }
        for html in ["<p>A<br>B</p>", "<div><p>A<br>B</p></div>", " \n<!--one--> <span><p>A<br>B</p></span> <!--two--> "] {
            for byteLimit in [5, 6, 7] {
                var limits = MarkdownPaste.Limits(); limits.outputBytes = byteLimit
                let result = MarkdownPaste.convert(.markdown, payload: .init(html: Data(html.utf8)), limits: limits)
                if byteLimit < 6 { #expect(result == .failure(.limit)) }
                else {
                    let output = try result.get()
                    #expect(output.text == "A<br>B")
                    #expect(output.fallbackReason == nil)
                }
            }
        }
        // Trimmable edges must never excuse excessive interior whitespace.
        var limits = MarkdownPaste.Limits(); limits.outputBytes = 5
        #expect(MarkdownPaste.convert(.markdown, payload: .init(html: Data("<p>A</p><p>B</p>".utf8)), limits: limits) == .failure(.limit))
    }

    @Test func largePrefixWithManyNodesUsesIncrementalOutputAccounting() throws {
        let prefix = String(repeating: "a", count: 400_000)
        let html = "<p>" + prefix + "</p>" + String(repeating: "<span>x</span>", count: 6_000)
        var limits = MarkdownPaste.Limits(); limits.outputBytes = 406_002
        // Default one-second deadline and 20,000-token cap remain unchanged.
        let output = try MarkdownPaste.convert(.markdown, payload: .init(html: Data(html.utf8)), limits: limits).get()
        #expect(output.fallbackReason == nil)
        #expect(output.text == prefix + "\n\n" + String(repeating: "x", count: 6_000))
        #expect(output.text.utf8.count == limits.outputBytes)
    }

    @Test func supportedDepthFitsTheBackgroundThreadStack() throws {
        for (open, close, levels) in [("<span>", "</span>", 64), ("<div>", "</div>", 64), ("<blockquote>", "</blockquote>", 64), ("<b>", "</b>", 64), ("<ul><li>", "</li></ul>", 32)] {
            let html = String(repeating: open, count: levels) + "x" + String(repeating: close, count: levels)
            let output = try MarkdownPaste.convert(.markdown, payload: .init(html: Data(html.utf8))).get()
            #expect(output.fallbackReason == nil)
            #expect(output.text.contains("x"))
        }
    }
}
