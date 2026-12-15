import AppKit
import CoreGraphics
import CoreText
import Foundation
import MD2Core
import WebKit

/// Renders a document's preview HTML into a paginated PDF using a dedicated
/// offscreen `WKWebView`, independent of whether the live preview is mounted (it
/// is absent in Edit-only mode) or where it is scrolled. The web view loads the
/// same HTML through the shared in-memory document loader, waits
/// for asynchronous engines (KaTeX/diagrams) to settle, probes safe page breaks,
/// captures each page-height band via `createPDF`, then composes the bands into
/// print-ready pages.
///
/// `createPDF` + `PDFPaginator` is used instead of `NSPrintOperation`: printing
/// an offscreen web view produced structurally invalid, multi-gigabyte output
/// (millions of empty pages, no page-tree root).
@MainActor
final class PDFExporter: NSObject, WKNavigationDelegate {
    enum ExportError: LocalizedError {
        case timedOut
        case renderFailed
        case writeFailed
        case imageFailed
        case sourceDestination

        var errorDescription: String? {
            switch self {
            case .timedOut:
                return "The document took too long to render."
            case .renderFailed:
                return "The document could not be rendered to PDF."
            case .writeFailed:
                return "The PDF could not be written."
            case .imageFailed:
                return "An image could not be loaded or verified before export. No PDF was written."
            case .sourceDestination:
                return "Choose a destination separate from the source document."
            }
        }
    }

    /// Maximum time to wait after `didFinish` for asynchronous diagram rendering
    /// (Mermaid) to settle when the page's settle signal never flips (e.g. a hung
    /// engine). Math and synchronous engines (flow/sequence) have already rendered
    /// by the load event, so only Mermaid is awaited. Capped well under
    /// `overallTimeout` so a single stuck diagram degrades to a capture of whatever
    /// rendered rather than failing the whole export.
    private static let diagramSettleTimeout: TimeInterval = 12
    /// How often to poll the page's `__md2DiagramsSettled` signal.
    private static let settlePollInterval: TimeInterval = 0.05
    /// A brief grace after the signal flips so the final diagram DOM mutation and
    /// layout flush before capture.
    private static let postSettleGrace: TimeInterval = 0.05
    /// Overall guard so a page that never finishes loading cannot hang export.
    private static let overallTimeout: TimeInterval = 30

    /// Output page geometry, resolved from the active export profile (default: A4
    /// portrait with narrow margins — the previous fixed behavior). Fixing the
    /// exporter's own print geometry — rather than the system paper size, whose
    /// default margins are large (~1.5") and waste the page under the preview's
    /// reading-oriented styles — keeps output consistent regardless of print locale.
    private let pageSize: CGSize
    private let margins: PDFPaginator.Margins

    /// Clearance kept below the last line on a page (roughly one print line).
    /// Page bands are capped at the printable height *minus* this cushion
    /// so a band never fills the page to the pixel; otherwise `createPDF` rounding
    /// at a maximal page could shave the bottom line's descenders.
    static let boundaryCushion: CGFloat = 14

    private let webView: WKWebView
    private let documentLoader = WebDocumentLoader()
    /// Hosts `webView` off-screen. A WKWebView with no window is treated as
    /// non-visible, so WebKit throttles it: the first load can stall and
    /// `createPDF` can capture nothing — which is why the first export of a new
    /// window produced no file while a retry (with WebKit warm) worked. A real
    /// window, parked far off-screen, makes WebKit lay it out and render.
    let hostWindow: NSWindow  // internal so @testable tests can verify the forced-light appearance
    private let destinationURL: URL
    private let canWriteDestination: () -> Bool
    /// The active export profile: page geometry plus any page-number/header/footer
    /// configuration. Geometry is consumed in `init`; running-text settings are
    /// consumed when composing pages.
    private let profile: ExportProfile
    /// Document headings (whose slug `id`s match the rendered heading elements),
    /// used to build the PDF outline. Empty when the document has no headings, in
    /// which case the PDF is written without an outline.
    private var outline: [Heading] = []
    /// Per-heading document-Y offset (CSS px from the top of the document), keyed by
    /// heading `id`, collected from the rendered page during the break-probe.
    private var headingOffsets: [String: CGFloat] = [:]
    private var completion: ((Result<Void, Error>) -> Void)?
    private var timeoutWorkItem: DispatchWorkItem?
    private var hasFinished = false
    private var remoteResourcePolicy: RemoteResourcePolicy = .blocked
    private var remoteImageBlockedLabel = "Remote image blocked"
    /// When the post-`didFinish` diagram-settle wait began, used to bound it.
    private var settleWaitStart: Date?
    /// Document title used to resolve the `{title}` running-text token. Set in
    /// `export`; empty when the profile draws no running text.
    private var documentTitle: String = ""

