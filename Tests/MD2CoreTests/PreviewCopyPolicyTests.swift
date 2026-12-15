import AppKit
import XCTest

@MainActor
final class PreviewCopyPolicyTests: XCTestCase {
    private let page = URL(string: "md2-doc://document/AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA/index.html")!
    private let archive = NSPasteboard.PasteboardType("com.apple.webarchive")

    private func part(_ type: NSPasteboard.PasteboardType, _ bytes: Data) -> ClipboardContents.Representation {
        .init(type: type, bytes: bytes)
    }

    private func policy(_ text: String = "synthetic", href: String? = nil, dedicated: Bool = true) -> PreviewCopyRepresentations {
        .init(text: text, href: href, page: page, styles: ["font-size": ["16px"]],
              rtf: dedicated ? Data("{\\rtf1\\ansi \(text)}".utf8) : nil)
    }

    private func webArchive(_ html: String, url: String? = nil, extras: [String: Any] = [:],
                            mainExtras: [String: Any] = [:]) throws -> Data {
        let main: [String: Any] = ["WebResourceData": Data(html.utf8), "WebResourceMIMEType": "text/html",
                                  "WebResourceURL": url ?? page.absoluteString, "WebResourceTextEncodingName": "UTF-8"]
        return try PropertyListSerialization.data(fromPropertyList: [
            "WebMainResource": main.merging(mainExtras) { _, value in value }
        ].merging(extras) { _, value in value }, format: .binary, options: 0)
    }

    func testOrderedMetadataAllowsOnlyTheSelectedPolicy() {
        let strict = policy(), p = policy(dedicated: false)
        let board: [NSPasteboard.PasteboardType] = PreviewCopyRepresentations.board166
        let item: [NSPasteboard.PasteboardType] = PreviewCopyRepresentations.row166
        XCTAssertTrue(strict.approves(board: board, rows: [item]))
        XCTAssertFalse(p.approves(board: board, rows: [item]))
        XCTAssertTrue(p.approves(board: [.html, .string], rows: [[.string, .html]]))
        XCTAssertFalse(p.approves(board: [], rows: [[.string]]))
        XCTAssertFalse(strict.approves(board: [.html, .string], rows: [[.string, .html]]))
        let reversedBoard: [NSPasteboard.PasteboardType] = Array(board.reversed())
        let reversedItem: [NSPasteboard.PasteboardType] = Array(item.reversed())
        let shortBoard: [NSPasteboard.PasteboardType] = Array(board.dropLast())
        let shortItem: [NSPasteboard.PasteboardType] = Array(item.dropLast())
        let extraItemType: [NSPasteboard.PasteboardType] = item + [board.last!]
        let duplicateBoardType: [NSPasteboard.PasteboardType] = board + [board[0]]
        let extraBoardType: [NSPasteboard.PasteboardType] = board + [.png]
        let cases: [([NSPasteboard.PasteboardType], [[NSPasteboard.PasteboardType]])] = [
            (reversedBoard, [item]), (board, [reversedItem]),
            (shortBoard, [item]), (board, [shortItem]),
            (board, [extraItemType]), (board, [item, [.string]]),
            (duplicateBoardType, [item]), (extraBoardType, [item])
        ]
        for (top, rows) in cases {
            XCTAssertFalse(strict.approves(board: top, rows: rows))
        }
    }

    func testCustomVectorsRejectEveryStrictPrefixAndSingleBitChange() {
        let c = NSPasteboard.PasteboardType("com.apple.WebKit.custom-pasteboard-data")
        let source = "md2-doc://document"
        let vectors = [
            Data([1, 0, 0, 0, 18, 0, 0, 0, 1]) + Data(source.utf8) + Data(repeating: 0, count: 16),
            Data([1, 0, 0, 0, 18, 0, 0, 0, 0]) + source.data(using: .utf16LittleEndian)! + Data(repeating: 0, count: 16)
        ]
        let expected = policy()
        for bytes in vectors {
            XCTAssertTrue(expected.matches(part(c, bytes)))
            for index in bytes.indices {
                XCTAssertFalse(expected.matches(part(c, Data(bytes.prefix(index)))))
                for bit in 0..<8 {
                    var mutated = bytes
                    mutated[index] ^= 1 << bit
                    XCTAssertFalse(expected.matches(part(c, mutated)))
                }
            }
            XCTAssertFalse(expected.matches(part(c, bytes + Data([0]))))
        }
    }

