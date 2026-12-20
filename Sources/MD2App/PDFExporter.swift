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
        case invalidMargins
        case timedOut
        case renderFailed
        case writeFailed
        case imageFailed
        case sourceDestination

        var errorDescription: String? {
            switch self {
            case .invalidMargins:
                return L10n.text(.alertInvalidMargins, language: .english)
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

    private lazy var documentLoader = WebDocumentLoader()
    private let destinationURL: URL
    private let canWriteDestination: () -> Bool
    private let profile: ExportProfile
    private let language: AppLanguage
    private var printableRect: CGRect { profile.printableRect }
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

    init(
        destinationURL: URL,
        profile: ExportProfile = .default,
        language: AppLanguage = .system,
        canWriteDestination: @escaping () -> Bool = { true }
    ) {
        self.destinationURL = destinationURL
        self.profile = profile
        self.language = language
        self.canWriteDestination = canWriteDestination
        super.init()
    }

    /// Defer all WebKit setup until export has validated the profile.
    private lazy var webView: WKWebView = {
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

        let frame = NSRect(x: 0, y: 0, width: printableRect.width, height: profile.pageSizePoints.height)
        let webView = WKWebView(frame: frame, configuration: configuration)
        documentLoader.onFailure = { [weak self] error in self?.finish(.failure(error)) }
        webView.navigationDelegate = self
        return webView
    }()

    /// A window keeps WebKit from throttling offscreen loads and blanking the
    /// first capture. Exposed internally for the forced-light appearance test.
    private(set) lazy var hostWindow: NSWindow = {
        let hostWindow = NSWindow(
            contentRect: webView.frame,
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

        return hostWindow
    }()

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
        guard profile.isGeometryValid else {
            hasFinished = true
            completion(.failure(ExportError.invalidMargins))
            return
        }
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

        hostWindow.orderFrontRegardless()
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
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard !hasFinished, navigationAction.targetFrame?.isMainFrame == true,
              let url = navigationAction.request.url, let page = documentLoader.documentPageURL else {
            decisionHandler(.cancel); return
        }
        var candidate = URLComponents(url: url, resolvingAgainstBaseURL: false)
        candidate?.fragment = nil
        decisionHandler(candidate?.url == page ? .allow : .cancel)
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
        webView.evaluateJavaScript(Self.breakProbeScript(maxAtomicHeight: profile.pageContentHeight)) { [weak self] result, _ in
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
              let bands = PDFPaginator.bands(
                sourceHeight: contentHeight,
                maxBand: profile.pageContentHeight,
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
        var mediaBox = CGRect(origin: .zero, size: profile.pageSizePoints)
        guard let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else { return nil }

        let box = printableRect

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
            let scale = PDFPaginator.fitScale(source: sourceRect.size, into: box.size)
            let drawnWidth = sourceRect.width * scale
            let drawnHeight = sourceRect.height * scale
            // Top-align inside the content area (CG origin is bottom-left). The
            // content area is inset past any reserved header/footer band, so the
            // running text drawn below never overlaps content.
            let originX = box.minX
            let originY = box.maxY - drawnHeight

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
            // Heading offsets are relative to the top of the body, below the header.
            CGPDFContextSetOutline(context, PDFPaginator.outlineDictionary(
                for: outline,
                pageCount: pages.count,
                pageHeight: profile.pageSizePoints.height,
                contentTop: box.maxY,
                left: box.minX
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

    // Resolve once per job, so even an export spanning midnight uses one date.
    private lazy var runningTextDate = Self.formattedDate(.now, language: language)

    nonisolated static func formattedDate(_ date: Date, language: AppLanguage) -> String {
        let locale: Locale = switch language {
        case .english: Locale(identifier: "en_US")
        case .zhHans: Locale(identifier: "zh_Hans_CN")
        case .system: .current
        }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale))
    }

    private func drawRunningText(in context: CGContext, pageNumber: Int, pageCount: Int) {
        guard profile.hasRunningText else { return }
        let values = RunningTextContext(
            title: documentTitle, date: runningTextDate, page: pageNumber, pageCount: pageCount
        )
        let body = printableRect
        let font = NSFont.systemFont(ofSize: profile.runningTextFontSize)
        if profile.headerHeight > 0 {
            let band = CGRect(x: body.minX, y: body.maxY, width: body.width, height: profile.headerHeight)
            drawRunningLine(profile.header, values: values, pageNumberZone: nil, band: band, font: font, in: context)
        }
        if profile.footerHeight > 0 {
            let band = CGRect(x: body.minX, y: profile.marginInsets.bottom, width: body.width, height: profile.footerHeight)
            drawRunningLine(
                profile.footer, values: values,
                pageNumberZone: profile.showsPageNumbers ? profile.pageNumberAlignment : nil,
                band: band, font: font, in: context
            )
        }
    }

    private func drawRunningLine(
        _ runningText: RunningText, values: RunningTextContext, pageNumberZone: PageZone?,
        band: CGRect, font: NSFont, in context: CGContext
    ) {
        let lines = RunningTextLayout.lines(runningText, values: values, pageNumberZone: pageNumberZone, font: font)
        let frames = RunningTextLayout.frames(
            in: band, widths: lines.mapValues { $0.width },
            pageNumber: pageNumberZone.flatMap { lines[$0]?.numberReservation(in: $0) }
        )
        for zone in PageZone.allCases {
            guard let frame = frames[zone], let line = lines[zone]?.fitting(frame.width) else { continue }

            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            let x: CGFloat = switch zone {
            case .left: frame.minX
            case .center: min(max(band.midX - width / 2, frame.minX), frame.maxX - width)
            case .right: frame.maxX - width
            }
            let baseline = frame.midY - (ascent - descent) / 2

            context.saveGState()
            // Ink can overhang typographic bounds, including after truncation.
            context.clip(to: frame)
            context.setFillColor(CGColor(gray: 0.33, alpha: 1.0))
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: x, y: baseline)
            CTLineDraw(line, context)
            context.restoreGState()
        }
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
        // Cancellation before export must not initialize the lazy render host.
        guard let completion else { return }
        documentLoader.invalidate(in: webView)

        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil

        hostWindow.orderOut(nil)

        self.completion = nil
        completion(result)
    }
}

extension PDFExporter: PDFExporting {}

/// A header and a footer each get one band. Resolve tokens and automatic
/// numbering before measuring, so empty substitutions consume no column or gap.
enum RunningTextLayout {
    static let gap: CGFloat = 12

    static func lines(
        _ text: RunningText, values: RunningTextContext, pageNumberZone: PageZone?, font: NSFont
    ) -> [PageZone: Line] {
        var result: [PageZone: Line] = [:]
        for zone in PageZone.allCases {
            let resolved = RunningTextToken.resolve(text.text(for: zone), with: values)
            let number = zone == pageNumberZone ? "\(values.page) / \(values.pageCount)" : nil
            guard !resolved.isEmpty || number != nil else { continue }
            result[zone] = Line(text: resolved, number: number, font: font)
        }
        return result
    }

    /// Opposite edges can borrow space across the midpoint. A center entry
    /// needs the same clearance on both sides, even with only one neighbor.
    static func frames(
        in band: CGRect, widths: [PageZone: CGFloat],
        pageNumber: (zone: PageZone, width: CGFloat, ellipsisWidth: CGFloat)? = nil
    ) -> [PageZone: CGRect] {
        let columns = PageZone.allCases.compactMap { zone -> (zone: PageZone, width: CGFloat)? in
            guard let width = widths[zone], width.isFinite, width > 0 else { return nil }
            return (zone, width)
        }
        guard let first = columns.first, let last = columns.last, !band.isEmpty else { return [:] }
        if columns.count == 1 { return [first.zone: band] }
        let available = band.width - gap * CGFloat(columns.count - 1)
        guard available > 0 else { return [:] }
        let share = available / CGFloat(columns.count)
        func frame(_ x: CGFloat, _ width: CGFloat) -> CGRect {
            CGRect(x: x, y: band.minY, width: width, height: band.height)
        }

        if columns.count == 2, first.zone == .center || last.zone == .center {
            let (edge, center) = first.zone == .left ? (first, last) : (last, first)
            // Mirror the occupied edge and gap when budgeting for the center.
            // Only the real gap counts against a mandatory page number.
            let symmetric = band.width - 2 * gap
            guard symmetric > 0 else { return [:] }
            var minEdge: CGFloat = 0
            var minCenter: CGFloat = 0
            if let pageNumber {
                let centered = pageNumber.zone == .center
                let neighbor = min(share, pageNumber.ellipsisWidth, centered ? edge.width : center.width)
                let number = min(pageNumber.width, available - neighbor)
                (minEdge, minCenter) = centered ? (neighbor, number) : (number, neighbor)
            }

            let edgeBudget = max(minEdge, min(edge.width, symmetric / 3))
            let centerLimit = symmetric - 2 * edgeBudget
            let centerWidth = max(minCenter, min(center.width, centerLimit))
            // Keep the original measurement when it sets the limit. Rounding
            // down even one ulp can make Core Text drop a single-glyph edge.
            let edgeWidth = centerWidth == centerLimit ? edgeBudget : max(minEdge, (symmetric - centerWidth) / 2)
            // Shift off axis only if the number and its neighbor can't fit symmetrically.
            let left = edge.zone == .left
            let side = frame(left ? band.minX : band.maxX - edgeWidth, edgeWidth)
            let centerX = left ? side.maxX + gap : side.minX - gap - centerWidth
            return [edge.zone: side, .center: frame(centerX, centerWidth)]
        }

        // On a narrow page an equal share can truncate even "1 / 1". Reserve
        // the number first, leaving at least an ellipsis for each neighbor.
        if let pageNumber, pageNumber.width > share {
            let neighbors = CGFloat(columns.count - 1)
            let reserved = min(pageNumber.width, available - neighbors * min(share, pageNumber.ellipsisWidth))
            let remaining = (available - reserved) / neighbors
            var x = band.minX
            var frames: [PageZone: CGRect] = [:]
            for column in columns {
                let width = column.zone == pageNumber.zone ? reserved : remaining
                frames[column.zone] = frame(x, width)
                x += width + gap
            }
            return frames
        }

        if columns.count == 2, first.zone == .left, last.zone == .right {
            let leftWidth = min(first.width, available - min(share, last.width))
            return [
                first.zone: frame(band.minX, leftWidth),
                last.zone: frame(band.minX + leftWidth + gap, available - leftWidth)
            ]
        }

        let sideDemand = max(first.width, last.width)
        let center = min(columns[1].width, available - 2 * min(share, sideDemand))
        let side = (available - center) / 2
        return [
            .left: frame(band.minX, side),
            .center: frame(band.midX - center / 2, center),
            .right: frame(band.maxX - side, side)
        ]
    }

    struct Line {
        private let text: String
        private let line: CTLine
        private let number: String?
        private let font: NSFont

        init(text: String, number: String?, font: NSFont) {
            self.font = font
            self.number = number
            self.text = [text, number].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ")
            line = Self.makeLine(self.text, font: font)
        }

        private static func makeLine(_ text: String, font: NSFont) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        }

        var width: CGFloat { CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) }

        func numberReservation(in zone: PageZone) -> (zone: PageZone, width: CGFloat, ellipsisWidth: CGFloat)? {
            guard let number else { return nil }
            func measure(_ text: String) -> CGFloat {
                CGFloat(CTLineGetTypographicBounds(Self.makeLine(text, font: font), nil, nil, nil))
            }
            return (zone, measure(number), measure("…"))
        }

        func fitting(_ limit: CGFloat) -> CTLine? {
            guard width > limit else { return line }
            // Keep an appended page number visible when truncating a long title.
            let suffix = number.map { "…  " + $0 } ?? "…"
            let marker = NSAttributedString.Key("MD2TruncationToken")
            let token = CTLineCreateWithAttributedString(
                NSAttributedString(string: suffix, attributes: [.font: font, marker: true])
            )
            guard let truncated = CTLineCreateTruncatedLine(line, limit, .end, token) else {
                // The token alone doesn't fit. Give the number the whole column.
                guard let number else { return nil }
                return Line(text: number, number: nil, font: font).fitting(limit)
            }

            // Core Text draws the token but maps its glyphs to the original
            // string in the PDF. Rebuild at its chosen break so PDF search and
            // copy see the same ellipsis and page number as the printed page.
            guard let runs = CTLineGetGlyphRuns(truncated) as? [CTRun],
                  let tokenRun = runs.first(where: { (CTRunGetAttributes($0) as NSDictionary)[marker] != nil })
            else { return truncated }
            let end = CTRunGetStringRange(tokenRun).location
            guard let range = Range(NSRange(location: 0, length: end), in: text) else { return truncated }
            var prefix = String(text[range])
            var result = Self.makeLine(prefix + suffix, font: font)
            // Reshaping at the new end can change kerning or a joining glyph.
            while !prefix.isEmpty && CTLineGetTypographicBounds(result, nil, nil, nil) > limit {
                prefix.removeLast()
                result = Self.makeLine(prefix + suffix, font: font)
            }
            return result
        }
    }
}