    /// The drawable area of a page, inside the margins.
    private var printableWidth: CGFloat { pageSize.width - margins.left - margins.right }
    /// The printable height available for *content*, after reserving header/footer
    /// bands inside the margins. Running text never overlaps content because the
    /// content area is inset past the reserved band.
    private var printableHeight: CGFloat { pageSize.height - contentTopInset - contentBottomInset }
    /// The maximum height of page *content*: the printable height minus the
    /// boundary cushion. Used for both the break-probe's "atomic block fits a
    /// page" threshold and the band height cap, so the two stay consistent.
    private var pageContentHeight: CGFloat { max(72, printableHeight - Self.boundaryCushion) }

    /// Reserved height for one line of running text (header or footer), sized to the
    /// running-text font with breathing room. Enforced even when the margin preset
    /// is `none`, so an enabled header/footer always has room and never overlaps
    /// content.
    private var runningTextBandHeight: CGFloat { ceil(profile.runningTextFontSize * 1.8) }
    private var headerActive: Bool { !profile.header.isEmpty }
    private var footerActive: Bool { profile.showsPageNumbers || !profile.footer.isEmpty }
    /// Distance from the page top to the top of the content area: the configured top
    /// margin plus a reserved header band when a header is drawn.
    private var contentTopInset: CGFloat { margins.top + (headerActive ? runningTextBandHeight : 0) }
    /// Distance from the page bottom to the bottom of the content area: the
    /// configured bottom margin plus a reserved footer band when a footer or page
    /// number is drawn.
    private var contentBottomInset: CGFloat { margins.bottom + (footerActive ? runningTextBandHeight : 0) }

    init(destinationURL: URL, profile: ExportProfile = .default, canWriteDestination: @escaping () -> Bool = { true }) {
        self.destinationURL = destinationURL
        self.profile = profile
        self.canWriteDestination = canWriteDestination

        // Page geometry comes from the export profile (default: A4 portrait with
        // narrow margins), not the system paper size, so output is consistent
        // regardless of the print locale.
        pageSize = profile.pageSizePoints
        let insets = profile.marginInsets
        margins = PDFPaginator.Margins(
            top: insets.top,
            left: insets.left,
            bottom: insets.bottom,
            right: insets.right
        )
        // Lay out at the printable width so text renders at its native size; the
        // height is nominal since each band is captured from the full content.
        let layoutWidth = max(72, pageSize.width - margins.left - margins.right)

        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        documentLoader.install(on: configuration)
        // The rendered HTML is styled for on-screen reading (wide content
        // padding, a large base font). Override those with print-density styles
        // so each page holds a normal amount of text and the page margins — not
        // the content padding — provide the whitespace.
        let printStyle = WKUserScript(
            source: Self.printStyleScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        configuration.userContentController.addUserScript(printStyle)

        let frame = NSRect(x: 0, y: 0, width: layoutWidth, height: pageSize.height)
        webView = WKWebView(frame: frame, configuration: configuration)

        hostWindow = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        // Force a light appearance so the offscreen render — and therefore the
        // exported/printed PDF — is deterministic dark-on-white regardless of the
        // host's Dark Mode setting. This also makes Mermaid render its light
        // `default` theme instead of its dark theme, whose light strokes would be
        // near-invisible on a white page.
        hostWindow.appearance = NSAppearance(named: .aqua)
        hostWindow.contentView = webView
        // Park the window far off every screen so it is never visible and never
        // steals key focus, while still counting as on-screen to WebKit.
        hostWindow.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))