    func testSharedMarkupValidationAcrossBareLinkAndCode() throws {
        for sample in PreviewCopySample.allCases {
            let text = sample == .link ? "https://example.test/synthetic" : "synthetic"
            let href = sample == .link ? text : nil
            let inside = "<span style=\"font-size:16px\">\(text)</span>"
            let html = switch sample {
            case .bare: "<p>\(inside)</p>"
            case .link: "<a HREF=\"\(text)\">\(inside)</a>"
            case .code: "<code>\(inside)</code>"
            }
            let full = "<!DOCTYPE html><html><body dir=\"ltr\">\(html)</body></html>"
            do {
                let expected = policy(text, href: href, dedicated: false)
                XCTAssertTrue(expected.matches(part(.html, Data(html.utf8))))
                XCTAssertTrue(try expected.matches(part(archive, webArchive(full))))
                XCTAssertFalse(try expected.matches(part(archive, webArchive(full, url: page.absoluteString + "#wrong"))))
                XCTAssertFalse(try expected.matches(part(archive, webArchive(full, extras: ["WebSubresources": [Data()]]))))
                XCTAssertFalse(try expected.matches(part(archive, webArchive(full, extras: ["WebSubframeArchives": ""]))))
                XCTAssertFalse(try expected.matches(part(archive, webArchive(full, mainExtras: ["WebResourceResponse": Data()]))))
                XCTAssertFalse(try expected.matches(part(archive, webArchive(full.replacingOccurrences(of: "</span>", with: "</p>")))))
                XCTAssertFalse(expected.matches(part(.html, Data((html + " ").utf8))))
                XCTAssertFalse(expected.matches(part(.html, Data(html.replacingOccurrences(of: "</span>", with: "</div>").utf8))))
                XCTAssertFalse(expected.matches(part(.html, Data(html.replacingOccurrences(of: "font-size:16px", with: "background:url(x)").utf8))))
                XCTAssertFalse(expected.matches(part(.html, Data("<img src='x'>\(html)".utf8))))
                XCTAssertFalse(expected.matches(part(.html, Data("<span OnClick='x'>\(html)</span>".utf8))))
                if let href {
                    XCTAssertFalse(expected.matches(part(.html, Data(html.replacingOccurrences(of: "HREF=\"\(href)\"", with: "HREF='wrong'").utf8))))
                    XCTAssertFalse(expected.matches(part(.html, Data(html.replacingOccurrences(of: "HREF=", with: "href='wrong' HREF=").utf8))))
                } else {
                    XCTAssertFalse(expected.matches(part(.html, Data("<a href='x'>\(html)</a>".utf8))))
                }
            }
            let pinned = DedicatedContentPlan(sample: sample, page: page, theme: .light)
            let expected = strict(pinned)
            let h = String(decoding: pinned.h, as: UTF8.self), w = String(decoding: pinned.wMain, as: UTF8.self)
            let frame = ["WebResourceFrameName": ""]
            XCTAssertTrue(expected.matches(part(.html, pinned.h)))
            XCTAssertTrue(try expected.matches(part(archive, webArchive(w, mainExtras: frame))))
            XCTAssertFalse(try expected.matches(part(archive, webArchive(w))))
            XCTAssertFalse(try expected.matches(part(archive, webArchive(full, mainExtras: frame))))
            XCTAssertFalse(expected.matches(part(.html, Data(html.utf8))))
            XCTAssertFalse(try expected.matches(part(archive, webArchive(w, url: page.absoluteString + "#wrong", mainExtras: frame))))
            XCTAssertFalse(try expected.matches(part(archive, webArchive(w, extras: ["WebSubresources": [Data()]], mainExtras: frame))))
            XCTAssertFalse(try expected.matches(part(archive, webArchive(w, extras: ["WebSubframeArchives": ""], mainExtras: frame))))
            XCTAssertFalse(try expected.matches(part(archive, webArchive(w, mainExtras: frame.merging(["WebResourceResponse": "x"]) { a, _ in a }))))
            let tag = sample == .link ? "a" : "span"
            XCTAssertFalse(try expected.matches(part(archive, webArchive(w.replacingOccurrences(of: "</" + tag + ">", with: "</p>"), mainExtras: frame))))
            for invalid in [h + " ", h.replacingOccurrences(of: "</" + tag + ">", with: "</div>"),
                            h.replacingOccurrences(of: "font-size:", with: "background:url(x);font-size:"),
                            "<img src='x'>" + h, "<span OnClick='x'>" + h + "</span>"] {
                XCTAssertFalse(expected.matches(part(.html, Data(invalid.utf8))))
            }
            if let link = pinned.href {
                for invalid in ["href='wrong'", "href='wrong' href=\"" + link + "\""] {
                    let drift = h.replacingOccurrences(of: "href=\"" + link + "\"", with: invalid)
                    XCTAssertFalse(expected.matches(part(.html, Data(drift.utf8))))
                }
            } else {
                XCTAssertFalse(expected.matches(part(.html, Data(("<a href='x'>" + h + "</a>").utf8))))
            }
        }
    }

