import AppKit
import XCTest

@MainActor
final class PreviewFactoryTests: XCTestCase {
    func testReferenceRequiresCompleteIndependentEnvironmentEvidence() {
        let exact: [String: Any] = ["initial": ["2", "2"], "reset": ["2", "2"], "resetWritten": true,
                                     "parentIsTwo": true, "twoFull": true, "twoAbsent": false, "autoAbsent": false]
        func profile(_ changes: [String: Any]) -> OffscreenPreviewReference? {
            OffscreenPreviewReference(evidence: exact.merging(changes) { _, next in next })
        }
        XCTAssertEqual(profile([:]), .two)
        XCTAssertEqual(profile(["twoFull": false, "twoAbsent": true]), .omittedTwo)
        let auto: [String: Any] = ["initial": ["auto", "auto"], "reset": ["auto", "auto"], "autoAbsent": true]
        XCTAssertEqual(profile(auto), .auto)
        for invalid: [String: Any] in [["initial": ["", ""]], ["reset": []], ["resetWritten": false],
                                      ["parentIsTwo": false], ["twoFull": false], ["twoAbsent": true],
                                      ["initial": ["auto", "2"]], ["initial": ["3", "2"]], ["initial": [" 2", "2"]]] {
            XCTAssertNil(profile(invalid))
        }
        for invalid: [String: Any] in [["twoFull": false, "twoAbsent": true], ["autoAbsent": false],
                                      ["reset": ["auto", "2"]], ["resetWritten": false], ["parentIsTwo": false]] {
            XCTAssertNil(profile(auto.merging(invalid) { _, next in next }))
        }
    }

    func testOffscreenAutoNeedsItsOwnModelAndTheExactTwoControl() throws {
        let archive = NSPasteboard.PasteboardType("com.apple.webarchive")
        for sample in PreviewCopySample.allCases {
            for theme in DedicatedContentPlan.Theme.allCases {
                let full = Self.independentHTML(sample, theme)
                let omitted = Self.independentOffscreenAutoHTML(sample, theme)
                let plan = DedicatedContentPlan(sample: sample, page: page, theme: theme)
                let auto = OffscreenPreviewValidation(reference: .auto, plan: plan)
                let two = OffscreenPreviewValidation(reference: .two, plan: plan)
                let legacy = OffscreenPreviewValidation(reference: .omittedTwo, plan: plan)
                let candidate = ["fixtureReference": "auto", "h": omitted, "fixtureControl": full,
                                 "theme": theme.rawValue, "order": "gj"]
                func check(_ validator: OffscreenPreviewValidation, _ changes: [String: String]) -> PreviewCopyInspection {
                    validator.inspect(candidate.merging(changes) { _, next in next }, diagnose: true, detailed: true)
                }
                XCTAssertTrue(check(auto, [:]).proof == ["h": omitted, "theme": theme.rawValue, "order": "gj"])
                XCTAssertTrue(check(two, [:]).proof == nil)
                XCTAssertTrue(check(legacy, [:]).proof == nil)
                XCTAssertTrue(check(.init(reference: .unproved, plan: plan), ["fixtureReference": "unproved"]).proof == nil)
                XCTAssertTrue(check(auto, ["fixtureReference": "two", "h": full]).proof == nil)
                XCTAssertTrue(check(auto, ["h": full]).proof == nil)
                XCTAssertTrue(check(auto, ["h": omitted + " "]).proof == nil)
                XCTAssertTrue(check(auto, ["h": full.replacingOccurrences(of: "widows: 2; ", with: "")]).proof == nil)
                XCTAssertTrue(check(auto, ["h": omitted.replacingOccurrences(of: "text-align: start; text-indent: 0px;",
                    with: "text-indent: 0px; text-align: start;")]).proof == nil)
                XCTAssertTrue(check(auto, ["fixtureControl": omitted]).proof == nil)
                XCTAssertTrue(check(auto, ["fixtureControl": full + " "]).proof == nil)
                if sample == .code {
                    XCTAssertTrue(check(auto, ["h": omitted.replacingOccurrences(of: "SF Mono, Menlo", with: "Menlo, SF Mono")]).proof == nil)
                    XCTAssertTrue(check(auto, ["h": omitted.replacingOccurrences(of: ", monospace", with: ", &quot;monospace&quot;")]).proof == nil)
                }
                for validator in [two, legacy] {
                    var twoCandidate = candidate
                    twoCandidate.removeValue(forKey: "fixtureControl")
                    twoCandidate["fixtureReference"] = validator.reference.rawValue
                    XCTAssertTrue(validator.inspect(twoCandidate, diagnose: true, detailed: true).proof == nil)
                    twoCandidate["h"] = full
                    XCTAssertNotNil(validator.inspect(twoCandidate, diagnose: true, detailed: true).proof)
                    XCTAssertTrue(auto.inspect(twoCandidate, diagnose: true, detailed: true).proof == nil)
                }
                let policy = PreviewCopyRepresentations(text: plan.text, href: plan.href, page: page, styles: [:],
                                                         rtf: Data([1]), dedicatedContent: plan)
                let wrapper = "<!DOCTYPE html><body dir=\"ltr\">"
                let fullMain = Data((wrapper + full + "</body>").utf8)
                let omittedMain = Data((wrapper + omitted + "</body>").utf8)
                XCTAssertNil(policy.dedicatedFailure(.init(type: .html, bytes: Data(full.utf8))))
                XCTAssertEqual(policy.dedicatedFailure(.init(type: .html, bytes: Data(omitted.utf8))), .htmlBytes)
                XCTAssertNil(policy.dedicatedFailure(.init(type: archive, bytes: try webArchive(fullMain))))
                XCTAssertEqual(policy.dedicatedFailure(.init(type: archive, bytes: try webArchive(omittedMain))), .archiveMain)
            }
        }
    }