        super.init()
        documentLoader.onFailure = { [weak self] error in self?.finish(.failure(error)) }
        webView.navigationDelegate = self
        hostWindow.orderFrontRegardless()
    }

    /// Loads `html` (resolving relative resources under `baseURL`) and, once it
    /// settles, writes a paginated PDF to the destination, reporting the outcome
    /// on the main actor exactly once. `outline` is the document's headings; when
    /// non-empty, a matching bookmark/outline tree is written into the PDF.
    func export(
        html: String,
        outline: [Heading],
        baseURL: URL?,
        remoteResourcePolicy: RemoteResourcePolicy = .blocked,
        documentTitle: String = "",
        remoteImageBlockedLabel: String = "Remote image blocked",
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard !hasFinished, self.completion == nil else { return }
        self.completion = completion
        self.remoteResourcePolicy = remoteResourcePolicy
        self.remoteImageBlockedLabel = remoteImageBlockedLabel
        self.outline = outline
        self.documentTitle = documentTitle

        // Arm the overall timeout first so a load that never finishes still fails.
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.finish(.failure(ExportError.timedOut))
            }
        }
        timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.overallTimeout, execute: timeout)

        documentLoader.load(html, baseURL: baseURL, remoteResourcePolicy: remoteResourcePolicy, in: webView)
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !hasFinished else { return }
        // Math and synchronous diagram engines (flow/sequence) have rendered by the
        // load event; only Mermaid renders asynchronously. Poll the page's
        // diagram-settled signal and capture exactly when it flips — not after a
        // blind fixed delay that was both slower for simple documents and unreliable
        // for complex ones (Mermaid came out blank when the delay elapsed first).
        settleWaitStart = Date()
        waitForDiagramsToSettle()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(Self.navigationPolicy(hasFinished: hasFinished,
            isMainFrame: navigationAction.targetFrame?.isMainFrame,
            requestedURL: navigationAction.request.url, pageURL: documentLoader.documentPageURL))
    }

    static func navigationPolicy(hasFinished: Bool, isMainFrame: Bool?, requestedURL: URL?,
                                 pageURL: URL?) -> WKNavigationActionPolicy {
        guard !hasFinished, isMainFrame == true, let url = requestedURL, let page = pageURL else {
            return .cancel
        }
        var candidate = URLComponents(url: url, resolvingAgainstBaseURL: false)
        candidate?.fragment = nil
        return candidate?.url == page ? .allow : .cancel
    }

    /// Polls the rendered page for the diagram-settled signal, then captures. A page
    /// with no diagrams never defines `__md2RenderDiagrams`, so the probe treats its
    /// absence as "nothing to await" and proceeds immediately. The wait is bounded
    /// by `diagramSettleTimeout` so a hung engine cannot stall the export.
    private func waitForDiagramsToSettle() {
        guard !hasFinished else { return }
        let probe = "(typeof window.__md2RenderDiagrams === 'undefined') || (window.__md2DiagramsSettled === true)"
        webView.evaluateJavaScript(probe) { [weak self] result, _ in
            Task { @MainActor in
                guard let self, !self.hasFinished else { return }
                let settled = (result as? Bool) ?? false
                let elapsed = Date().timeIntervalSince(self.settleWaitStart ?? Date())
                guard settled || elapsed >= Self.diagramSettleTimeout else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.settlePollInterval) {
                        Task { @MainActor in self.waitForDiagramsToSettle() }
                    }
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.postSettleGrace) {
                    Task { @MainActor in self.waitForImagesToSettle() }
                }
            }
        }
    }

    private func waitForImagesToSettle() {
        guard !hasFinished else { return }
        webView.evaluateJavaScript(ExportImageReadiness.script(policy: remoteResourcePolicy, blockedImageLabel: remoteImageBlockedLabel)) { [weak self] value, error in
            Task { @MainActor in
                guard let self, !self.hasFinished else { return }
                guard error == nil, let status = value as? [String: Bool], status["failed"] == false else {
                    self.finish(.failure(ExportError.imageFailed)); return
                }
                guard status["ready"] == true else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.settlePollInterval) {
                        Task { @MainActor in self.waitForImagesToSettle() }
                    }
                    return
                }
                // Allow image decode/layout changes to reach the pagination probe.
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.postSettleGrace) {
                    Task { @MainActor in self.producePDF() }
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        finish(.failure(error))
    }

    private func producePDF() {
        guard !hasFinished else { return }

        // Ask the rendered page where it is safe to split (gaps between line
        // boxes and blocks) so pagination never slices a line across two pages,
        // then capture and paginate. Probe with the cushioned content height so an
        // atomic block is "kept whole" only when a band can actually hold it.
        webView.evaluateJavaScript(Self.breakProbeScript(maxAtomicHeight: pageContentHeight)) { [weak self] result, _ in
            Task { @MainActor in
                guard let self else { return }
                let payload = result as? [String: Any]
                let contentHeight = CGFloat((payload?["height"] as? NSNumber)?.doubleValue ?? 0)
                let breaks = (payload?["breaks"] as? [NSNumber])?.map { CGFloat($0.doubleValue) } ?? []
                self.headingOffsets = Self.parseHeadingOffsets(payload?["headings"])
                self.capturePDF(breaks: breaks, contentHeight: contentHeight)
            }
        }
    }

    private func capturePDF(breaks: [CGFloat], contentHeight: CGFloat) {
        guard !hasFinished else { return }

        guard contentHeight > 0,
              pageContentHeight > 0,
              let bands = PDFPaginator.bands(
                sourceHeight: contentHeight,
                maxBand: pageContentHeight,
                cuts: breaks
              ) else {
            finish(.failure(ExportError.renderFailed))
            return
        }

        logPaginationDiagnostics(contentHeight: contentHeight, breaks: breaks, bands: bands)
        captureBands(bands, index: 0, pages: [])
    }

    private func captureBands(
        _ bands: [(top: CGFloat, height: CGFloat)],
        index: Int,
        pages: [Data]
    ) {
        guard !hasFinished else { return }
        guard index < bands.count else {
            // Resolve the heading outline (bookmarks) before composing, so it is
            // written together with the pages. A failure to build or write the
            // outline surfaces as an export failure rather than silently writing a
            // PDF without it.
            let outlineTree: [PDFPaginator.OutlineNode]
            if outline.isEmpty {
                outlineTree = []
            } else if let entries = PDFPaginator.outlineEntries(
                for: outline,
                headingOffsets: headingOffsets,
                bands: bands
            ) {
                outlineTree = PDFPaginator.outlineTree(from: entries)
            } else {
                finish(.failure(ExportError.writeFailed))
                return
            }
            guard let paginated = composePDF(from: pages, outline: outlineTree) else {
                finish(.failure(ExportError.renderFailed))
                return
            }
            // `CGPDFContextSetOutline` reports no errors, so read the outline back.
            guard outlineTree.isEmpty || Self.containsOutline(paginated) else {
                finish(.failure(ExportError.writeFailed))
                return
            }
            guard canWriteDestination() else {
                finish(.failure(ExportError.sourceDestination))
                return
            }
            do {
                try paginated.write(to: destinationURL, options: .atomic)
                finish(.success(()))
            } catch {
                finish(.failure(ExportError.writeFailed))
            }
            return
        }

        let band = bands[index]
        let configuration = WKPDFConfiguration()
        configuration.rect = CGRect(
            x: 0,
            y: band.top,
            width: webView.bounds.width,
            height: band.height
        )

        webView.createPDF(configuration: configuration) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case let .success(data):
                    self.captureBands(bands, index: index + 1, pages: pages + [data])
                case let .failure(error):
                    self.finish(.failure(error))
                }
            }
        }
    }

    /// Draws each captured band onto a fixed-size page and, when `outline` is
    /// non-empty, writes it as the PDF's bookmark tree.
    ///
    /// The outline goes through `CGPDFContextSetOutline` rather than PDFKit: on
    /// macOS 27, a `PDFDocument` loaded from existing data ignores any change to
    /// `outlineRoot` when it is saved (`dataRepresentation()` and `write(to:)`
    /// alike), so reloading the composed PDF to attach a `PDFOutline` wrote a file
    /// without bookmarks.
    private func composePDF(from pages: [Data], outline: [PDFPaginator.OutlineNode]) -> Data? {
        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data: output as CFMutableData) else { return nil }
        var mediaBox = CGRect(origin: .zero, size: pageSize)
        guard let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else { return nil }

        guard printableWidth > 0, printableHeight > 0 else { return nil }
        let box = CGSize(width: printableWidth, height: printableHeight)

        for (pageIndex, data) in pages.enumerated() {
            guard let provider = CGDataProvider(data: data as CFData),
                  let document = CGPDFDocument(provider),
                  let page = document.page(at: 1) else {
                return nil
            }

            let sourceRect = page.getBoxRect(.mediaBox)
            guard sourceRect.width > 0, sourceRect.height > 0 else { return nil }
            // Fit the captured band to the printable box: scale 1 for a normal band
            // (its width already equals the printable width and, with the cushion,
            // its height is below the printable height); only a single atomic block
            // taller than a page scales down to fit height. No clamp slices content.
            let scale = PDFPaginator.fitScale(source: sourceRect.size, into: box)
            let drawnWidth = sourceRect.width * scale
            let drawnHeight = sourceRect.height * scale
            // Top-align inside the content area (CG origin is bottom-left). The
            // content area is inset past any reserved header/footer band, so the
            // running text drawn below never overlaps content.
            let originX = margins.left
            let originY = contentBottomInset + printableHeight - drawnHeight

            context.beginPDFPage(nil)
            context.saveGState()
            context.clip(to: CGRect(x: originX, y: originY, width: drawnWidth, height: drawnHeight))
            context.translateBy(x: originX, y: originY)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -sourceRect.minX, y: -sourceRect.minY)
            context.drawPDFPage(page)
            context.restoreGState()

            drawRunningText(in: context, pageNumber: pageIndex + 1, pageCount: pages.count)

            context.endPDFPage()
        }

        if !outline.isEmpty {
            // A heading sits `offsetInPage` below the top of the content area, which
            // begins at `pageSize.height - contentTopInset` (the top margin plus any
            // reserved header band).
            CGPDFContextSetOutline(context, PDFPaginator.outlineDictionary(
                for: outline,
                pageCount: pages.count,
                pageHeight: pageSize.height,
                contentTop: pageSize.height - contentTopInset,
                left: margins.left
            ))
        }

        context.closePDF()
        return output as Data
    }

    /// Whether the PDF in `data` has an outline, as read by CoreGraphics.
    private static func containsOutline(_ data: Data) -> Bool {
        guard let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider) else { return false }
        return document.outline != nil
    }

    /// Locale-aware date for the `{date}` running-text token.
    private static let runningTextDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    /// Draws the configured running header/footer (and page number) into the page
    /// margins for one page, inside the reserved band so content is never
    /// overlapped. Each zone resolves `{title}/{date}/{page}/{pageCount}` tokens;
    /// when page numbers are enabled, the page number fills its chosen footer zone.
    private func drawRunningText(in context: CGContext, pageNumber: Int, pageCount: Int) {
        guard profile.hasRunningText else { return }

        let resolveContext = RunningTextContext(
            title: documentTitle,
            date: Self.runningTextDateFormatter.string(from: Date()),
            page: pageNumber,
            pageCount: pageCount
        )
        let contentLeft = margins.left
        let contentWidth = max(0, pageSize.width - margins.left - margins.right)
        let font = NSFont.systemFont(ofSize: profile.runningTextFontSize)

        if headerActive {
            // The header band's bottom edge is the content top; it occupies the
            // reserved band above it, inside the top margin.
            drawRunningLine(
                profile.header,
                pageNumber: nil,
                contentLeft: contentLeft,
                contentWidth: contentWidth,
                bandBottomY: pageSize.height - contentTopInset,
                font: font,
                resolveContext: resolveContext,
                in: context
            )
        }

        if footerActive {
            // The footer band sits just below content, inside the bottom margin: its
            // bottom edge is at the configured bottom margin.
            let pageNumber = profile.showsPageNumbers
                ? (text: "\(pageNumber) / \(pageCount)", zone: profile.pageNumberAlignment)
                : nil
            drawRunningLine(
                profile.footer,
                pageNumber: pageNumber,
                contentLeft: contentLeft,
                contentWidth: contentWidth,
                bandBottomY: margins.bottom,
                font: font,
                resolveContext: resolveContext,
                in: context
            )
        }
    }

    /// Draws the left/center/right zones of one running line. When page numbers are
    /// enabled for a zone, the page number is appended to any footer text already in
    /// that zone (rather than replacing it), so enabling page numbers never hides a
    /// configured header/footer entry — even when both target the same zone.
    private func drawRunningLine(
        _ runningText: RunningText,
        pageNumber: (text: String, zone: PageZone)?,
        contentLeft: CGFloat,
        contentWidth: CGFloat,
        bandBottomY: CGFloat,
        font: NSFont,
        resolveContext: RunningTextContext,
        in context: CGContext
    ) {
        for zone in PageZone.allCases {
            var text = RunningTextToken.resolve(runningText.text(for: zone), with: resolveContext)
            if let pageNumber, pageNumber.zone == zone {
                text = text.isEmpty ? pageNumber.text : "\(text)  \(pageNumber.text)"
            }
            guard !text.isEmpty else { continue }
            drawZoneText(
                text,
                zone: zone,
                contentLeft: contentLeft,
                contentWidth: contentWidth,
                bandBottomY: bandBottomY,
                font: font,
                in: context
            )
        }
    }

    /// Draws a single zone's text as one Core Text line, horizontally aligned to the
    /// zone and vertically centered in the reserved band.
    private func drawZoneText(
        _ text: String,
        zone: PageZone,
        contentLeft: CGFloat,
        contentWidth: CGFloat,
        bandBottomY: CGFloat,
        font: NSFont,
        in context: CGContext
    ) {
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: [.font: font])
        )
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))

        let x: CGFloat
        switch zone {
        case .left:
            x = contentLeft
        case .center:
            x = contentLeft + max(0, (contentWidth - textWidth) / 2)
        case .right:
            x = contentLeft + max(0, contentWidth - textWidth)
        }
        // Vertically center the line within the reserved band.
        let baselineY = bandBottomY + (runningTextBandHeight - (ascent + descent)) / 2 + descent

        context.saveGState()
        context.setFillColor(CGColor(gray: 0.33, alpha: 1.0))
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    /// Parses the break-probe's `headings` payload into a map of heading `id` →
    /// document-Y offset (CSS px from the top). Entries without a usable id/top are
    /// dropped so a malformed payload cannot break the outline.
    private static func parseHeadingOffsets(_ payload: Any?) -> [String: CGFloat] {
        guard let entries = payload as? [[String: Any]] else { return [:] }
        var offsets: [String: CGFloat] = [:]
        for entry in entries {
            guard let id = entry["id"] as? String, !id.isEmpty,
                  let top = (entry["top"] as? NSNumber)?.doubleValue, top.isFinite else {
                continue
            }
            offsets[id] = CGFloat(top)
        }
        return offsets
    }

    private func logPaginationDiagnostics(
        contentHeight: CGFloat,
        breaks: [CGFloat],
        bands: [(top: CGFloat, height: CGFloat)]
    ) {
        guard ProcessInfo.processInfo.environment["MD2_DEBUG_PDF_BREAKS"] == "1" else { return }
        print(
            "PDF-BREAKS contentHeight=\(contentHeight) breaks=\(breaks.count) " +
            "bands=\(bands.count) firstBands=\(bands.prefix(8))"
        )
    }

    /// Print-density overrides injected before capture. The preview styles target
    /// on-screen reading with a padded column and a large base font. The PDF's
    /// own margins supply the whitespace, so use the full column and tighten
    /// the typography and spacing for mixed Chinese and Latin text.
    ///
    /// Crucially, the preview lets wide blocks scroll horizontally
    /// (`table`/`pre` are `overflow-x: auto`), but a PDF page has no scrollbar —
    /// anything past the layout width would be clipped and lost. So the overrides
    /// also force every block that can exceed the printable width to *wrap* within
    /// it: tables become fixed-layout with wrapping cells, code wraps onto the next
    /// line, long inline tokens break, and media/diagrams/math scale to 100% width.
    /// With unbreakable tokens broken (`overflow-wrap: anywhere`), nothing exceeds
    /// the layout width, so the capture maps 1:1 with no horizontal clipping.
    ///
    /// Mermaid is deliberately excluded from the media cap. It emits
    /// `<svg width="100%" style="max-width:<naturalWidth>px">`,
    /// using the inline `max-width` to keep small diagrams at natural size. Forcing
    /// `max-width: 100% !important` over that inline cap strips it, so `width:100%`
    /// wins and `height:auto` inflates the height to several pages — a small
    /// flowchart then reads as missing. Mermaid's own `width="100%"` already shrinks
    /// wide diagrams to the column, so nothing replaces the override for Mermaid.
    /// KaTeX sets the height of a radical SVG from its clipping wrapper.
    /// Applying `height: auto` instead shrinks the SVG to its very wide viewbox
    /// aspect ratio and hides the root sign. The break probe scales the whole
    /// equation if needed.
    static let printStyleScript = """
    (function () {
      if (!document.head) { return; }
      var style = document.createElement('style');
      style.id = 'md2-print-overrides';
      style.textContent =
        'html { font-size: 10.5px; }' +
        'body { font-size: 10.5px; line-height: 1.52;' +
        ' font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Hiragino Sans GB", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif;' +
        ' text-rendering: optimizeLegibility; -webkit-font-smoothing: antialiased; }' +
        'main { max-width: none !important; width: 100% !important;' +
        ' margin: 0 !important; padding: 0 !important; }' +
        'h1, h2, h3, h4, h5, h6 { line-height: 1.3; margin: 1.05em 0 0.38em; font-weight: 650; }' +
        'h1:first-child, h2:first-child, h3:first-child { margin-top: 0; }' +
        'h1 { font-size: 1.62rem; padding-bottom: 0.2em; }' +
        'h2 { font-size: 1.32rem; padding-bottom: 0.16em; }' +
        'h3 { font-size: 1.14rem; }' +
        'h4 { font-size: 1.04rem; }' +
        'h5, h6 { font-size: 0.96rem; }' +
        'p, ul, ol, blockquote, pre, table { margin: 0.52em 0; }' +
        'ul, ol { padding-left: 1.5em; }' +
        'li { margin: 0.15em 0; }' +
        'li > p { margin: 0.2em 0; }' +
        'li > ul, li > ol { margin: 0.15em 0; }' +
        'blockquote { padding: 0.32em 0.8em; border-left-width: 3px; }' +
        '.markdown-alert { margin: 0.55em 0; padding: 0.42em 0.8em; border-left-width: 3px; }' +
        '.markdown-alert > .markdown-alert-title { margin: 0 0 0.22em; }' +
        'table { display: table !important; table-layout: fixed;' +
        ' width: 100% !important; overflow-x: visible !important; font-size: 0.92rem; line-height: 1.4; }' +
        'th, td { word-break: break-word; overflow-wrap: anywhere;' +
        ' white-space: normal; padding: 4px 7px; }' +
        'pre { overflow-x: visible !important; padding: 8px 11px; border-radius: 5px; line-height: 1.38; }' +
        'pre code { white-space: pre-wrap !important; overflow-wrap: anywhere;' +
        ' word-break: break-word; font-size: 0.88rem; line-height: 1.38;' +
        ' font-family: "SF Mono", Menlo, Consolas, "PingFang SC", monospace; }' +
        'code { overflow-wrap: anywhere; word-break: break-word; font-size: 0.88em; padding: 0.08em 0.28em; }' +
        'hr { margin: 1.1em 0; }' +
        'img, canvas, svg:not(.diagram-mermaid svg, .katex svg) { max-width: 100% !important; height: auto; }' +
        // A sized image's aspect-ratio wrapper reserves its own height. Cap both
        // boxes so the frame cannot leave a tall blank space beneath the image.
        'img:not(:where(.diagram img)) { max-height: 420px; object-fit: contain; margin: 0.65em auto; }' +
        '.image-frame { max-height: 420px; margin: 0.65em auto; }' +
        'figure.figure, .diagram, .math-display, .numbered-equation { margin: 0.65em 0; }' +
        '.toc { padding: 8px 12px; margin: 0.65em 0 0.9em; }' +
        '.toc a { line-height: 1.45; }' +
        'section.footnotes, section.bibliography { margin-top: 1.4em; padding-top: 0.65em; font-size: 0.88rem; }' +
        'section.footnotes li, .bibliography-list li { margin: 0.22em 0; }' +
        '.math-display { overflow: visible !important; }' +
        // The preview fades diagrams in via `transition: opacity 120ms`. In the
        // offscreen export web view that transition never advances (WebKit
        // throttles animation for offscreen content), so `.diagram-ready`'s
        // `opacity: 1` never replaces `.diagram-pending`'s `opacity: 0` and the
        // diagram is captured blank. Disable the transition so opacity flips
        // immediately and the diagram paints.
        '.diagram { transition: none !important; animation: none !important; }';
      document.head.appendChild(style);
    })();
    """

    /// Collects safe page-break offsets (document Y, in CSS pixels from the top)
    /// from the rendered page. Breaking *between* text lines is safe, so adjacent
    /// line boxes contribute the midpoint of their gap as a split candidate — this
    /// keeps page edges clear of glyph antialiasing while staying dense regardless
    /// of line spacing.
    /// Media and short blocks contribute protected spans. Longer tables can
    /// break between rows and longer code blocks and alerts can break between
    /// lines. Additional spans keep headings and table headers with the content
    /// that follows them.
    private static func breakProbeScript(maxAtomicHeight: CGFloat) -> String {
        """
    (function () {
      try {
        var body = document.body;
        if (!body) { return { height: 0, breaks: [] }; }

        // Some blocks cannot wrap to fit the page width — display math is a single
        // unbreakable KaTeX box, and a diagram is one SVG. Scale any that still
        // overflow their available width down to fit (transform-origin top-left,
        // reserving the scaled height) so wide math/diagrams are never clipped.
        var fitTargets = body.querySelectorAll('.math-display, .diagram');
        for (var fi = 0; fi < fitTargets.length; fi++) {
          var fel = fitTargets[fi];
          var avail = fel.clientWidth;
          if (avail > 0 && fel.scrollWidth > avail + 1) {
            var inner = fel.firstElementChild;
            if (inner) {
              var fs = avail / fel.scrollWidth;
              inner.style.transformOrigin = 'left top';
              inner.style.transform = 'scale(' + fs + ')';
              fel.style.height = (inner.offsetHeight * fs) + 'px';
              fel.style.overflow = 'hidden';
            }
          }
        }

        var scrollY = window.scrollY || 0;
        // The root scroll height is at least the viewport height (a full sheet).
        // Use the body's content height to avoid a blank page on a short export.
        var height = Math.max(1, body.scrollHeight, Math.ceil(body.getBoundingClientRect().bottom + scrollY));
        var maxProtectedHeight = \(Double(maxAtomicHeight)) - 4;
        var shortTableLimit = Math.min(maxProtectedHeight, 180);
        var shortBlockLimit = Math.min(maxProtectedHeight, 160);
        var edgeGuardHeight = 36;

        function valid(y) { return typeof y === 'number' && isFinite(y); }
        function rectFor(el) {
          var r = el.getBoundingClientRect();
          if (r.height <= 0 && r.width <= 0) { return null; }
          return { top: r.top + scrollY, bottom: r.bottom + scrollY, height: r.height };
        }
        function fitsOnPage(r) { return r.height <= maxProtectedHeight; }

        var spans = [];
        var breakCandidates = [];
        function addSpan(top, bottom) {
          if (bottom > top) { spans.push({ top: top, bottom: bottom }); }
        }
        function addBreak(y) {
          if (valid(y) && y > 0 && y < height) { breakCandidates.push(y); }
        }
        function addEdges(r) {
          addBreak(r.top);
          addBreak(r.bottom);
        }

        var tables = body.querySelectorAll('table');
        for (var t = 0; t < tables.length; t++) {
          var table = tables[t];
          var tr = rectFor(table);
          if (!tr) { continue; }
          addEdges(tr);
          if (tr.height <= shortTableLimit) {
            addSpan(tr.top, tr.bottom);
            continue;
          }

          var rows = table.rows;
          for (var ri = 0; ri < rows.length; ri++) {
            var rr = rectFor(rows[ri]);
            if (!rr) { continue; }
            addEdges(rr);
            if (fitsOnPage(rr)) { addSpan(rr.top, rr.bottom); }
          }
          if (table.tHead && rows.length >= 2) {
            var first = rectFor(rows[0]);
            var second = rectFor(rows[1]);
            if (first && second && second.bottom - first.top <= maxProtectedHeight) {
              addSpan(first.top, second.bottom);
            }
          }
        }

        var media = body.querySelectorAll('img,svg,canvas,figure,hr,.math-display,.numbered-equation,.diagram');
        for (var m = 0; m < media.length; m++) {
          // The containing equation or diagram owns the bounds of its SVG.
          if (media[m].matches('svg') && media[m].closest('.diagram,.katex')) { continue; }
          var mr = rectFor(media[m]);
          if (!mr) { continue; }
          addEdges(mr);
          if (fitsOnPage(mr)) { addSpan(mr.top, mr.bottom); }
        }

        var textBlocks = body.querySelectorAll('pre,.markdown-alert');
        for (var tb = 0; tb < textBlocks.length; tb++) {
          var ar = rectFor(textBlocks[tb]);
          if (!ar) { continue; }
          addEdges(ar);
          if (ar.height <= shortBlockLimit) {
            addSpan(ar.top, ar.bottom);
          } else {
            addSpan(ar.top, Math.min(ar.bottom, ar.top + edgeGuardHeight));
            addSpan(Math.max(ar.top, ar.bottom - edgeGuardHeight), ar.bottom);
          }
        }

        var headings = [];
        var keepWithNext = [];
        var headingEls = body.querySelectorAll('h1,h2,h3,h4,h5,h6');
        for (var h = 0; h < headingEls.length; h++) {
          var heading = headingEls[h];
          var hr = rectFor(heading);
          if (!hr) { continue; }
          if (heading.id) { headings.push({ id: heading.id, top: hr.top }); }
          addBreak(hr.top);
          if (fitsOnPage(hr)) { addSpan(hr.top, hr.bottom); }
          var next = heading.nextElementSibling;
          var nr = next && rectFor(next);
          if (nr && nr.height > 0) {
            keepWithNext.push({ top: hr.top, bottom: Math.min(nr.bottom, nr.top + 44) });
          }
        }

        // Between text lines: collect line boxes first, then place breaks in the
        // middle of the gap between adjacent lines. Using the exact top/bottom edge
        // of a line is too tight for WebKit PDF capture and can leave a clipped
        // antialiased sliver of the next line on the previous page.
        var lineSpans = [];
        // Inline formulas contribute one visual box; their internal superscripts,
        // radicals and hidden MathML are not independent lines or cut points.
        var inlineMath = body.querySelectorAll('.math-inline .katex');
        for (var im = 0; im < inlineMath.length; im++) {
          var mathRect = rectFor(inlineMath[im]);
          if (!mathRect) { continue; }
          lineSpans.push(mathRect);
          if (fitsOnPage(mathRect)) { addSpan(mathRect.top, mathRect.bottom); }
        }
        var walker = document.createTreeWalker(body, NodeFilter.SHOW_TEXT, null);
        var range = document.createRange();
        var node;
        while ((node = walker.nextNode())) {
          if (!node.nodeValue || !node.nodeValue.trim()) { continue; }
          var parent = node.parentElement;
          if (parent && parent.closest('script,style,svg,.math-display,.katex')) { continue; }
          range.selectNodeContents(node);
          var rects = range.getClientRects();
          for (var i = 0; i < rects.length; i++) {
            var top = rects[i].top + scrollY;
            var bottom = rects[i].bottom + scrollY;
            if (valid(top) && valid(bottom) && bottom > top) {
              lineSpans.push({ top: top, bottom: bottom });
            }
          }
        }

        lineSpans.sort(function (p, q) { return p.top - q.top || p.bottom - q.bottom; });
        var lines = [];
        // Font metric boxes can overlap consecutive CJK lines. Group by their
        // vertical centers so slightly overlapping glyph boxes stay on separate lines.
        for (var li = 0; li < lineSpans.length; li++) {
          var span = lineSpans[li];
          var current = lines[lines.length - 1];
          if (current && Math.abs(span.top + span.bottom - current.top - current.bottom) / 2 <=
                         Math.min(span.bottom - span.top, current.bottom - current.top) * 0.45) {
            current.top = Math.min(current.top, span.top);
            current.bottom = Math.max(current.bottom, span.bottom);
          } else {
            lines.push({ top: span.top, bottom: span.bottom });
          }
        }
        for (var lj = 0; lj < lines.length - 1; lj++) {
          var gap = lines[lj + 1].top - lines[lj].bottom;
          var stride = lines[lj + 1].top - lines[lj].top;
          if (stride >= 8 && gap >= -2.5) {
            addBreak(lines[lj].bottom + gap / 2);
          }
        }

        // Heading bottoms are deliberately omitted to keep headings with the
        // next block; the span also filters any other candidate in that gap.
        var blocks = body.querySelectorAll('p,li,blockquote,ul,ol,dl,section');
        for (var b = 0; b < blocks.length; b++) {
          var br = rectFor(blocks[b]);
          if (br) { addEdges(br); }
        }

        // If the heading's keep range overlaps a protected block, the whole
        // block would move with it. Allow a break before the block when the pair
        // cannot fit, so the heading guard cannot force a cut through the block.
        spans.sort(function (p, q) { return p.top - q.top; });
        keepWithNext.sort(function (p, q) { return p.bottom - q.bottom; });
        var nextSpan = 0;
        var protectedBottom = 0;
        spans = spans.concat(keepWithNext.filter(function (keep) {
          while (nextSpan < spans.length && spans[nextSpan].top < keep.bottom) {
            protectedBottom = Math.max(protectedBottom, spans[nextSpan++].bottom);
          }
          return Math.max(keep.bottom, protectedBottom) - keep.top <= maxProtectedHeight;
        }));

        // Sweep past span starts once. Only the open interior is protected, so
        // rows sharing an exact edge still have a valid break at that edge.
        spans.sort(function (p, q) { return p.top - q.top; });
        breakCandidates.sort(function (x, y) { return x - y; });
        var breaks = [];
        var si = 0;
        var coveredUntil = 0;
        for (var bi = 0; bi < breakCandidates.length; bi++) {
          var y = breakCandidates[bi];
          while (si < spans.length && spans[si].top < y) {
            coveredUntil = Math.max(coveredUntil, spans[si++].bottom);
          }
          if (y < coveredUntil) { continue; }
          if (!breaks.length || y - breaks[breaks.length - 1] > 0.25) {
            breaks.push(y);
          }
        }

        return { height: height, breaks: breaks, headings: headings };
      } catch (e) {
        return { height: 0, breaks: [], headings: [] };
      }
    })();
    """
    }

    /// Reports the outcome once and releases the offscreen render host. Repeat
    /// calls (e.g. a timeout firing after success) are ignored.
    private func finish(_ result: Result<Void, Error>) {
        guard !hasFinished else { return }
        hasFinished = true
        documentLoader.invalidate(in: webView)

        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil

        hostWindow.orderOut(nil)

        let completion = self.completion
        self.completion = nil
        completion?(result)
    }
}

extension PDFExporter: PDFExporting {}