    private func strict(_ pinned: DedicatedContentPlan) -> PreviewCopyRepresentations {
        .init(text: pinned.text, href: pinned.href, page: page, styles: [:],
              rtf: Data("{\\rtf1\\ansi synthetic}".utf8), dedicatedContent: pinned)
    }

    func testCaptureRejectsUnknownMetadataOrLostOwnershipBeforeAnyData() throws {
        let expected = policy()
        var requests = 0
        var generation = 5
        let top = PreviewCopyRepresentations.board166, row = PreviewCopyRepresentations.row166
        func read(_ rows: [[NSPasteboard.PasteboardType]], drift: Bool = false, fault: ClipboardFault? = nil) throws {
            var checks = 0
            _ = try expected.capture(reference: nil, generation: { generation }, metadata: {
                if drift { generation += 1 }
                return (top, rows)
            }, types: { $0 }, data: { _, _ in
                requests += 1
                return nil
            }, check: {
                checks += 1
                if checks == 2, let fault { throw fault }
            })
        }
        XCTAssertThrowsError(try read([row, [.png]])) { XCTAssertEqual($0 as? ClipboardFault, .unapproved) }
        XCTAssertThrowsError(try read([row], drift: true)) { XCTAssertEqual($0 as? ClipboardFault, .changedDuringRead) }
        XCTAssertThrowsError(try read([row], fault: .witness)) { XCTAssertEqual($0 as? ClipboardFault, .witness) }
        XCTAssertThrowsError(try read([row], fault: .expired)) { XCTAssertEqual($0 as? ClipboardFault, .expired) }
        XCTAssertEqual(requests, 0)
    }

    func testOrdinaryFirstResultRefusesDedicatedShapeBeforeReadingBytes() {
        let ordinary = policy(dedicated: false)
        let top = PreviewCopyRepresentations.board166, row = PreviewCopyRepresentations.row166
        // A reviewed dedicated sample and its counts cannot authorize the ordinary path.
        XCTAssertEqual(top.count, 11)
        XCTAssertEqual(row.count, 6)
        XCTAssertGreaterThan(top.count, PreviewCopyRepresentations.types.count)
        XCTAssertTrue(PreviewCopyRepresentations.matchesFrozenMetadata(top, rows: [row]))
        XCTAssertFalse(PreviewCopyRepresentations.matchesFrozenMetadata(Array(top.reversed()), rows: [row]))
        XCTAssertFalse(PreviewCopyRepresentations.matchesFrozenMetadata(top, rows: [Array(row.reversed())]))
        XCTAssertFalse(PreviewCopyRepresentations.matchesFrozenMetadata(Array(top.dropLast()) + [.png], rows: [row]))
        XCTAssertFalse(PreviewCopyRepresentations.matchesFrozenMetadata(top, rows: [Array(row.dropLast()) + [.png]]))
        var requests = 0
        let refused = [
            (top, [row]),
            (Array(top.reversed()), [row]),
            (top, [Array(row.reversed())]),
            (Array(top.dropLast()) + [.png], [row]),
            (top, [Array(row.dropLast()) + [.png]]),
            (top, [row, row]),
            (top, [Array(row.dropLast())]),
            (top, [Array(row.dropLast()) + [row[0]]])
        ]
        for (board, rows) in refused {
            XCTAssertThrowsError(try ordinary.capture(reference: nil, generation: { 1 },
                metadata: { (board, rows) }, types: { $0 },
                data: { _, _ in requests += 1; return nil }, check: {})) {
                XCTAssertEqual($0 as? ClipboardFault, .unapproved)
            }
            XCTAssertEqual(requests, 0)
        }
    }