    func testFragmentationDiagnosticsClassifyWithoutAcceptingUnknownDefaults() throws {
        let page = URL(string: "md2-doc://document/AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA/index.html")!
        let fixture = try StyleOrderSyntheticPage(.bare, .light, order: "gj", page: page)
        let result = try fixture.call(PreviewCopyDOM.fixtureSerialization + "\n" + """
            const values = ["", "  ", "auto", "normal", "2", " 2.0 ", "1e+3", "1e999", "private-example"];
            const scratch = document.createElement("span").style;
            const detail = fragmentationEvidence(["auto", "private-example"], scratch);
            return {
                shapes: values.map(fragmentValueShape).join(","),
                reportsBoth: String(detail.includes("orphans[computed=auto") && detail.includes("widows[computed=other")),
                supportAndInitial: String(detail.includes("initial=") && detail.includes("supports2=") &&
                    detail.includes("scratchSerialized=") && detail.includes("serialized=")),
                leaksInput: String(detail.includes("private-example")),
                rejected: String(fixtureMarkup('<span style="letter-spacing: normal; text-align: start; ' +
                    'white-space: normal; word-spacing: 0px;">fixed</span>',
                    {code: false, computed: ["auto", "other"], inline: ["", ""], independent: ["", ""]}) === null)
            };
            """, [:]) as? [String: String]
        XCTAssertEqual(result, [
            "shapes": "empty,blank,auto,normal,number:2,number:2.0:spaced,number:1e+3,other,other",
            "reportsBoth": "true", "supportAndInitial": "true", "leaksInput": "false", "rejected": "true"
        ])
    }

    func testOffscreenFixtureNormalizesOnlyProvenSerialization() throws {
        let page = URL(string: "md2-doc://document/AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA/index.html")!
        let fixture = try StyleOrderSyntheticPage(.bare, .light, order: "gj", page: page)
        for sample in PreviewCopySample.allCases {
            for theme in DedicatedContentPlan.Theme.allCases {
                let pinned = Self.independentHTML(sample, theme)
                let omitted = pinned.replacingOccurrences(of: "orphans: 2; ", with: "")
                    .replacingOccurrences(of: "widows: 2; ", with: "")
                let inputs: [String: Any] = ["pinned": pinned, "omitted": omitted, "code": sample == .code]
                let result = try fixture.call(PreviewCopyDOM.fixtureSerialization + "\n" + """
                    const current = {code, computed: ["2", "2"], inline: ["2", "2"], independent: ["2", "2"]};
                    const legacy = {...current, inline: ["", ""], independent: ["", ""]};
                    const matches = (h, witness) => fixtureMarkup(h, witness) === pinned;
                    const differentOrder = omitted.replace("text-align: start; text-indent: 0px;",
                                                           "text-indent: 0px; text-align: start;");
                    const equivalentFamily = pinned.replace("SF Mono, Menlo, Consolas, monospace",
                        "&quot;SF Mono&quot;, 'Menlo', Consolas, monospace");
                    const wrongFamily = pinned.replace("SF Mono, Menlo, Consolas, monospace",
                        "Menlo, SF Mono, Consolas, monospace");
                    const quotedGeneric = pinned.replace("Consolas, monospace", "Consolas, &quot;monospace&quot;");
                    const checks = {
                        original: matches(pinned, current),
                        provenOmission: matches(omitted, legacy),
                        unsupportedOmission: !matches(omitted, current),
                        partialSupport: !matches(omitted, {...legacy, independent: ["", "2"]}),
                        missingComputed: !matches(omitted, {...legacy, computed: []}),
                        wrongComputed: !matches(omitted, {...legacy, computed: ["3", "2"]}),
                        singleOmission: !matches(pinned.replace("orphans: 2; ", ""), {...legacy, inline: ["", "2"]}),
                        wrongInline: !matches(pinned.replace("widows: 2;", "widows: 3;"), {...current, inline: ["2", "3"]}),
                        wrongOrder: !matches(differentOrder, legacy),
                        quotedFamilyNames: !code || matches(equivalentFamily, current),
                        wrongFamilyOrder: !code || !matches(wrongFamily, current),
                        quotedGeneric: !code || !matches(quotedGeneric, current)
                    };
                    return Object.keys(checks).filter(key => !checks[key]);
                    """, inputs) as? [String]
                XCTAssertEqual(result, [], "sample=\(sample.rawValue) theme=\(theme.rawValue)")
                let plan = DedicatedContentPlan(sample: sample, page: page, theme: theme)
                let policy = PreviewCopyRepresentations(text: plan.text, href: plan.href, page: page, styles: [:],
                                                        rtf: Data([1]), dedicatedContent: plan)
                XCTAssertNil(policy.dedicatedFailure(.init(type: .html, bytes: Data(pinned.utf8))))
                XCTAssertEqual(policy.dedicatedFailure(.init(type: .html, bytes: Data(omitted.utf8))), .htmlBytes)
            }
        }
    }

    private let page = URL(string: "md2-doc://document/AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA/index.html")!

