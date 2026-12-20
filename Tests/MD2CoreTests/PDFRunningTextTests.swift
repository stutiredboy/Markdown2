import AppKit
import CoreText
import PDFKit
import XCTest
import MD2Core
@testable import MD2App

/// Layout tests plus GUI-gated verification that the profile's page numbers, header, and
/// footer are drawn into the PDF, on every page, without overlapping or clipping
/// content — including the `none` margin preset, where a minimum band is still
/// reserved. Running text is real text (Core Text glyphs), so PDFKit can extract
/// it for assertions.
///
/// `MD2_RUN_GUI_TESTS=1 swift test --filter PDFRunningTextTests`.
final class PDFRunningTextTests: XCTestCase {
    func testDateUsesTheRequestedLanguage() throws {
        let calendar = Calendar(identifier: .gregorian)
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 6, day: 24, hour: 12)))
        XCTAssertEqual(PDFExporter.formattedDate(date, language: .english), "Jun 24, 2026")
        XCTAssertEqual(PDFExporter.formattedDate(date, language: .zhHans), "2026年6月24日")
    }

    func testSystemDateUsesCurrentLocale() {
        let date = Date(timeIntervalSince1970: 1_782_302_400)
        let expected = date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: .current))
        XCTAssertEqual(PDFExporter.formattedDate(date, language: .system), expected)
    }

    func testSingleLongColumnUsesTheWholeBandAndTruncates() throws {
        let band = CGRect(x: 38, y: 40, width: 168, height: 17)
        let values = RunningTextContext(title: "", date: "", page: 2, pageCount: 12)
        let lines = RunningTextLayout.lines(
            RunningText(left: "{title}", center: String(repeating: "会议记录", count: 40), right: "{date}"),
            values: values, pageNumberZone: nil, font: .systemFont(ofSize: 9)
        )
        let frames = RunningTextLayout.frames(in: band, widths: lines.mapValues { $0.width })
        XCTAssertEqual(frames, [.center: band])
        let original = try XCTUnwrap(lines[.center])
        XCTAssertGreaterThan(original.width, band.width)
        let line = try XCTUnwrap(original.fitting(band.width))
        XCTAssertGreaterThan(CTLineGetGlyphCount(line), 1)
        XCTAssertLessThanOrEqual(CTLineGetTypographicBounds(line, nil, nil, nil), band.width)
    }

    func testTwoEdgesShareSpaceAndGiveUnusedWidthToLongText() throws {
        let band = CGRect(x: 36, y: 40, width: 312, height: 17)
        let cases: [(CGFloat, CGFloat, CGFloat)] = [(400, 400, 150), (400, 30, 270), (30, 400, 30)]
        for (left, right, expectedLeft) in cases {
            let frames = RunningTextLayout.frames(in: band, widths: [.left: left, .right: right])
            let leading = try XCTUnwrap(frames[.left])
            let trailing = try XCTUnwrap(frames[.right])
            XCTAssertEqual(leading.width, expectedLeft)
            XCTAssertEqual(trailing.width, 300 - leading.width)
            XCTAssertEqual(trailing.minX - leading.maxX, 12)
        }
        let lines = RunningTextLayout.lines(
            RunningText(left: "{title}"),
            values: RunningTextContext(title: String(repeating: "W", count: 100), date: "", page: 1, pageCount: 9),
            pageNumberZone: .right, font: .systemFont(ofSize: 9)
        )
        let frames = RunningTextLayout.frames(in: band, widths: lines.mapValues { $0.width })
        XCTAssertGreaterThan(try XCTUnwrap(frames[.left]).width, 250)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(frames[.right]).width, try XCTUnwrap(lines[.right]).width)
    }

    func testCenterStaysOnAxisWithOneEdgeAndUsesSpareSpace() throws {
        let band = CGRect(x: 36, y: 40, width: 312, height: 17)
        let cases: [(CGFloat, CGFloat)] = [(400, 22), (30, 22), (30, 400), (400, 400)]
        for edge in [PageZone.left, .right] {
            for (edgeText, centerText) in cases {
                let frames = RunningTextLayout.frames(in: band, widths: [edge: edgeText, .center: centerText])
                let side = try XCTUnwrap(frames[edge])
                let center = try XCTUnwrap(frames[.center])
                XCTAssertEqual(center.midX, band.midX, accuracy: 0.001)
                XCTAssertTrue(band.contains(center) && band.contains(side))
                XCTAssertEqual(edge == .left ? side.minX : side.maxX, edge == .left ? band.minX : band.maxX)
                XCTAssertEqual(edge == .left ? center.minX - side.maxX : side.minX - center.maxX, 12)
                if centerText == 22 {
                    XCTAssertGreaterThanOrEqual(center.width, 22)
                } else if edgeText == 30 {
                    XCTAssertGreaterThan(center.width, 150)
                    XCTAssertGreaterThanOrEqual(side.width, 30)
                }
            }
        }
    }

    func testShortFractionalWidthEdgeSurvivesLongCenter() throws {
        let band = CGRect(x: 36, y: 40, width: ExportProfile.minimumContentWidth, height: 17)
        let lines = RunningTextLayout.lines(
            RunningText(left: "ｱ", center: "会议记录表"),
            values: RunningTextContext(title: "", date: "", page: 1, pageCount: 1),
            pageNumberZone: nil, font: .systemFont(ofSize: 9)
        )
        let frames = RunningTextLayout.frames(in: band, widths: lines.mapValues { $0.width })
        let edge = try XCTUnwrap(lines[.left])
        let frame = try XCTUnwrap(frames[.left])
        XCTAssertGreaterThanOrEqual(frame.width, edge.width)
        XCTAssertNotNil(edge.fitting(frame.width))
    }

    func testMinimumWidthCenterAndEdgeReservePageNumbersWithoutOverlap() throws {
        let band = CGRect(x: 36, y: 40, width: ExportProfile.minimumContentWidth, height: 17)
        let ellipsis: CGFloat = 9
        let numberLimit = band.width - RunningTextLayout.gap - ellipsis
        for edge in [PageZone.left, .right] {
            for zone in [PageZone.center, edge] {
                for width: CGFloat in [22, 32, 80] {
                    let frames = RunningTextLayout.frames(
                        in: band, widths: [edge: 400, .center: 400],
                        pageNumber: (zone, width, ellipsis)
                    )
                    let side = try XCTUnwrap(frames[edge])
                    let center = try XCTUnwrap(frames[.center])
                    XCTAssertTrue(band.contains(center) && band.contains(side))
                    XCTAssertEqual(edge == .left ? center.minX - side.maxX : side.minX - center.maxX, 12)
                    XCTAssertGreaterThanOrEqual(min(side.width, center.width), ellipsis)
                    XCTAssertGreaterThanOrEqual(try XCTUnwrap(frames[zone]).width, min(width, numberLimit))
                    if zone == .center && width == 22 {
                        XCTAssertEqual(center.midX, band.midX, accuracy: 0.001)
                    }
                }
            }
        }
    }

    func testThreeLongColumnsAreSeparatedAndSymmetricEvenAtMinimumWidth() throws {
        for width in [ExportProfile.minimumContentWidth, 451.28] {
            let band = CGRect(x: 36, y: 40, width: width, height: 17)
            let frames = RunningTextLayout.frames(in: band, widths: [.left: 900, .center: 700, .right: 800])
            let left = try XCTUnwrap(frames[.left])
            let center = try XCTUnwrap(frames[.center])
            let right = try XCTUnwrap(frames[.right])
            XCTAssertEqual(left.minX, band.minX)
            XCTAssertEqual(center.midX, band.midX, accuracy: 0.001)
            XCTAssertEqual(right.maxX, band.maxX, accuracy: 0.001)
            XCTAssertEqual(center.minX - left.maxX, 12, accuracy: 0.001)
            XCTAssertEqual(right.minX - center.maxX, 12, accuracy: 0.001)
        }
    }

    @MainActor
    func testStoreExportsDateInCurrentAppLanguageWithoutRelaunch() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1")
        _ = NSApplication.shared
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "PDFRunningText-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let languageProvider = MD2AppDelegate.exportLanguageProvider(for: settings)
        let destination = dir.appendingPathComponent("date.pdf")
        let store = DocumentStore(
            pdfDestinationPicker: { _ in destination },
            exportProfileProvider: { ExportProfile(header: RunningText(left: "{date}")) },
            exportLanguageProvider: languageProvider
        )
        store.text = "Body"
        let locales: [(AppLanguage, Locale)] = [
            (.english, Locale(identifier: "en_US")), (.zhHans, Locale(identifier: "zh_Hans_CN")), (.system, .current)
        ]
        for (setting, locale) in locales {
            settings.language = setting
            // The system's date format can coincide with one of the explicit locales.
            XCTAssertEqual(languageProvider(), setting)
            let start = Date()
            await store.exportPDF()
            while store.isProducingDerivedArtifact && Date().timeIntervalSince(start) < 35 {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(store.isProducingDerivedArtifact)
            XCTAssertNil(store.alert)
            // PDFKit sometimes inserts spaces between CJK and Latin font runs.
            let text = try XCTUnwrap(PDFDocument(url: destination)?.string).filter { !$0.isWhitespace }
            let dates = [start, Date()].map {
                $0.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale))
            }
            XCTAssertTrue(dates.contains(where: { text.contains($0.filter { !$0.isWhitespace }) }), text)
            try FileManager.default.removeItem(at: destination)
        }
    }

    @MainActor
    func testExportCentersRunningNumbersBesideLongTitles() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1")
        _ = NSApplication.shared
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let profile = ExportProfile(
            pageSize: .letter, margins: .custom(top: 36, left: 40, bottom: 36, right: 80),
            showsPageNumbers: true, pageNumberAlignment: .center,
            header: RunningText(left: "{title}", center: "1 / 5"),
            footer: RunningText(right: "{title}")
        )
        let document = try export(
            markdown: "Body", profile: profile, title: String(repeating: "WideTitle", count: 30), into: dir
        )
        let page = try XCTUnwrap(document.page(at: 0))
        for number in ["1 / 5", "1 / 1"] {
            let bounds = try XCTUnwrap(document.findString(number, withOptions: []).first).bounds(for: page)
            XCTAssertLessThan(abs(bounds.midX - profile.printableRect.midX), 0.5, "\(number) \(bounds)")
        }
        XCTAssertEqual(try XCTUnwrap(page.string).filter { $0 == "…" }.count, 2)
    }

    @MainActor
    func testMinimumWidthFooterKeepsAutomaticNumberAtEveryAlignment() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1")
        _ = NSApplication.shared
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = (1...60).map { "Line \($0)" }.joined(separator: "\n\n")
        for zone in PageZone.allCases {
            let profile = ExportProfile(
                pageSize: .letter, margins: .custom(top: 325, left: 270, bottom: 325, right: 270),
                showsPageNumbers: true, pageNumberAlignment: zone,
                footer: RunningText(left: "{title}", center: "{title}", right: "{title}")
            )
            let document = try export(markdown: source, profile: profile, title: "Quarterly Report",
                                      into: dir, fileName: "\(zone).pdf")
            XCTAssertGreaterThanOrEqual(document.pageCount, 10)
            let text = try XCTUnwrap(document.page(at: 9)?.string)
            XCTAssertTrue(text.contains("10 / \(document.pageCount)"), "\(zone) \(text)")
            XCTAssertGreaterThanOrEqual(text.filter { $0 == "…" }.count, 2, "\(zone) \(text)")
        }
    }

    @MainActor
    func testLongRunningTextIsTruncatedInsideEachColumn() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1")
        _ = NSApplication.shared
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let profile = ExportProfile(
            margins: .preset(.normal),
            showsPageNumbers: true, pageNumberAlignment: .right,
            header: RunningText(left: "{title}", center: "{title}", right: "{title}"),
            footer: RunningText(right: "{title}")
        )
        let document = try export(
            markdown: "Body", profile: profile, title: String(repeating: "WideTitle", count: 30), into: dir
        )
        let page = try XCTUnwrap(document.page(at: 0))
        let text = try XCTUnwrap(page.string)
        XCTAssertEqual(text.filter { $0 == "…" }.count, 4, text)
        XCTAssertTrue(text.contains("1 / 1"), text)
        let bounds = try XCTUnwrap(page.selection(for: NSRange(location: 0, length: page.numberOfCharacters)))
            .bounds(for: page)
        XCTAssertGreaterThanOrEqual(bounds.minX, 71)
        XCTAssertLessThanOrEqual(bounds.maxX, page.bounds(for: .mediaBox).maxX - 71)
    }

    @MainActor
    func testExportDrawsPageNumbersHeaderAndFooterOnEveryPage() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
            "Set MD2_RUN_GUI_TESTS=1 to run this WebKit-backed export test."
        )
        _ = NSApplication.shared

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let profile = ExportProfile(
            pageSize: .a4,
            orientation: .portrait,
            margins: .preset(.normal),
            showsPageNumbers: true,
            pageNumberAlignment: .center,
            header: RunningText(center: "{title}"),
            footer: RunningText(left: "Confidential")
        )
        let document = try export(
            markdown: longDocument(),
            profile: profile,
            title: "QuarterlyReport",
            into: dir
        )

        let count = document.pageCount
        XCTAssertGreaterThan(count, 1, "expected a multi-page document")
        for index in 0..<count {
            let text = document.page(at: index)?.string ?? ""
            XCTAssertTrue(
                text.contains("\(index + 1) / \(count)"),
                "page \(index + 1) is missing its page number"
            )
            XCTAssertTrue(text.contains("QuarterlyReport"), "page \(index + 1) is missing the header title")
            XCTAssertTrue(text.contains("Confidential"), "page \(index + 1) is missing the footer text")
        }
    }

    @MainActor
    func testPageNumberAndFooterTextShareZoneWithoutHidingEachOther() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
            "Set MD2_RUN_GUI_TESTS=1 to run this WebKit-backed export test."
        )
        _ = NSApplication.shared

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Footer text and the page number both target the center zone: enabling page
        // numbers must not hide the configured footer text — both must appear.
        let profile = ExportProfile(
            pageSize: .a4,
            orientation: .portrait,
            margins: .preset(.normal),
            showsPageNumbers: true,
            pageNumberAlignment: .center,
            footer: RunningText(center: "{title}")
        )
        let document = try export(
            markdown: longDocument(),
            profile: profile,
            title: "ZoneShareTitle",
            into: dir
        )

        let count = document.pageCount
        for index in 0..<count {
            let text = document.page(at: index)?.string ?? ""
            XCTAssertTrue(text.contains("ZoneShareTitle"), "footer title hidden on page \(index + 1)")
            XCTAssertTrue(text.contains("\(index + 1) / \(count)"), "page number missing on page \(index + 1)")
        }
    }

    @MainActor
    func testNoneMarginWithRunningTextReservesBandAndDoesNotClip() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
            "Set MD2_RUN_GUI_TESTS=1 to run this WebKit-backed export test."
        )
        _ = NSApplication.shared

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let markdown = longDocument()

        // None margins, no running text: the content baseline page count.
        let plain = try export(
            markdown: markdown,
            profile: ExportProfile(margins: .preset(.none)),
            title: "Doc",
            into: dir,
            fileName: "plain.pdf"
        )

        // None margins, but with a header, footer, and page numbers: a band must be
        // reserved even though the margin is zero, so content shifts into at least
        // as many pages — never fewer (which would mean content was overdrawn).
        let withRunningText = try export(
            markdown: markdown,
            profile: ExportProfile(
                margins: .preset(.none),
                showsPageNumbers: true,
                pageNumberAlignment: .center,
                header: RunningText(center: "{title}")
            ),
            title: "Doc",
            into: dir,
            fileName: "running.pdf"
        )

        XCTAssertGreaterThanOrEqual(
            withRunningText.pageCount,
            plain.pageCount,
            "reserving a header/footer band must not reduce the page count"
        )

        // Running text is present, and content is not clipped: the first and last
        // paragraphs both still appear somewhere in the output.
        let allText = (0..<withRunningText.pageCount)
            .compactMap { withRunningText.page(at: $0)?.string }
            .joined(separator: "\n")
        XCTAssertTrue(allText.contains("1 / \(withRunningText.pageCount)"), "page number missing under none margins")
        XCTAssertTrue(allText.contains("Paragraph 0:"), "first paragraph clipped")
        XCTAssertTrue(allText.contains("Paragraph 119:"), "last paragraph clipped")
    }

    // MARK: - Helpers

    private func longDocument() -> String {
        var markdown = "# Heading\n\n"
        for i in 0..<120 {
            markdown += "Paragraph \(i): the quick brown fox jumps over the lazy dog.\n\n"
        }
        return markdown
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("md2-running-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private func export(
        markdown: String,
        profile: ExportProfile,
        title: String,
        into dir: URL,
        fileName: String = "out.pdf"
    ) throws -> PDFDocument {
        let rendered = MarkdownRenderer().render(markdown)
        let destination = dir.appendingPathComponent(fileName)
        let exporter = PDFExporter(destinationURL: destination, profile: profile)
        let done = expectation(description: "export \(fileName)")
        var outcome: Result<Void, Error>?
        exporter.export(
            html: rendered.html,
            outline: rendered.outline,
            baseURL: dir,
            documentTitle: title
        ) { result in
            outcome = result
            done.fulfill()
        }
        wait(for: [done], timeout: 35)

        try XCTUnwrap(outcome).get()
        return try XCTUnwrap(PDFDocument(url: destination))
    }
}