    func testCompleteSixRepresentationsFreezeTheFirstBytes() throws {
        let row = PreviewCopyRepresentations.row166
        let board = PreviewCopyRepresentations.board166
        for sample in PreviewCopySample.allCases {
            let pinned = DedicatedContentPlan(sample: sample, page: page, theme: .light)
            let text = pinned.text
            let expected = strict(pinned)
            let archiveBody = String(decoding: pinned.wMain, as: UTF8.self)
            let bytes = [try webArchive(archiveBody, mainExtras: ["WebResourceFrameName": ""]),
                         expected.rtf!, pinned.h, Data(text.utf8),
                         PreviewCopyRepresentations.customVectors[0], Data([0xff, 0xfe]) + text.data(using: .utf16LittleEndian)!]
            var data = Dictionary(uniqueKeysWithValues: zip(row, bytes))
            var reads: [NSPasteboard.PasteboardType] = []
            var generation = 7
            func capture(_ reference: ClipboardSample?) throws -> ClipboardSample {
                try expected.capture(reference: reference, generation: { generation },
                                     metadata: { (board, [row]) }, types: { $0 },
                                     data: { _, type in reads.append(type); return data[type] }, check: {})
            }
            let first = try capture(nil)
            XCTAssertEqual(reads, row)
            XCTAssertEqual(first.generation, 7)
            XCTAssertEqual(try capture(first), first)
            data[row[4]] = PreviewCopyRepresentations.customVectors[1]
            let alternative = try capture(nil)
            XCTAssertEqual(alternative.contents.items[0][4].bytes, PreviewCopyRepresentations.customVectors[1])
            reads.removeAll()
            XCTAssertThrowsError(try capture(first)) { XCTAssertEqual($0 as? ClipboardFault, .representationBytes) }
            XCTAssertEqual(reads, Array(row.prefix(5)))
            generation += 1
            reads.removeAll()
            XCTAssertThrowsError(try capture(first)) { XCTAssertEqual($0 as? ClipboardFault, .ownership) }
            XCTAssertTrue(reads.isEmpty)
        }
    }

    func testIntentRejectsMissingOrMixedDedicatedSignals() throws {
        let root = "/private/tmp/md2-p166-synthetic"
        let ordinary = "/private/tmp/ordinary"
        for mask in 0..<16 {
            let source = (mask & 1 == 0 ? ordinary : root) + "/run/source.swift"
            let bundle = (mask & 2 == 0 ? ordinary : root) + "/run/Tests.xctest"
            let phase = mask & 4 == 0 ? nil : "preview"
            let endpoint = mask & 8 == 0 ? nil : root + "/w/w"
            if mask == 0 || mask == 15 {
                let choice = try PreviewCopyAdmission.intent(source: source, bundle: bundle,
                                                               phase: phase, endpoint: endpoint, seed: nil)
                XCTAssertEqual(choice, mask == 0 ? .ordinary : .supervised(URL(fileURLWithPath: root, isDirectory: true)))
            } else {
                XCTAssertThrowsError(try PreviewCopyAdmission.intent(source: source, bundle: bundle,
                                                                      phase: phase, endpoint: endpoint, seed: nil))
            }
        }
        for endpoint in ["", "/private/tmp/elsewhere/w/w"] {
            XCTAssertThrowsError(try PreviewCopyAdmission.intent(source: root + "/run/source",
                bundle: root + "/run/bundle", phase: "preview", endpoint: endpoint, seed: nil))
        }
        XCTAssertThrowsError(try PreviewCopyAdmission.intent(source: root + "/run/source",
            bundle: root + "/run/bundle", phase: "preview", endpoint: root + "/w/w", seed: ""))
        XCTAssertThrowsError(try PreviewCopyAdmission(pin: .init(phase: "preview", bundle: "", previewSamples: [.bare],
                                                                 witnessPID: 2, witnessUID: getuid()),
                                                      root: URL(fileURLWithPath: root)).checkPeer(nil))
    }

    func testActualBuildPathsRejectMissingDedicatedStageWithoutBoard() throws {
        let source = #filePath
        let bundle = Bundle(for: PreviewCopyPolicyTests.self).bundleURL.path
        let expectsSupervision = [source, bundle].contains { value in
            value.split(separator: "/").contains { $0.hasPrefix("md2-p166-") }
        }
        if expectsSupervision {
            XCTAssertThrowsError(try PreviewCopyAdmission.intent(source: source, bundle: bundle,
                                                                 phase: nil, endpoint: nil, seed: nil))
            let path = try XCTUnwrap(PreviewCopyAdmission.canonical(source))
            let parts = (path as NSString).pathComponents
            let root = "/private/tmp/" + parts[3]
            XCTAssertEqual(PreviewCopyAdmission.canonical(bundle), PreviewCopyAdmission.physicalSpelling(bundle))
            XCTAssertEqual(try PreviewCopyAdmission.intent(source: source, bundle: bundle, phase: "narrow-copy",
                                                          endpoint: root + "/w/w", seed: nil),
                           .supervised(URL(fileURLWithPath: root, isDirectory: true)))
        } else {
            XCTAssertEqual(try PreviewCopyAdmission.intent(source: source, bundle: bundle,
                                                          phase: nil, endpoint: nil, seed: nil), .ordinary)
        }
    }
}