    func testProductionFactoryAndEntryFailClosedBeforeAcquire() throws {
        let alternate = URL(string: "md2-doc://document/BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB/index.html")!
        for sample in PreviewCopySample.allCases {
            let badReferences = sample == .link ? ["missingField", "wrongTarget", "truncatedField"] : []
            for bad in ["none", "peer", "release", "build", "context", "page", "sample", "style", "postContext",
                        "reference", "install", "reentry", "witness", "ack"] + badReferences {
                let pinned = DedicatedContentPlan(sample: sample, page: page, theme: .light)
                var count = 0, plans = 0, contexts = 0, acquired = 0, installs = 0
                func acquire() throws {
                    count += 1
                    if bad == "ack" { throw ClipboardFault.witness }
                    acquired += 1
                }
                @MainActor func enter() throws {
                    try NativeTestClipboard.enterPreview(prepare: {
                        try PreviewPolicyFactory.make(supervised: true, sample: sample, text: pinned.text,
                            href: pinned.href, page: page, styles: { [:] },
                            peer: { if bad == "peer" { throw ClipboardFault.witness } },
                            version: { (bad == "release" ? nil : "22625", bad == "build" ? nil : "22625.2.8.11.9") },
                            context: {
                                contexts += 1
                                return bad != "context" && !(bad == "postContext" && contexts > 1)
                            }, plan: {
                                plans += 1
                                if bad == "reentry" && plans > 2 { throw ClipboardFault.context }
                                return .init(sample: bad == "sample" ? (sample == .bare ? .code : .bare) : sample,
                                             page: bad == "page" ? alternate : page,
                                             theme: bad == "style" && plans > 1 ? .dark : .light)
                            }, reference: {
                                if bad == "reference" { return Data() }
                                guard sample == .link else { return Data([1]) }
                                let field = AutolinkRTFFixture.service(pinned.text)
                                switch bad {
                                case "missingField": return AutolinkRTFFixture.native(pinned.text)
                                case "wrongTarget": return AutolinkRTFFixture.service(pinned.text, href: "https://wrong.test/")
                                case "truncatedField": return Data(field.dropLast())
                                default: return field
                                }
                            }, install: { installs += 1; return bad != "install" }, reject: { _ in XCTFail() })
                    }, hasWitness: bad != "witness") { policy in
                        XCTAssertEqual(policy?.dedicatedContent, pinned)
                        XCTAssertEqual(policy?.rtf, sample == .link ? AutolinkRTFFixture.native(pinned.text) : Data([1]))
                        try acquire()
                    }
                }
                if bad == "none" {
                    try enter()
                    XCTAssertEqual(acquired, 1)
                } else {
                    XCTAssertThrowsError(try enter())
                    XCTAssertEqual(acquired, 0)
                }
                XCTAssertEqual(count, bad == "none" || bad == "ack" ? 1 : 0)
                if badReferences.contains(bad) { XCTAssertEqual(installs, 0) }
            }
        }
    }

    func testOrdinaryFactoryDoesNotCallSpecializedDependencies() throws {
        try NativeTestClipboard.enterPreview(prepare: {
            try PreviewPolicyFactory.make(supervised: false, sample: .link, text: "a", href: nil, page: page,
                styles: { ["font-size": ["16px"]] }, peer: {}, version: { XCTFail(); return (nil, nil) },
                context: { true }, plan: { XCTFail(); throw ClipboardFault.context },
                reference: { XCTFail(); return Data() }, install: { XCTFail(); return false }, reject: { _ in XCTFail() })
        }, hasWitness: false) { policy in
            let policy = try XCTUnwrap(policy)
            XCTAssertFalse(policy.isDedicated)
            XCTAssertNil(policy.dedicatedContent)
            XCTAssertNil(policy.dedicatedRejection)
            XCTAssertTrue(policy.approves(board: [.string, .html], rows: [[.string, .html]]))
        }
    }

    func testHostedAdmissionRequiresTheBoundLaunch() throws {
        let source = "/tmp/synthetic/Tests/MD2CoreTests/NarrowPreviewGUITests.swift"
        let bundle = URL(fileURLWithPath: "/tmp/synthetic/.build/Markdown2PackageTests.xctest")
        let method = PreviewCopySample.bare.method + "()"
        let ordinary = try PreviewCopyAdmission.prepare(source: source, bundle: bundle, sample: .bare,
                                                        method: method, environment: [:])
        XCTAssertNil(try PreviewHostedLaunch.open(admission: ordinary, sample: .bare, source: source,
                                                 bundle: bundle, environment: [:]))
        let marker = ["MD2_HOSTED_COPY_REQUIRED": "1", "MD2_HOSTED_COPY_LAUNCH": "/tmp/synthetic/launch"]
        let missing = ["GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "pull_request",
                       "GITHUB_REPOSITORY": "stutiredboy/Markdown2", "GITHUB_REF": "refs/pull/109/merge"]
        for rejected in [marker, missing] {
            XCTAssertThrowsError(try PreviewHostedLaunch.open(admission: ordinary, sample: .bare, source: source, bundle: bundle,
                                                              environment: rejected))
        }
        for sample in PreviewCopySample.allCases {
            let part = sample == .code ? "gui-copy-code" : "gui-copy-link"
            let samples = sample == .code ? "code" : "bare,link"
            let command = "swift test --disable-swift-testing --filter ^MD2CoreTests[.]NarrowPreviewGUITests/\(sample.method)$"
            let valid = missing.merging(marker) { _, marker in marker }.merging([
                "MD2_GUI_PART": part, "MD2_RUN_GUI_TESTS": "1", "MD2_EXPECT_PANDOC": "1",
                "MD2_RUNNER_ENVIRONMENT": "github-hosted"
            ]) { _, value in value }
            func accepts(_ env: [String: String] = valid, command: String = command,
                         samples: String = samples, supervised: Bool = false) -> Bool {
                PreviewHostedLaunch.acceptsSelection(sample: sample, environment: env, supervised: supervised,
                                                     command: command, samples: samples)
            }
            XCTAssertTrue(accepts())
            XCTAssertFalse(accepts(command: "swift test --disable-swift-testing"))
            XCTAssertFalse(accepts(samples: "bare,link,code"))
            XCTAssertFalse(accepts(samples: sample == .code ? "bare,link" : "code"))
            XCTAssertFalse(accepts(supervised: true))
            for (key, value) in [
                ("MD2_HOSTED_COPY_REQUIRED", nil), ("MD2_HOSTED_COPY_LAUNCH", nil),
                ("MD2_GUI_PART", sample == .code ? "gui-copy-link" : "gui-copy-code"),
                ("GITHUB_ACTIONS", "false"), ("MD2_RUNNER_ENVIRONMENT", "self-hosted"),
                (ClipboardWitnessChannel.environmentKey, "synthetic"),
                (PreviewCopyAdmission.phaseKey, "synthetic"), ("MD2_SYNTHETIC_PASTEBOARD_SEED", "synthetic")
            ] {
                var changed = valid
                changed[key] = value
                XCTAssertFalse(accepts(changed), key)
            }
        }
    }

    func testHostedReferenceBindsThreeSamplesInBothThemes() throws {
        for sample in PreviewCopySample.allCases {
            for theme in DedicatedContentPlan.Theme.allCases {
                let plan = DedicatedContentPlan(sample: sample, page: page, theme: theme)
                let fixture = HostedRTFFixture(sample: sample, theme: theme)
                XCTAssertEqual((fixture.paragraph as NSString).substring(with: fixture.selection), plan.text)
                XCTAssertEqual(fixture.selection.location, sample == .code ? "Verify the checksum ".utf16.count : 0)
                for css in [theme.paper, theme.ink, theme.codePaper, theme.accent, "color-scheme: \(theme.rawValue)"] {
                    XCTAssertTrue(fixture.html.contains(css))
                }
                XCTAssertTrue(fixture.html.contains("<body><main><p>"))
                XCTAssertFalse(fixture.html.contains(page.absoluteString))
                let full = hostedAttributedSample(fixture)
                let raw = try XCTUnwrap(full.attributedSubstring(from: fixture.selection)
                    .rtf(from: NSRange(location: 0, length: fixture.selection.length)))
                let expected = sample == .link
                    ? try XCTUnwrap(PreviewRTFReference.nativeAutolink(from: raw, link: plan.text)) : raw
                var imports = 0
                try NativeTestClipboard.enterPreview(prepare: {
                    try PreviewPolicyFactory.makeHosted(sample: sample, text: plan.text, href: plan.href, page: self.page,
                        check: {}, context: { true }, plan: { plan }, reference: { bound, check in
                            XCTAssertEqual(bound, plan)
                            return try PreviewRTFReference.hosted(fixture) { html in
                                try check()
                                XCTAssertEqual(html, fixture.html)
                                imports += 1
                                return full
                            }
                        }, install: { true })
                }, hasWitness: false) { produced in
                    let policy = try XCTUnwrap(produced)
                    XCTAssertEqual(imports, 2)
                    XCTAssertEqual(policy.rtf, expected)
                    XCTAssertTrue(policy.matches(.init(type: .rtf, bytes: expected)))
                    let other = hostedAttributedSample(fixture, size: 17)
                        .attributedSubstring(from: fixture.selection)
                    let different = try XCTUnwrap(other.rtf(from: NSRange(location: 0, length: other.length)))
                    if sample == .link {
                        XCTAssertTrue(policy.matches(.init(type: .rtf, bytes: raw)))
                        XCTAssertTrue(policy.matches(.init(type: .rtf, bytes: different)))
                        let wrongTarget = String(decoding: different, as: UTF8.self).replacingOccurrences(
                            of: "HYPERLINK \"\(plan.text)\"", with: "HYPERLINK \"https://wrong.test/\"")
                        for badRTF in [Data(wrongTarget.utf8), Data(raw.dropLast()),
                                       Data("{\\rtf1 {\\object \(plan.text)}}".utf8), raw + Data([10])] {
                            XCTAssertFalse(policy.matches(.init(type: .rtf, bytes: badRTF)))
                        }
                        let html = String(decoding: plan.h, as: UTF8.self)
                        let color = "color: var(--accent); "
                        let style = html.replacingOccurrences(of: color, with: "").replacingOccurrences(
                            of: ";\">", with: " ; color : \(theme.accent) \">")
                        XCTAssertTrue(policy.matches(.init(type: .html, bytes: Data(style.utf8))))
                        for invalid in [
                            html.replacingOccurrences(of: "href=\"\(plan.text)\"", with: "href=\"https://wrong.test/\""),
                            html.replacingOccurrences(of: color, with: color + color), String(html.dropLast()),
                            "<!DOCTYPE html><body dir=\"ltr\">" + html + "</body>"
                        ] {
                            XCTAssertFalse(policy.matches(.init(type: .html, bytes: Data(invalid.utf8))))
                        }
                        let alternateMain = Data(("<!DOCTYPE html><body dir=\"ltr\">" + style + "</body>").utf8)
                        let archiveType = PreviewCopyRepresentations.row166[0]
                        let validArchive = try webArchive(alternateMain)
                        XCTAssertTrue(policy.matches(.init(type: archiveType, bytes: validArchive)))
                        let withResource = try webArchive(alternateMain, extras: ["WebSubresources": ["synthetic"]])
                        XCTAssertFalse(policy.matches(.init(type: archiveType, bytes: withResource)))
                        let wrapped = "<span dir='ltr'><a href='\(plan.text)'><span>\(plan.text)</span></a></span>"
                        XCTAssertTrue(policy.matches(.init(type: .html, bytes: Data(wrapped.utf8))))
                        let wrappedArchive = try webArchive(Data(("<!DOCTYPE html>" + wrapped).utf8))
                        XCTAssertTrue(policy.matches(.init(type: archiveType, bytes: wrappedArchive)))
                        let badFragments = [
                            "<span style=\"color: var(--accent)\">\(plan.text)</span>",
                            "<a style=\"color: var(--accent)\">\(plan.text)</a>",
                            "<a href='\(plan.text)' hidden>\(plan.text)</a>",
                            "<a href='\(plan.text)' style='color: transparent'>\(plan.text)</a>",
                            "<a href='\(plan.text)' style='color: \(theme.ink); background-color: \(theme.ink)'>\(plan.text)</a>",
                            "<a href='\(plan.text)'>\(plan.text)</a><span></span>",
                            "<a href='\(plan.text)'><a href='\(plan.text)'>\(plan.text)</a></a>",
                            "<a href='/relative'>\(plan.text)</a>",
                            wrapped + "!", wrapped + "<!--tail-->"
                        ]
                        for invalid in badFragments {
                            XCTAssertFalse(policy.matches(.init(type: .html, bytes: Data(invalid.utf8))))
                        }
                    } else if sample == .code {
                        XCTAssertTrue(policy.matches(.init(type: .rtf, bytes: different)))
                        XCTAssertFalse(policy.matches(.init(type: .rtf, bytes: AutolinkRTFFixture.service(plan.text))))
                        XCTAssertFalse(policy.matches(.init(type: .rtf, bytes: Data("{\\rtf1 Prefix \(plan.text)}".utf8))))
                        let wrapped = "<span><code style=\"font-family: &quot;SF Mono&quot;, Menlo, Consolas, monospace; font-size: 14.4px;\">\(plan.text)</code></span>"
                        XCTAssertTrue(policy.matches(.init(type: .html, bytes: Data(wrapped.utf8))))
                        let wrappedArchive = try webArchive(Data(("<!DOCTYPE html><body dir='ltr'>" + wrapped + "</body>").utf8))
                        XCTAssertTrue(policy.matches(.init(type: PreviewCopyRepresentations.row166[0], bytes: wrappedArchive)))
                        for invalid in ["prefix" + wrapped, wrapped + "suffix",
                                        "<code style='font-size: 0px'>\(plan.text)</code>",
                                        "<code style='background-image: url(x)'>\(plan.text)</code>",
                                        "<a href='\(DedicatedContentPlan.link)'>\(plan.text)</a>"] {
                            XCTAssertFalse(policy.matches(.init(type: .html, bytes: Data(invalid.utf8))))
                        }
                    } else {
                        XCTAssertFalse(policy.matches(.init(type: .rtf, bytes: different)))
                    }
                    // WebKit constructs these as distinct CFMutableArrays.
                    for attachments: [String: Any] in [[:], ["WebSubresources": NSMutableArray()],
                        ["WebSubframeArchives": NSMutableArray()],
                        ["WebSubresources": NSMutableArray(), "WebSubframeArchives": NSMutableArray()]] {
                        let archive = try webArchive(plan.wMain, extras: attachments)
                        XCTAssertTrue(policy.matches(.init(type: PreviewCopyRepresentations.row166[0], bytes: archive)),
                                      "\(sample.rawValue) \(theme.rawValue) attachments=\(attachments.count)")
                    }
                }
            }
        }
    }

    func testHostedReferenceFailsBeforeTheBoardEntry() throws {
        let sample = PreviewCopySample.link
        let original = DedicatedContentPlan(sample: sample, page: page, theme: .light)
        for failedPhase in ["native", "context", "pin", "binding"] {
            var plans = 0
            var references = 0
            var listens = 0
            var boardEntries = 0
            XCTAssertThrowsError(try NativeTestClipboard.enterPreview(prepare: {
                try PreviewPolicyFactory.makeHosted(sample: sample, text: original.text, href: original.href, page: self.page,
                    check: { if failedPhase == "native" { throw ClipboardFault.context } },
                    context: { failedPhase != "context" }, plan: {
                        plans += 1
                        if failedPhase == "pin" || (failedPhase == "binding" && plans == 2) {
                            throw ClipboardFault.context
                        }
                        return original
                    }, reference: { _, _ in
                        references += 1
                        throw ClipboardFault.preparation
                    }, install: { listens += 1; return true })
            }, hasWitness: false) { _ in boardEntries += 1 }) {
                XCTAssertEqual($0 as? ClipboardFault, .context)
            }
            XCTAssertEqual([references, listens, boardEntries], [0, 0, 0], failedPhase)
            XCTAssertEqual(plans, failedPhase == "binding" ? 2 : failedPhase == "pin" ? 1 : 0)
        }
        var polls = 0
        try NarrowPreviewGUITests.waitForHostedCode(check: {}, measure: {
            polls += 1
            return polls == 2
        }, yield: {})
        XCTAssertEqual(polls, 2)
        for fault in [ClipboardFault.expired, .context] {
            var checks = 0
            polls = 0
            XCTAssertThrowsError(try NarrowPreviewGUITests.waitForHostedCode(check: {
                checks += 1
                if checks == 2 { throw fault }
            }, measure: { polls += 1; return false }, yield: {})) {
                XCTAssertEqual($0 as? ClipboardFault, fault)
            }
            XCTAssertEqual(polls, 1)
        }
        let fixture = HostedRTFFixture(sample: sample, theme: original.theme)
        let valid = hostedAttributedSample(fixture)
        let wrongLink = NSMutableAttributedString(attributedString: valid)
        wrongLink.addAttribute(.link, value: URL(string: "https://example.test/other")!, range: fixture.selection)
        let attachment = NSMutableAttributedString(attributedString: valid)
        attachment.addAttribute(.attachment, value: NSTextAttachment(), range: NSRange(location: 0, length: 1))
        for fault in ["missing", "href", "attachment", "bytes", "binding"] {
            var plan = original
            var imports = 0
            var boardEntries = 0
            XCTAssertThrowsError(try NativeTestClipboard.enterPreview(prepare: {
                try PreviewPolicyFactory.makeHosted(sample: sample, text: original.text, href: original.href, page: self.page,
                    check: {}, context: { true }, plan: { plan }, reference: { _, check in
                        try PreviewRTFReference.hosted(fixture) { _ in
                            try check()
                            imports += 1
                            switch fault {
                            case "missing": return nil
                            case "href": return wrongLink
                            case "attachment": return attachment
                            case "bytes" where imports == 2: return hostedAttributedSample(fixture, size: 17)
                            case "binding": plan = DedicatedContentPlan(sample: sample, page: self.page, theme: .dark)
                            default: break
                            }
                            try check()
                            return valid
                        }
                    }, install: { XCTFail("failed preparation installed the native listener"); return false })
            }, hasWitness: false) { _ in boardEntries += 1 })
            XCTAssertEqual(imports, fault == "bytes" ? 2 : 1, fault)
            XCTAssertEqual(boardEntries, 0, fault)
        }
    }

    private func hostedAttributedSample(_ fixture: HostedRTFFixture, size: CGFloat = 16) -> NSAttributedString {
        let full = NSMutableAttributedString(string: fixture.paragraph + "\n",
                                              attributes: [.font: NSFont.systemFont(ofSize: size)])
        if let href = fixture.href {
            full.addAttribute(.link, value: URL(string: href)!, range: fixture.selection)
        }
        return full
    }

    func testAutolinkServiceStructureAndSoleNativeBytes() throws {
        let link = DedicatedContentPlan.link
        let service = AutolinkRTFFixture.service(link)
        let native = AutolinkRTFFixture.native(link)
        XCTAssertTrue(PreviewRTFReference.matches(service, text: link, href: link))
        XCTAssertTrue(PreviewRTFReference.matches(native, text: link, href: nil))
        XCTAssertFalse(PreviewRTFReference.matches(native, text: link, href: link))
        XCTAssertEqual(PreviewRTFReference.nativeAutolink(from: service, link: link), native)
        let signed = AutolinkRTFFixture.service(link, style: #"\b0\i0\expndtw-2\kerning+0 "#)
        XCTAssertTrue(PreviewRTFReference.acceptsStructure(signed, text: link, href: link))
        let table = #"{\rtf1\ansi{\fonttbl\f0\fnil\fcharset0 Helvetica;}{\*\expandedcolortbl;\cssrgb\c0\c0\c0;}\deftab720 "#
        let flat = AutolinkRTFFixture.service(link, head: table, style: #"\f0\fsmilli16000 "#)
        XCTAssertTrue(PreviewRTFReference.acceptsStructure(flat, text: link, href: link))
        let raw: String = try XCTUnwrap(String(data: service, encoding: .ascii))
        let blocked: [String] = [#"{\v1}"#, #"{\v-1}"#, #"{\v+1}"#, #"{\bin1x}"#, #"{\bin-1}"#,
                       #"{\object1}"#, #"{\NeXTGraphic2}"#, #"{\*\unknown1}"#, #"{\annotation0}"#,
                       #"{\field{\*\fldinst{HYPERLINK "https://wrong.test/"}}{\fldrslt x}}"#]
        let prefix = String(raw.dropLast())
        let blockedData: [Data] = blocked.map { fragment in
            let sample: String = prefix + fragment + "}"
            return Data(sample.utf8)
        }
        let otherInvalid: [Data] = [
            Data(service.dropLast()), Data(service.dropFirst()), service + Data("!".utf8), native,
            AutolinkRTFFixture.service(link, href: "https://wrong.test/"),
            AutolinkRTFFixture.service(String(link.dropLast()), href: link),
            AutolinkRTFFixture.service(link, style: #"\b- "#),
            Data(raw.replacingOccurrences(of: "fldrslt", with: "bogus").utf8),
            Data(raw.replacingOccurrences(of: "HYPERLINK", with: "INCLUDETEXT").utf8),
            Data(raw.replacingOccurrences(of: #"\b "# + link, with: #"\b x"# + link).utf8)
        ]
        let invalid: [Data] = blockedData + otherInvalid
        for value in invalid {
            XCTAssertFalse(PreviewRTFReference.acceptsStructure(value, text: link, href: link))
            XCTAssertNil(PreviewRTFReference.nativeAutolink(from: value, link: link))
        }
    }

    func testAutolinkNativeBytesRejectAllNonNativeVectors() throws {
        let link = DedicatedContentPlan.link
        let page = self.page
        var total = 0
        for (head, style) in [(#"{\rtf1\ansi "#, #"\b "#), (#"{\rtf1\ansi\deff0 "#, #"\i0\b0 "#)] {
            let service = AutolinkRTFFixture.service(link, head: head, style: style)
            let native = AutolinkRTFFixture.native(link, head: head, style: style)
            let plan = DedicatedContentPlan(sample: .link, page: page, theme: .light)
            let policy = try PreviewPolicyFactory.make(supervised: true, sample: .link, text: link, href: link,
                page: page, styles: { [:] }, peer: {}, version: { ("22625", "22625.2.8.11.9") },
                context: { true }, plan: { plan }, reference: { service }, install: { true }, reject: { _ in XCTFail() })
            func verify(_ bytes: Data, native: Bool = false) {
                XCTAssertEqual(policy.matches(.init(type: .rtf, bytes: bytes)), native)
                total += 1
            }
            verify(service)
            verify(native, native: true)
            let literal = Data(link.utf8)
            let target = try XCTUnwrap(service.range(of: literal))
            let display = try XCTUnwrap(service.range(of: literal, in: target.upperBound..<service.endIndex))
            for original in [service, native] {
                for index in original.indices {
                    var changed = original
                    changed[index] ^= 1
                    verify(changed)
                    changed = original
                    changed.remove(at: index)
                    verify(changed)
                    changed = original
                    changed.insert(33, at: index)
                    verify(changed)
                }
                verify(original + Data("!".utf8))
                verify(Data([10]) + original + Data([10]))
                verify(original.dropLast() + Data(#"{\v1}}"#.utf8))
            }
            var both = service
            both[target.lowerBound] ^= 1
            both[display.lowerBound] ^= 1
            verify(both)
            let split = min(service.count, native.count) / 2
            verify(service.prefix(split) + native.suffix(from: split))
            verify(native.prefix(split) + service.suffix(from: split))
        }
        XCTAssertEqual(total, 2074)
    }

    func testEachDeclarationEachThemeRejectsMissingValueAndPriorityDrift() throws {
        let archive = NSPasteboard.PasteboardType("com.apple.webarchive")
        var directional = 0, declarations = 0, positive = 0, leadingColon = 0
        for sample in PreviewCopySample.allCases {
            for theme in DedicatedContentPlan.Theme.allCases {
                let plan = DedicatedContentPlan(sample: sample, page: page, theme: theme)
                let expected = PreviewCopyRepresentations(text: plan.text, href: plan.href, page: page, styles: [:],
                    rtf: Data([1]), dedicatedContent: plan)
                let h = Self.independentHTML(sample, theme)
                let wrapper = "<!DOCTYPE html><body dir=\"ltr\">"
                let w = wrapper + h + "</body>"
                @MainActor func approves(_ value: String, archived: Bool) throws -> Bool {
                    let raw = Data(value.utf8)
                    return try expected.matches(.init(type: archived ? archive : .html,
                                                      bytes: archived ? webArchive(raw) : raw))
                }
                XCTAssertTrue(try approves(h, archived: false))
                XCTAssertTrue(try approves(w, archived: true))
                positive += 2
                let clause = try XCTUnwrap(h.range(of: " style=\""))
                let tail = h[clause.upperBound...]
                let css = tail.prefix(while: { $0 != "\"" })
                let properties = css.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
                XCTAssertEqual(properties.count - 1, sample == .link ? 17 : 20)
                XCTAssertEqual(properties.last, "")
                for index in properties.indices.dropLast() {
                    let original = properties[index]
                    let property = original.trimmingCharacters(in: .whitespaces)
                    let split = try XCTUnwrap(property.firstIndex(of: ":"))
                    let key = property[...split]
                    for new in ["", key + " unknown", property.contains(" !important")
                                    ? property.replacingOccurrences(of: " !important", with: "")
                                    : property + " !important"] {
                        var modified = properties
                        if new.isEmpty {
                            modified.remove(at: index)
                            if index == 0 { modified[0] = modified[0].trimmingCharacters(in: .whitespaces) }
                        } else {
                            modified[index] = (original.hasPrefix(" ") ? " " : "") + new
                        }
                        var variation = h
                        variation.replaceSubrange(css.startIndex..<css.endIndex, with: modified.joined(separator: ";"))
                        XCTAssertNotEqual(variation, h)
                        XCTAssertFalse(try approves(variation, archived: false))
                        XCTAssertFalse(try approves(wrapper + variation + "</body>", archived: true))
                        declarations += 2
                    }
                }
                let negative = [
                    h + " ", " " + h, "<body>" + h + "</body>", "<head></head>" + h,
                    h + h, "<img>" + h, h.replacingOccurrences(of: plan.text, with: "different"),
                    h.replacingOccurrences(of: " style=", with: " dir=\"rtl\" style="),
                    h.replacingOccurrences(of: " style=", with: " id=\"x\" style="),
                    h.replacingOccurrences(of: " style=", with: " style=\"\" style="),
                    h.replacingOccurrences(of: ": ", with: ":  "),
                    h.replacingOccurrences(of: "\" style=", with: "\"  style=").replacingOccurrences(of: "<span style=", with: "<span  style="),
                    h.replacingOccurrences(of: "white-space: normal;", with: "white-space-collapse: collapse; text-wrap-mode: wrap;"),
                    h.replacingOccurrences(of: "font-size:", with: "width: 16px; font-size:"),
                    h.replacingOccurrences(of: "text-decoration: none;", with: "text-decoration: underline;"),
                    h.replacingOccurrences(of: "normal;", with: "normal; normal;"),
                    String(h.dropLast()), h.replacingOccurrences(of: "<", with: "<x"),
                    h.replacingOccurrences(of: "background-color:", with: "background-color: transparent; background-color:")
                ]
                for variation in negative {
                    XCTAssertNotEqual(variation, h)
                    XCTAssertFalse(try approves(variation, archived: false))
                    XCTAssertFalse(try approves(wrapper + variation + "</body>", archived: true))
                    directional += 2
                }
                let colon = h.replacingOccurrences(of: "font-size:", with: ":font-size:")
                XCTAssertFalse(try approves(colon, archived: false))
                XCTAssertFalse(try approves(wrapper + colon + "</body>", archived: true))
                leadingColon += 2
                for variant in [w.replacingOccurrences(of: "\"ltr\"", with: "\"rtl\""), h, wrapper + h, w + "\n"] {
                    XCTAssertFalse(try approves(variant, archived: true))
                    directional += 1
                }
                for attachment in [["WebSubresources": [Data()]], ["WebSubframeArchives": [Data()]]] {
                    let broken = try webArchive(Data(w.utf8), extras: attachment)
                    XCTAssertFalse(expected.matches(.init(type: archive, bytes: broken)))
                    directional += 1
                }
                let otherPage = "md2-doc://document/BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB/index.html"
                XCTAssertFalse(try expected.matches(.init(type: archive, bytes: webArchive(Data(w.utf8), url: otherPage))))
                directional += 1
                let placeholder = "WebFakeResource"
                var duplicate = try webArchive(Data(w.utf8), extras: [placeholder: []])
                let offset = try XCTUnwrap(duplicate.range(of: Data(placeholder.utf8)))
                duplicate.replaceSubrange(offset, with: Data("WebMainResource".utf8))
                XCTAssertFalse(expected.matches(.init(type: archive, bytes: duplicate)))
                directional += 1
            }
        }
        XCTAssertEqual(positive, 12)
        XCTAssertEqual(directional, 276)
        XCTAssertEqual(declarations, 684)
        XCTAssertEqual(leadingColon, 12)
        print("MD2_FACTORY_MATRIX positives=\(positive) directed=\(directional) declarations=\(declarations) leadingColon=\(leadingColon)")
    }

    func testSixRepresentationBytesAreFrozenForAllSixFixtures() throws {
        for sample in PreviewCopySample.allCases {
            for theme in DedicatedContentPlan.Theme.allCases {
                let plan = DedicatedContentPlan(sample: sample, page: page, theme: theme)
                let h = Self.independentHTML(sample, theme)
                let original = [try webArchive(Data(("<!DOCTYPE html><body dir=\"ltr\">" + h + "</body>").utf8)),
                    Data("{\\rtf1 synthetic}".utf8), Data(h.utf8), Data(plan.text.utf8),
                    PreviewCopyRepresentations.customVectors[0], Data([0xff, 0xfe]) + plan.text.data(using: .utf16LittleEndian)!]
                let row = PreviewCopyRepresentations.row166, board = PreviewCopyRepresentations.board166
                var outcomes: [DedicatedCaptureRejection] = []
                let policy = PreviewCopyRepresentations(text: plan.text, href: plan.href, page: page, styles: [:],
                    rtf: original[1], dedicatedContent: plan, dedicatedRejection: { outcomes.append($0) })
                var reads: [Int] = []
                @MainActor func capture(_ prior: ClipboardSample?, _ bytes: [Data], _ top: [PreviewCopyRepresentations.PasteType]) throws -> ClipboardSample {
                    try policy.capture(reference: prior, generation: { 17 }, metadata: { (top, [row]) },
                        types: { $0 }, data: { _, name in
                            let index = row.firstIndex(of: name)!
                            reads.append(index)
                            return bytes[index]
                        }, check: {})
                }
                let initial = try capture(nil, original, board)
                XCTAssertEqual(try capture(initial, original, board), initial)
                for index in original.indices {
                    reads.removeAll()
                    outcomes.removeAll()
                    var changed = original
                    changed[index].append(0)
                    XCTAssertThrowsError(try capture(initial, changed, board)) {
                        XCTAssertEqual($0 as? ClipboardFault, .representationBytes)
                    }
                    XCTAssertEqual(reads, Array(0...index))
                    XCTAssertEqual(outcomes.map(\.cause), [.representationDrift])
                }
                reads.removeAll()
                outcomes.removeAll()
                XCTAssertThrowsError(try capture(nil, original, Array(board.reversed())))
                XCTAssertTrue(reads.isEmpty)
                XCTAssertEqual(outcomes.map(\.cause), [.layout])
            }
        }
    }

    static func independentHTML(_ sample: PreviewCopySample, _ theme: DedicatedContentPlan.Theme) -> String {
        fixedHTML(sample, theme, fragmentationTwo: true)
    }

    static func independentOffscreenAutoHTML(_ sample: PreviewCopySample, _ theme: DedicatedContentPlan.Theme) -> String {
        fixedHTML(sample, theme, fragmentationTwo: false)
    }

    private static func fixedHTML(_ sample: PreviewCopySample, _ theme: DedicatedContentPlan.Theme,
                                  fragmentationTwo: Bool) -> String {
        let syntheticHash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let link = "https://example.test/" + syntheticHash
        let bodyFont = "-apple-system, BlinkMacSystemFont, sans-serif"
        let codeFont = "SF Mono, Menlo, Consolas, monospace"
        let dark = theme == .dark
        let ink = dark ? "rgb(243, 244, 246)" : "rgb(31, 35, 40)"
        let body = dark ? "rgb(24, 24, 27)" : "rgb(255, 255, 255)"
        let code = dark ? "rgb(39, 39, 42)" : "rgb(246, 248, 250)"
        let common = "font-style: normal; font-variant-caps: normal; font-weight: 400; letter-spacing: normal; "
            + (fragmentationTwo ? "orphans: 2; " : "")
            + "text-align: start; text-indent: 0px; text-transform: none; white-space: normal; "
            + (fragmentationTwo ? "widows: 2; " : "")
            + "word-spacing: 0px; -webkit-text-stroke-width: 0px;"
        if sample == .link {
            return "<a href=\"\(link)\" style=\"color: var(--accent); text-decoration: none; font-family: \(bodyFont); "
                + "font-size: 16px; \(common) background-color: \(body);\">\(link)</a>"
        }
        let font = sample == .code ? codeFont : bodyFont
        let size = sample == .code ? "14.4px" : "16px"
        let background = sample == .code ? code : body
        return "<span style=\"caret-color: \(ink); color: \(ink); font-family: \(font); font-size: \(size); "
            + "\(common) background-color: \(background); text-decoration: none; display: inline !important; float: none;\">"
            + "\(syntheticHash)</span>"
    }

    private func webArchive(_ bytes: Data, url: String? = nil, extras: [String: Any] = [:]) throws -> Data {
        var root = extras
        root["WebMainResource"] = ["WebResourceData": bytes, "WebResourceMIMEType": "text/html",
            "WebResourceURL": url ?? page.absoluteString, "WebResourceTextEncodingName": "UTF-8", "WebResourceFrameName": ""]
        return try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
    }
}

enum AutolinkRTFFixture {
    static func service(_ title: String, href: String? = nil,
                        head: String = #"{\rtf1\ansi "#, style: String = #"\b "#) -> Data {
        let open = #"{\field{\*\fldinst{HYPERLINK ""#
        let result = #""}}{\fldrslt "#
        return Data((head + open + (href ?? title) + result + style + title + "}}}").utf8)
    }

    static func native(_ title: String, head: String = #"{\rtf1\ansi "#, style: String = #"\b "#) -> Data {
        Data((head + style + title + "}").utf8)
    }
}
