import Foundation

public struct MarkdownRenderer: Sendable {
    private let outlineBuilder = OutlineBuilder()

    public init() {}

    /// Renders Markdown to a full preview document. `config` carries the
    /// technical/academic inputs the pure renderer cannot discover on its own
    /// (syntax preferences, alert language, bibliography, citation style,
    /// equation numbering, and math macros); the default config reproduces the configuration-free
    /// behavior for the many call sites and tests that need none of it.
    public func render(
        _ markdown: String,
        config: RenderConfig = .init(),
        assetMode: RenderAssetMode = .inline,
        remoteResourcePolicy: RemoteResourcePolicy = .blocked,
        includeDisplayFormulaEdits: Bool = false
    ) -> RenderedDocument {
        if Task.isCancelled {
            return RenderedDocument(html: "", body: "", outline: [], stats: DocumentStats(plainText: ""))
        }
        var config = config
        if markdown.hasPrefix("---"),
           let language = FrontMatterReader.fields(in: markdown)["lang"]?.lowercased() {
            if language == "zh" || language.hasPrefix("zh-") {
                config.alertLanguage = .simplifiedChinese
            } else if language == "en" || language.hasPrefix("en-") {
                config.alertLanguage = .english
            }
        }
        let lines = markdown.normalizedMarkdownLines
        let budget = MarkdownParsingBudget()
        let metadataLines = metadataLines(from: lines, budget: budget)
        if budget.exhausted { return sourceFallback(markdown, config: config, assetMode: assetMode, remoteResourcePolicy: remoteResourcePolicy) }
        let outline = outlineBuilder.build(from: metadataLines.joined(separator: "\n"))

        let footnotes = FootnoteContext()
        collectFootnoteDefinitions(metadataLines, into: footnotes)
        var references: [String: LinkReference] = [:]
        collectLinkReferences(lines, into: &references, budget: budget)
        if budget.exhausted { return sourceFallback(markdown, config: config, assetMode: assetMode, remoteResourcePolicy: remoteResourcePolicy) }

        let citations = CitationContext(entries: config.bibliography, style: config.citationStyle)
        let crossReferences = CrossReferenceContext(numberAllEquations: config.numberAllEquations)
        if Task.isCancelled {
            return RenderedDocument(html: "", body: "", outline: [], stats: DocumentStats(plainText: ""))
        }

        let context = InlineContext(
            footnotes: footnotes,
            citations: citations,
            crossReferences: crossReferences,
            references: references,
            config: config,
            budget: budget
        )

        let formulaMap = includeDisplayFormulaEdits ? DisplayFormulaSourceMap(markdown: markdown) : nil
        var body = renderBody(markdown, outline: outline, context: context, formulaMap: formulaMap)
        if budget.exhausted { return sourceFallback(markdown, config: config, assetMode: assetMode, remoteResourcePolicy: remoteResourcePolicy) }
        if Task.isCancelled {
            return RenderedDocument(html: "", body: "", outline: [], stats: DocumentStats(plainText: ""))
        }
        if let section = footnoteSectionHTML(footnotes, inlineContext: context) {
            body += "\n" + section
        }
        // Every element is numbered by now, footnote figures included, so each
        // `\ref{}` resolves to the number its target displays.
        body = crossReferences.resolveReferences(in: body)
        if let bibliography = bibliographySectionHTML(citations) {
            body += "\n" + bibliography
        }
        let html = htmlDocument(body: body, config: config, assetMode: assetMode, remoteResourcePolicy: remoteResourcePolicy)

        return RenderedDocument(
            html: html,
            body: body,
            outline: outline,
            stats: DocumentStats(plainText: RenderedPlainText.extract(from: body),
                                 sourceLines: markdown.isEmpty ? 0 : lines.count),
            mathMacros: config.mathMacros,
            displayFormulaEdits: formulaMap?.edits ?? [:]
        )
    }

    /// If any traversal reaches the shared limit, discard partial metadata and
    /// markup together. Literal source keeps every line visible, including text
    /// after the offending container, without activating HTML or diagram syntax.
    private func sourceFallback(_ markdown: String, config: RenderConfig, assetMode: RenderAssetMode, remoteResourcePolicy: RemoteResourcePolicy) -> RenderedDocument {
        let body = "<pre class=\"markdown-source-fallback\" data-md2-source-line=\"1\"><code>\(escapeHTML(markdown))</code></pre>"
        return RenderedDocument(
            html: htmlDocument(body: body, config: config, assetMode: assetMode, remoteResourcePolicy: remoteResourcePolicy),
            body: body,
            outline: [],
            stats: DocumentStats(plainText: markdown, sourceLines: markdown.isEmpty ? 0 : markdown.normalizedMarkdownLines.count),
            mathMacros: config.mathMacros
        )
    }

    private func renderBody(
        _ markdown: String,
        outline: [Heading],
        context: InlineContext,
        lineOffset: Int = 0,
        listContinuation: Bool = false,
        formulaMap: DisplayFormulaSourceMap? = nil
    ) -> String {
        let lines = markdown.normalizedMarkdownLines
        guard context.budget.enter(lines: lines) else { return "" }
        defer { context.budget.leave() }
        let headingsByLine = Dictionary(uniqueKeysWithValues: outline.map { ($0.line, $0) })
        var blocks: [String] = []
        var index = 0

        // Every top-level block records the 1-based source-line span that
        // produced it (`data-md2-source-line` / `-end-line`), so the preview
        // can map its viewport back to editor lines on a mode switch.
        // `lineOffset` keeps spans absolute inside nested blockquote renders.
        func appendBlock(_ html: String, from startIndex: Int, to nextIndex: Int) {
            blocks.append(taggedWithSourceLines(
                html,
                startLine: lineOffset + startIndex + 1,
                endLine: lineOffset + nextIndex
            ))
        }

        while index < lines.count {
            if Task.isCancelled || context.budget.exhausted { break }
            let line = lines[index]
            let trimmed = line.trimmedMarkdownLine

            if trimmed.isEmpty {
                index += 1
                continue
            }

            if index == 0, trimmed == "---" {
                if let frontMatter = frontMatterBlock(from: lines, startIndex: index) {
                    appendBlock(frontMatter.html, from: index, to: frontMatter.nextIndex)
                    index = frontMatter.nextIndex
                    continue
                }
            }

            // Container indentation has already been removed for list bodies.
            // Four remaining columns are literal code, including `>` and fences.
            if listContinuation, let code = indentedCodeBlock(from: lines, startIndex: index) {
                appendBlock(code.html, from: index, to: code.nextIndex)
                index = code.nextIndex
                continue
            }

            if let fence = fencedCodeBlock(from: lines, startIndex: index) {
                appendBlock(fence.html, from: index, to: fence.nextIndex)
                index = fence.nextIndex
                continue
            }

            // Checked before indented code: a line that begins with `>` (after
            // its leading indentation) is a blockquote, not an indented code
            // block. This matters for quotes nested under a list item, which are
            // indented four spaces and would otherwise render as `<pre>` showing
            // the literal `>` with a horizontal scrollbar.
            if MarkdownLine.isBlockquote(trimmed) {
                let blockquote = blockquoteBlock(
                    from: lines,
                    startIndex: index,
                    context: context,
                    lineOffset: lineOffset
                )
                appendBlock(blockquote.html, from: index, to: blockquote.nextIndex)
                index = blockquote.nextIndex
                continue
            }

            if let indentedCode = indentedCodeBlock(from: lines, startIndex: index) {
                appendBlock(indentedCode.html, from: index, to: indentedCode.nextIndex)
                index = indentedCode.nextIndex
                continue
            }

            if let math = mathBlockContent(from: lines, startIndex: index) {
                if math.nextIndex == index + 1 {
                    formulaMap?.record(line: line, number: index + 1, tex: math.tex)
                }
                appendBlock(
                    mathDisplayBlockHTML(tex: math.tex, context: context),
                    from: index,
                    to: math.nextIndex
                )
                index = math.nextIndex
                continue
            }

            if let definition = LinkReference.parse(lines, at: index) {
                index = definition.next
                continue
            }

            if trimmed == "[TOC]" {
                appendBlock(tableOfContents(outline), from: index, to: index + 1)
                index += 1
                continue
            }

            if let table = tableBlock(from: lines, startIndex: index, context: context) {
                // A Pandoc-style caption line (`: caption {#tbl:label}`) immediately
                // after the table numbers and labels it, and is consumed from body flow.
                if table.nextIndex < lines.count,
                   let caption = parseTableCaption(lines[table.nextIndex]) {
                    let number = context.crossReferences.assignTable(label: caption.label)
                    let captioned = tableWithCaption(
                        table.html,
                        number: number,
                        caption: caption.caption,
                        label: caption.label,
                        context: context
                    )
                    appendBlock(captioned, from: index, to: table.nextIndex + 1)
                    index = table.nextIndex + 1
                } else {
                    appendBlock(table.html, from: index, to: table.nextIndex)
                    index = table.nextIndex
                }
                continue
            }

            if let setextHeading = setextHeadingBlock(from: lines, startIndex: index, headingsByLine: headingsByLine, context: context) {
                appendBlock(setextHeading.html, from: index, to: setextHeading.nextIndex)
                index = setextHeading.nextIndex
                continue
            }

            if let heading = MarkdownLine.heading(in: line), let outlineHeading = headingsByLine[index + 1] {
                appendBlock(
                    "<h\(heading.level) id=\"\(escapeAttribute(outlineHeading.id))\">\(inlineHTML(heading.title, context: context))</h\(heading.level)>",
                    from: index,
                    to: index + 1
                )
                index += 1
                continue
            }

            if MarkdownLine.isHorizontalRule(line) {
                appendBlock("<hr>", from: index, to: index + 1)
                index += 1
                continue
            }

            // Footnote definitions are collected up front; here they are simply
            // consumed so they never render in the body flow.
            if let nextIndex = footnoteDefinitionBlock(from: lines, startIndex: index) {
                index = nextIndex
                continue
            }

            if let list = listBlock(from: lines, startIndex: index, context: context, lineOffset: lineOffset) {
                appendBlock(list.html, from: index, to: list.nextIndex)
                index = list.nextIndex
                continue
            }

            // A line that is solely a labeled figure image renders as a block-level
            // `<figure>` (with a numbered caption) rather than inside a paragraph.
            if let figure = figureBlock(from: lines, startIndex: index, context: context) {
                appendBlock(figure.html, from: index, to: figure.nextIndex)
                index = figure.nextIndex
                continue
            }

            let paragraph = paragraphBlock(from: lines, startIndex: index, context: context, lineOffset: lineOffset)
            appendBlock(paragraph.html, from: index, to: paragraph.nextIndex)
            index = paragraph.nextIndex
        }

        return blocks.joined(separator: "\n")
    }

    /// Inserts the source-line span attributes into a block's first opening
    /// tag. All block HTML starts with its element tag and every attribute
    /// value is HTML-escaped, so the first `>` always terminates that tag.
    /// The search reads UTF-8: content that starts with a combining mark
    /// joins that `>` into one grapheme, and a `Character` search would skip
    /// to a later tag. The end-line attribute is emitted only for multi-line
    /// spans.
    private func taggedWithSourceLines(_ html: String, startLine: Int, endLine: Int) -> String {
        guard let tagEnd = html.utf8.firstIndex(of: UInt8(ascii: ">")) else { return html }

        var attributes = " data-md2-source-line=\"\(startLine)\""
        if endLine > startLine {
            attributes += " data-md2-source-end-line=\"\(endLine)\""
        }

        var tagged = html
        tagged.insert(contentsOf: attributes, at: tagEnd)
        return tagged
    }

    private func frontMatterBlock(from lines: [String], startIndex: Int, renderContent: Bool = true) -> (html: String, nextIndex: Int)? {
        guard lines[startIndex].trimmedMarkdownLine == "---" else { return nil }

        var index = startIndex + 1
        var content: [String] = []

        while index < lines.count {
            if lines[index].trimmedMarkdownLine == "---" {
                return (
                    renderContent ? "<pre class=\"front-matter\"><code>\(escapeHTML(content.joined(separator: "\n")))</code></pre>" : "",
                    index + 1
                )
            }

            if renderContent { content.append(lines[index]) }
            index += 1
        }

        return nil
    }

    // Structural pre-scans share the exact block boundaries but do not build
    // HTML or syntax-highlight code that they immediately discard.
    private func fencedCodeBlock(from lines: [String], startIndex: Int, renderContent: Bool = true) -> (html: String, nextIndex: Int)? {
        guard let fence = MarkdownFence.opening(in: lines[startIndex]) else { return nil }

        var code: [String] = []
        var index = startIndex + 1

        while index < lines.count {
            if fence.isClosed(by: lines[index]) {
                return (renderContent ? fencedBlockHTML(info: fence.info, code: code) : "", index + 1)
            }

            if renderContent { code.append(lines[index]) }
            index += 1
        }

        return (renderContent ? fencedBlockHTML(info: fence.info, code: code) : "", index)
    }

    /// Builds the HTML for a closed or unterminated fenced block. Diagram info
    /// strings (`mermaid`, `flow`, `sequence`) become diagram placeholders;
    /// everything else stays a syntax-highlighted/plain code block.
    private func fencedBlockHTML(info: String, code: [String]) -> String {
        let source = code.joined(separator: "\n")

        if let diagram = DiagramKind(infoString: info) {
            return diagramHTML(kind: diagram, source: source)
        }

        // Metadata after the language (e.g. filename=…) stays in source.
        // Diagram dispatch above still requires an exact info string.
        let language = String(info.prefix { !$0.isWhitespace })
        let languageClass = language.isEmpty ? "" : " class=\"language-\(escapeAttribute(language))\""
        return "<pre><code\(languageClass)>\(SyntaxHighlighter.highlightedHTML(for: source, language: language))</code></pre>"
    }

    /// Emits a diagram placeholder carrying the raw diagram source as
    /// HTML-escaped text content so the client-side engine can read it verbatim
    /// from the DOM, mirroring ``mathDisplayHTML``. The placeholder starts in a
    /// `diagram-pending` state: the source stays machine-readable but is hidden
    /// from the reader until the engine renders (or fails), avoiding a raw-source
    /// flash before the SVG arrives.
    private func diagramHTML(kind: DiagramKind, source: String) -> String {
        "<div class=\"\(PreviewClass.diagram) \(kind.cssClass) \(PreviewClass.diagramPending)\">\(escapeHTML(source.trimmingCharacters(in: .newlines)))</div>"
    }

    private func indentedCodeBlock(from lines: [String], startIndex: Int, renderContent: Bool = true) -> (html: String, nextIndex: Int)? {
        guard MarkdownLine.isIndentedCode(lines[startIndex]) else { return nil }

        var code: [String] = []
        var index = startIndex

        while index < lines.count {
            let line = lines[index]
            if line.trimmedMarkdownLine.isEmpty {
                if renderContent { code.append("") }
                index += 1
                continue
            }

            guard MarkdownLine.isIndentedCode(line) else {
                break
            }

            if renderContent { code.append(MarkdownLine.stripCodeIndent(line)) }
            index += 1
        }

        return (renderContent ? "<pre><code>\(escapeHTML(code.joined(separator: "\n")))</code></pre>" : "", index)
    }

    /// Detects a display math block — delimited by `$$`, by `\[` / `\]`, or by a
    /// native LaTeX environment (`\begin{align}` … `\end{align}`) — and returns its
    /// raw TeX.
    ///
    /// Handles both single-line and multi-line forms. Returns `nil` when the
    /// matching closing delimiter is absent, so the text falls through to normal
    /// paragraph handling. The raw TeX is exposed (rather than finished HTML) so
    /// the render walk can inspect it for `\label`/`\tag`.
    private func mathBlockContent(from lines: [String], startIndex: Int) -> (tex: String, nextIndex: Int)? {
        let trimmed = lines[startIndex].trimmedMarkdownLine
        let delimiters: (open: String, close: String)
        if trimmed.hasScalarPrefix("$$") {
            delimiters = ("$$", "$$")
        } else if trimmed.hasScalarPrefix(#"\["#) {
            delimiters = (#"\["#, #"\]"#)
        } else {
            return mathEnvironmentContent(from: lines, startIndex: startIndex)
        }

        let afterOpen = trimmed.droppingScalars(delimiters.open.unicodeScalars.count)

        // Single-line block: `$$ ... $$` or `\[ ... \]`.
        if afterOpen.hasSuffix(delimiters.close), afterOpen.count >= delimiters.close.count {
            return (String(afterOpen.dropLast(delimiters.close.count)), startIndex + 1)
        }

        // Multi-line block: collect lines until one ends with the matching close.
        var content: [String] = []
        if !afterOpen.isEmpty {
            content.append(afterOpen)
        }

        var index = startIndex + 1
        while index < lines.count {
            let lineTrimmed = lines[index].trimmedMarkdownLine
            if lineTrimmed.hasSuffix(delimiters.close) {
                let beforeClose = String(lineTrimmed.dropLast(delimiters.close.count))
                if !beforeClose.isEmpty {
                    content.append(beforeClose)
                }
                return (content.joined(separator: "\n"), index + 1)
            }

            content.append(lines[index])
            index += 1
        }

        return nil
    }

    /// Environment names that open a display math block with no `$$` or `\[`
    /// wrapper.
    ///
    /// The first group is the display environments the bundled engine typesets and
    /// the second is the standalone inner environments it also accepts at top
    /// level. The third group is environments real LaTeX documents carry that the
    /// engine rejects: recognizing those routes them to the engine so the failure
    /// is reported in place, rather than their source being read as ordinary prose.
    private static let mathEnvironments: Set<String> = [
        "align", "align*", "alignat", "alignat*", "gather", "gather*", "equation", "equation*",
        "aligned", "alignedat", "split", "cases", "array",
        "matrix", "pmatrix", "bmatrix", "Bmatrix", "vmatrix", "Vmatrix", "smallmatrix",
        "multline", "multline*", "eqnarray", "eqnarray*", "displaymath", "subequations"
    ]

    /// Display environments the engine numbers **itself**, by rendering a
    /// `.eqn-num` slot that its stylesheet fills from a CSS counter:
    /// `.katex .eqn-num:before { content: "(" counter(katexEqnNo) ")" }`.
    ///
    /// The engine's rule is "a name with neither a `*` nor an `ed` suffix", which
    /// selects exactly these. The number is invisible to the generated HTML (the
    /// span is empty until CSS runs), so it only ever appears once the preview or
    /// an export paints the page.
    private static let engineNumberedEnvironments: Set<String> = ["align", "alignat", "gather", "equation"]

    /// Detects a display math block written as a native LaTeX environment, with no
    /// `$$` or `\[` wrapper.
    ///
    /// Unlike the `$$`/`\[` branches, the returned TeX **keeps** both environment
    /// commands: the engine needs them to parse the block, and the stripped form
    /// (`a&=b` on its own) is a parse error.
    ///
    /// The scan counts depth for the opening environment's own name, because
    /// same-name nesting (`\begin{matrix}` inside `\begin{matrix}`) is valid and
    /// must not close the block early; an inner environment whose name differs
    /// never matches the closer string, so it cannot terminate the block either. A
    /// fenced-code opener encountered by the scan bails out and returns `nil`: a
    /// real environment never contains a fence, and without the bail a prose line
    /// mentioning `\begin{align}` would swallow a later fenced sample that happens
    /// to contain `\end{align}`.
    private func mathEnvironmentContent(from lines: [String], startIndex: Int) -> (tex: String, nextIndex: Int)? {
        let opened = lines[startIndex].trimmedMarkdownLine
        guard let name = mathEnvironmentName(opening: opened) else { return nil }

        let open = "\\begin{\(name)}"
        let close = "\\end{\(name)}"

        // Single-line form: `\begin{equation}E = mc^2\end{equation}`.
        if opened.hasSuffix(close), opened.count >= open.count + close.count {
            return (suppressingEngineNumbering(in: opened, environment: name), startIndex + 1)
        }

        // Multi-line form: keep the opening line, then scan for the matching close.
        var content = [opened]
        var depth = 1
        var index = startIndex + 1

        while index < lines.count {
            if MarkdownLine.fenceMarker(in: lines[index]) != nil {
                return nil
            }

            let lineTrimmed = lines[index].trimmedMarkdownLine
            depth += occurrences(of: open, in: lineTrimmed)
            depth -= occurrences(of: close, in: lineTrimmed)
            content.append(lines[index])

            if depth <= 0, lineTrimmed.hasSuffix(close) {
                return (
                    suppressingEngineNumbering(in: content.joined(separator: "\n"), environment: name),
                    index + 1
                )
            }

            index += 1
        }

        return nil
    }

    /// Rewrites an engine-numbered display environment into its starred form.
    ///
    /// Left alone, the engine numbers every row of an `align`/`gather`/`equation`
    /// block through its own CSS counter — numbering Markdown2 neither controls nor
    /// ties to `\ref{}`, and which would render *alongside* the `(n)` Markdown2
    /// assigns to a labeled equation. Starring the environment suppresses the
    /// engine's counter while keeping an explicit `\tag{}` working, so display
    /// numbering has exactly one authority — Markdown2's — for `$$` blocks and
    /// environments alike: unnumbered unless labeled or `numberAllEquations`.
    ///
    /// Every occurrence of the name in the block is rewritten, so a same-name
    /// nested environment is covered too.
    private func suppressingEngineNumbering(in tex: String, environment name: String) -> String {
        guard Self.engineNumberedEnvironments.contains(name) else { return tex }

        return tex
            .replacingOccurrences(of: "\\begin{\(name)}", with: "\\begin{\(name)*}")
            .replacingOccurrences(of: "\\end{\(name)}", with: "\\end{\(name)*}")
    }

    /// The environment name when `line` opens a recognized display-math
    /// environment, or `nil` when it does not.
    private func mathEnvironmentName(opening line: String) -> String? {
        let prefix = #"\begin{"#
        guard line.hasPrefix(prefix) else { return nil }

        let afterOpen = line.dropFirst(prefix.count)
        guard let closingBrace = afterOpen.firstIndex(of: "}") else { return nil }

        let name = String(afterOpen[afterOpen.startIndex..<closingBrace])
        return Self.mathEnvironments.contains(name) ? name : nil
    }

    /// Counts non-overlapping occurrences of a literal substring.
    private func occurrences(of needle: String, in haystack: String) -> Int {
        var count = 0
        var searchStart = haystack.startIndex

        while let found = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            count += 1
            searchStart = found.upperBound
        }

        return count
    }

    /// Thin wrapper kept for the paragraph-break and footnote-scan call sites that
    /// only need to know a display-math block exists here and where it ends.
    private func mathBlock(from lines: [String], startIndex: Int) -> (html: String, nextIndex: Int)? {
        guard let content = mathBlockContent(from: lines, startIndex: startIndex) else { return nil }
        return (mathDisplayHTML(content.tex), content.nextIndex)
    }

    /// Emits an unnumbered display-math wrapper carrying the raw TeX as
    /// HTML-escaped text content so the math engine can read it verbatim from the DOM.
    private func mathDisplayHTML(_ tex: String) -> String {
        "<div class=\"\(PreviewClass.math) \(PreviewClass.mathDisplay)\">\(escapeHTML(tex.trimmingCharacters(in: .whitespacesAndNewlines)))</div>"
    }

    /// Emits a display-math block, applying equation numbering. A `\label{}` is
    /// stripped from the TeX before it reaches KaTeX (0.16 has no `\label` and
    /// would typeset it as a visible error) and recorded for `\ref{}`. An
    /// auto-numbered equation is wrapped so a `(n)` sits to its right; a manual
    /// `\tag{}` is left in the TeX for KaTeX to typeset natively.
    private func mathDisplayBlockHTML(tex: String, context: InlineContext) -> String {
        let info = equationLabelTag(in: tex)
        let number = context.crossReferences.assignEquation(label: info.label, tag: info.tag)
        let idAttribute = info.label.map { " id=\"\(escapeAttribute($0))\"" } ?? ""
        let escaped = escapeHTML(info.stripped)

        // A manual `\tag` stays in the TeX (kept by `equationLabelTag`) and KaTeX
        // renders the number itself, so no separate `(n)` is added here.
        if info.tag != nil {
            return "<div class=\"\(PreviewClass.math) \(PreviewClass.mathDisplay)\"\(idAttribute)>\(escaped)</div>"
        }

        guard let number else {
            return "<div class=\"\(PreviewClass.math) \(PreviewClass.mathDisplay)\">\(escaped)</div>"
        }

        return "<div class=\"numbered-equation\"\(idAttribute)>"
            + "<div class=\"\(PreviewClass.math) \(PreviewClass.mathDisplay)\">\(escaped)</div>"
            + "<span class=\"eq-number\">(\(escapeHTML(number)))</span></div>"
    }

    /// Extracts an equation's `\label{}` and `\tag{}`, and returns the TeX with
    /// the `\label{}` removed (KaTeX cannot typeset it) while keeping `\tag{}` for
    /// KaTeX to render natively.
    private func equationLabelTag(in tex: String) -> (label: String?, tag: String?, stripped: String) {
        let label = firstCapture(in: tex, pattern: #"\\label\s*\{([^}]*)\}"#)
        let tag = firstCapture(in: tex, pattern: #"\\tag\*?\s*\{([^}]*)\}"#)
        let stripped = replaceMatches(in: tex, pattern: #"\\label\s*\{[^}]*\}"#) { _, _ in "" }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (label, tag, stripped)
    }

    private func setextHeadingBlock(
        from lines: [String],
        startIndex: Int,
        headingsByLine: [Int: Heading],
        context: InlineContext
    ) -> (html: String, nextIndex: Int)? {
        guard startIndex + 1 < lines.count,
              let level = MarkdownLine.setextHeadingLevel(in: lines[startIndex + 1]) else {
            return nil
        }

        let title = lines[startIndex].trimmedMarkdownLine
        guard !title.isEmpty,
              MarkdownLine.heading(in: lines[startIndex]) == nil,
              MarkdownLine.fenceMarker(in: lines[startIndex]) == nil,
              !MarkdownLine.isHorizontalRule(lines[startIndex]),
              parseListItem(lines[startIndex]) == nil,
              !MarkdownLine.isBlockquote(lines[startIndex].trimmedMarkdownLine) else {
            return nil
        }

        var fallbackSlugs: [String: Int] = [:]
        let heading = headingsByLine[startIndex + 1]
        let id = heading?.id ?? Slugger.uniqueSlug(for: title, usedSlugs: &fallbackSlugs)
        return (
            "<h\(level) id=\"\(escapeAttribute(id))\">\(inlineHTML(title, context: context))</h\(level)>",
            startIndex + 2
        )
    }

    private func tableShape(from lines: [String], startIndex: Int)
        -> (headers: [String], alignments: [TableAlignment], end: Int)? {
        guard startIndex + 1 < lines.count,
              MarkdownLine.isPipeTableLine(lines[startIndex]),
              let alignments = tableAlignments(in: lines[startIndex + 1]) else {
            return nil
        }

        let headers = splitTableLine(lines[startIndex])
        guard !headers.isEmpty else { return nil }

        var index = startIndex + 2
        while index < lines.count, MarkdownLine.isPipeTableLine(lines[index]) {
            index += 1
        }
        return (headers, alignments, index)
    }

    /// Verify the source-preserving editor's rectangular subset using the
    /// renderer's column grammar and the blocks that take precedence over it.
    static func isEditableTable(_ lines: [String], columns: Int, following: ArraySlice<String>) -> Bool {
        guard let header = lines.first, !MarkdownLine.isBlockquote(header.trimmedMarkdownLine),
              !MarkdownLine.isIndentedCode(header), MarkdownFence.opening(in: header) == nil else { return false }
        let renderer = MarkdownRenderer()
        let trimmed = header.trimmedMarkdownLine
        if trimmed.hasPrefix("$$") || trimmed.hasPrefix("\\") {
            guard renderer.mathBlockContent(from: lines + following, startIndex: 0) == nil else { return false }
        }
        if trimmed.hasPrefix("[") {
            guard LinkReference.parse(lines + following, at: 0) == nil else { return false }
        }
        guard let shape = renderer.tableShape(from: lines, startIndex: 0), shape.end == lines.count,
              shape.headers.count == columns, shape.alignments.count == columns else { return false }
        return lines.dropFirst(2).allSatisfy { renderer.splitTableLine($0).count == columns }
    }

    private func tableBlock(from lines: [String], startIndex: Int, context: InlineContext? = nil) -> (html: String, nextIndex: Int)? {
        guard let shape = tableShape(from: lines, startIndex: startIndex) else { return nil }
        let (headers, alignments, index) = shape
        let rows = lines[(startIndex + 2)..<index].map { splitTableLine($0) }

        let headerHTML = headers.enumerated()
            .map { index, header in
                let style = alignments[safe: index]?.htmlAttribute ?? ""
                return "<th\(style)>\(inlineHTML(header.trimmingCharacters(in: .whitespaces), context: context))</th>"
            }
            .joined()
        let bodyHTML = rows
            .map { row in
                let cells = row.enumerated()
                    .map { index, cell in
                        let style = alignments[safe: index]?.htmlAttribute ?? ""
                        return "<td\(style)>\(inlineHTML(cell.trimmingCharacters(in: .whitespaces), context: context))</td>"
                    }
                    .joined()
                return "<tr>\(cells)</tr>"
            }
            .joined(separator: "\n")

        return (
            """
            <table>
            <thead><tr>\(headerHTML)</tr></thead>
            <tbody>
            \(bodyHTML)
            </tbody>
            </table>
            """,
            index
        )
    }

    private func blockquoteEnd(from lines: [String], startIndex: Int) -> Int {
        var index = startIndex
        while index < lines.count, MarkdownLine.isBlockquote(lines[index].trimmedMarkdownLine) { index += 1 }
        return index
    }

    private func quoteAlertKind(_ line: String) -> String? {
        let marker = line.trimmingCharacters(in: .whitespaces)
        return ["NOTE", "TIP", "IMPORTANT", "WARNING", "CAUTION"].first {
            marker.caseInsensitiveCompare("[!\($0)]") == .orderedSame
        }
    }

    private func blockquoteBlock(
        from lines: [String],
        startIndex: Int,
        context: InlineContext,
        lineOffset: Int = 0
    ) -> (html: String, nextIndex: Int) {
        let index = blockquoteEnd(from: lines, startIndex: startIndex)
        var quoteLines = lines[startIndex..<index].map { MarkdownLine.blockquoteContent($0.trimmedMarkdownLine) }

        // Quote content lines map 1:1 to the consumed source lines.
        let alertKind = quoteLines.first.flatMap(quoteAlertKind)
        if alertKind != nil { quoteLines.removeFirst() }
        let nestedMarkdown = quoteLines.joined(separator: "\n")
        let quote = renderBody(
            nestedMarkdown,
            outline: outlineForBody(nestedMarkdown, budget: context.budget),
            context: context,
            lineOffset: lineOffset + startIndex + (alertKind == nil ? 0 : 1)
        )

        if let alertKind {
            let title = context.config.alertLanguage.title(for: alertKind)
            return ("<div class=\"markdown-alert markdown-alert-\(alertKind.lowercased())\">\n"
                + "<p class=\"markdown-alert-title\">\(title)</p>\n\(quote)\n</div>", index)
        }
        return ("<blockquote>\n\(quote)\n</blockquote>", index)
    }

    private func listBlock(from lines: [String], startIndex: Int, context: InlineContext, lineOffset: Int = 0) -> (html: String, nextIndex: Int)? {
        guard parseListItem(lines[startIndex]) != nil else { return nil }

        let (items, index) = collectListItems(from: lines, startIndex: startIndex, lineOffset: lineOffset)

        let levels = nestingLevels(for: items)

        let built = buildList(items: items, levels: levels, start: 0, level: levels[0], context: context, lineOffset: lineOffset)
        // `built.next` is an index into `items`; map it back to a raw line index
        // so the body walk resumes correctly even when blank lines were absorbed.
        // When every item was consumed, resume at the line that ended collection.
        let nextIndex = built.next < items.count ? items[built.next].lineIndex : index
        return (built.html, nextIndex)
    }

    private func collectListItems(from lines: [String], startIndex: Int, lineOffset: Int = 0)
        -> (items: [ListItem], nextIndex: Int) {
        // Collect the run of list lines; indented continuation lines are included
        // so they can become nested child lists. A blank line does not terminate
        // the list as long as it is followed (after any run of blank lines) by
        // another list item — that keeps a loose, blank-line-separated list (e.g.
        // numbered points spaced apart) as one continuously numbered list rather
        // than restarting the count at each item. Each item records its absolute
        // source line (`lineOffset` keeps blockquote-nested lists absolute) and
        // its raw `lines` index (so `built.next` can map back to a source line).
        var items: [ListItem] = []
        var index = startIndex
        while index < lines.count {
            if var item = parseListItem(lines[index], sourceLine: lineOffset + index + 1, lineIndex: index) {
                index += 1
                let (continuation, next) = collectListItemContinuation(
                    from: lines,
                    startIndex: index,
                    contentIndent: item.contentIndent
                )
                item.continuation = continuation
                items.append(item)
                index = next
                continue
            }

            if lines[index].trimmedMarkdownLine.isEmpty {
                var lookahead = index + 1
                while lookahead < lines.count, lines[lookahead].trimmedMarkdownLine.isEmpty {
                    lookahead += 1
                }
                if lookahead < lines.count, parseListItem(lines[lookahead]) != nil {
                    index = lookahead
                    continue
                }
            }

            if !items.isEmpty, isStandaloneImageLine(lines[index]) {
                var continuation: [String] = []
                var lookahead = index
                while lookahead < lines.count {
                    let candidate = lines[lookahead]
                    if candidate.trimmedMarkdownLine.isEmpty {
                        continuation.append("")
                        lookahead += 1
                        continue
                    }
                    guard isStandaloneImageLine(candidate) else { break }
                    continuation.append(candidate)
                    lookahead += 1
                }

                if lookahead < lines.count,
                   let nextItem = parseListItem(lines[lookahead]),
                   nextItem.indent >= items[items.count - 1].indent {
                    items[items.count - 1].continuation.append(contentsOf: continuation)
                    index = lookahead
                    continue
                }
            }

            break
        }

        return (items, index)
    }

    /// Metadata pre-scans must not open fences or definitions inside code that
    /// the list renderer has already classified as literal. Blank those lines,
    /// preserving every source position and the existing root-level policies.
    private func metadataLines(from lines: [String], listContinuation: Bool = false, budget: MarkdownParsingBudget) -> [String] {
        guard budget.enter(lines: lines) else { return Array(repeating: "", count: lines.count) }
        defer { budget.leave() }
        var result = lines
        var index = 0
        while index < lines.count {
            if Task.isCancelled || budget.exhausted { break }
            if listContinuation, let code = indentedCodeBlock(from: lines, startIndex: index, renderContent: false) {
                for line in index..<code.nextIndex { result[line] = "" }
                index = code.nextIndex
                continue
            }
            if let fence = fencedCodeBlock(from: lines, startIndex: index, renderContent: false) {
                index = fence.nextIndex
                continue
            }
            if MarkdownLine.isBlockquote(lines[index].trimmedMarkdownLine) {
                let start = index
                var nested: [String] = []
                while index < lines.count, MarkdownLine.isBlockquote(lines[index].trimmedMarkdownLine) {
                    nested.append(MarkdownLine.blockquoteContent(lines[index].trimmedMarkdownLine))
                    index += 1
                }
                let masked = metadataLines(from: nested, budget: budget)
                for offset in nested.indices where !nested[offset].isEmpty && masked[offset].isEmpty {
                    result[start + offset] = ""
                }
                continue
            }
            if let code = indentedCodeBlock(from: lines, startIndex: index, renderContent: false) {
                index = code.nextIndex
                continue
            }
            if parseListItem(lines[index]) != nil {
                let collection = collectListItems(from: lines, startIndex: index)
                for item in collection.items where !item.continuation.isEmpty {
                    let body = stripListIndent(item.continuation, contentIndent: item.contentIndent).normalizedMarkdownLines
                    let masked = metadataLines(from: body, listContinuation: true, budget: budget)
                    for offset in body.indices where !body[offset].isEmpty && masked[offset].isEmpty {
                        result[item.lineIndex + 1 + offset] = ""
                    }
                }
                index = collection.nextIndex
                continue
            }
            index += 1
        }
        return result
    }

    private func outlineForBody(_ markdown: String, listContinuation: Bool = false, budget: MarkdownParsingBudget) -> [Heading] {
        let lines = metadataLines(from: markdown.normalizedMarkdownLines, listContinuation: listContinuation, budget: budget)
        return outlineBuilder.build(from: lines.joined(separator: "\n"))
    }

    /// Gathers block-content lines belonging to a list item. List-looking lines
    /// open children unless a block boundary has established code indentation.
    /// Structural whitespace is normalized in original columns; code contents
    /// and the number of source lines are preserved. A blank line is included
    /// only when a qualifying continuation follows it, so a blank that separates the item
    /// from a sibling is left for the caller's loose-list handling. A fenced
    /// code block opened inside the continuation is consumed through its closing
    /// fence — including any internally dedented lines — so code is never cut
    /// short. Returns container-indented lines and the index of the first line
    /// that does not belong to the item.
    private func collectListItemContinuation(
        from lines: [String],
        startIndex: Int,
        contentIndent: Int
    ) -> (lines: [String], nextIndex: Int) {
        func belongs(_ line: String, afterBlockBoundary: Bool) -> Bool {
            let indent = leadingIndentWidth(line)
            guard indent >= contentIndent else { return false }
            // Once code may start, its four columns take precedence over list
            // syntax. A literal task marker must never become a preview control.
            return (afterBlockBoundary && indent >= contentIndent + 4) || parseListItem(line) == nil
        }

        var continuation: [String] = []
        var index = startIndex
        var canStartCode = false // Indented code cannot interrupt the item's paragraph.

        while index < lines.count {
            let line = lines[index]

            if line.trimmedMarkdownLine.isEmpty {
                var lookahead = index + 1
                while lookahead < lines.count, lines[lookahead].trimmedMarkdownLine.isEmpty {
                    lookahead += 1
                }
                guard lookahead < lines.count, belongs(lines[lookahead], afterBlockBoundary: true) else { break }
                // The whole blank run has the same qualifying continuation.
                // Consume it once; rescanning its suffix from each empty line
                // makes a long run quadratic and repeats in metadata passes.
                continuation.append(contentsOf: repeatElement("", count: lookahead - index))
                canStartCode = true
                index = lookahead
                continue
            }

            guard belongs(line, afterBlockBoundary: canStartCode) else { break }
            let isCode = canStartCode && leadingIndentWidth(line) >= contentIndent + 4
            canStartCode = isCode
            if isCode {
                // Consume the container and code indentation in the ORIGINAL
                // columns. Re-parsing a partially consumed tab from column zero
                // would move the next tab stop and silently alter code whitespace.
                // The block renderer later removes these four explicit spaces;
                // all remaining code (including internal tabs) stays verbatim.
                continuation.append(String(repeating: " ", count: contentIndent + 4)
                    + dropIndentColumns(line, contentIndent + 4))
                index += 1
                continue
            }

            let indent = leadingIndentWidth(line)
            if let fence = MarkdownFence.opening(in: line) {
                // A real fence may have up to three extra structural columns.
                // Normalize those along with the container before preserving
                // its code; internally dedented fence lines remain supported.
                continuation.append(String(repeating: " ", count: contentIndent)
                    + dropIndentColumns(line, indent))
                index += 1
                while index < lines.count {
                    let fenceLine = lines[index]
                    continuation.append(String(repeating: " ", count: contentIndent)
                        + dropIndentColumns(fenceLine, indent))
                    index += 1
                    if fence.isClosed(by: fenceLine) {
                        canStartCode = true // A closed fence also ends the preceding block.
                        break
                    }
                }
            } else {
                // Rebase only structural indentation. Otherwise a remaining tab
                // could advance farther after the container columns disappear.
                continuation.append(String(repeating: " ", count: indent)
                    + dropIndentColumns(line, indent))
                index += 1
            }
        }

        return (continuation, index)
    }

    /// Remove the item's container columns, preserving code after a block
    /// boundary. Only the first line may need extra dedenting to continue the
    /// item's initial paragraph; applying that to the whole body would erase
    /// code after a later blank. Keep the common-indent bound for standalone
    /// image lines attached to an item by the list collector.
    private func stripListIndent(_ lines: [String], contentIndent: Int) -> String {
        let commonIndent = lines
            .filter { !$0.trimmedMarkdownLine.isEmpty }
            .map { leadingIndentWidth($0) }
            .min() ?? 0
        let startsNewBlock = lines.first?.trimmedMarkdownLine.isEmpty == true
        let minIndent = min(contentIndent, commonIndent)

        return lines.enumerated().map { index, line in
            if index == 0, !startsNewBlock, leadingIndentWidth(line) >= contentIndent + 4 {
                return dropIndentColumns(line, leadingIndentWidth(line))
            }
            return dropIndentColumns(line, minIndent)
        }.joined(separator: "\n")
    }

    /// Drops structural whitespace by columns, retaining the unused part of a tab.
    private func dropIndentColumns(_ line: String, _ columns: Int) -> String {
        MarkdownIndentation.dropping(line, columns: columns)
    }

    /// Derives each item's nesting level from indentation. A child list starts
    /// when its marker reaches the previous open item's content column: two
    /// spaces under `- `, three under `1. `, four under `10. `, etc. Consecutive
    /// siblings at the child indent stay on that child level because the nearest
    /// ancestor whose content column they still reach remains on the stack.
    private func nestingLevels(for items: [ListItem]) -> [Int] {
        struct OpenLevel {
            var contentIndent: Int
        }

        var stack: [OpenLevel] = []
        var levels: [Int] = []

        for item in items {
            let level: Int
            if let parentIndex = stack.lastIndex(where: { item.indent >= $0.contentIndent }) {
                level = parentIndex + 1
            } else {
                level = 0
            }

            if level < stack.count {
                stack.removeSubrange(level..<stack.count)
            }

            let openLevel = OpenLevel(contentIndent: item.contentIndent)
            if level == stack.count {
                stack.append(openLevel)
            } else {
                stack[level] = openLevel
            }

            levels.append(level)
        }

        return levels
    }

    /// Recursively builds a (possibly nested) `<ul>`/`<ol>` starting at `start`.
    /// Items at `level` are siblings; deeper items become child lists nested in
    /// the preceding sibling's `<li>`. A kind change at the same level ends the
    /// current list so the remaining items form a separate sibling list.
    /// Returns the HTML and the index of the first item not consumed.
    private func buildList(
        items: [ListItem],
        levels: [Int],
        start: Int,
        level: Int,
        context: InlineContext,
        lineOffset: Int
    ) -> (html: String, next: Int) {
        guard context.budget.enter(work: items.count - start) else { return ("", items.count) }
        defer { context.budget.leave() }
        let startNumber = items[start].number
        let isOrdered = startNumber != nil
        let tag = isOrdered ? "ol" : "ul"
        var listItems: [String] = []
        var hasTask = false
        var index = start

        while index < items.count {
            if Task.isCancelled || context.budget.exhausted { return ("", items.count) }
            if levels[index] < level { break }
            if levels[index] > level { break } // defensive: handled below

            let item = items[index]
            if (item.number != nil) != isOrdered { break }
            let checkbox: String
            if let checked = item.checked {
                hasTask = true
                // Enabled so a preview click can toggle it; the attribute names
                // the source line the click maps back to.
                checkbox = "<input type=\"checkbox\" data-md2-task-line=\"\(item.line)\"\(checked ? " checked" : "")> "
            } else {
                checkbox = ""
            }

            let itemText = LinkReference.parse([item.text], at: 0) == nil ? inlineHTML(item.text, context: context) : ""
            var content = "\(checkbox)\(itemText)"
            index += 1

            // Render any block content captured under the marker (paragraphs,
            // code blocks, tables, …) as the item's body. The nested render
            // shares `context` so footnotes/citations accumulate, and offsets to
            // the continuation's first source line to keep spans absolute.
            if !item.continuation.isEmpty {
                let dedented = stripListIndent(item.continuation, contentIndent: item.contentIndent)
                let body = renderBody(
                    dedented,
                    outline: outlineForBody(dedented, listContinuation: true, budget: context.budget),
                    context: context,
                    lineOffset: lineOffset + item.lineIndex + 1,
                    listContinuation: true
                )
                if !body.isEmpty {
                    content += "\n\(body)"
                }
            }

            // Attach any deeper items as nested child lists of this item.
            while index < items.count, levels[index] > level {
                let child = buildList(
                    items: items,
                    levels: levels,
                    start: index,
                    level: levels[index],
                    context: context,
                    lineOffset: lineOffset
                )
                content += "\n\(child.html)"
                index = child.next
            }

            // The item spans its own line through the last line of the last
            // item it consumed (its deepest, latest descendant) and that item's
            // continuation, so mode-switch anchoring can land inside a long
            // item and the preview gutter can number a multi-line one.
            let last = items[index - 1]
            let endLine = last.line + last.continuation.count
            var span = " data-md2-source-line=\"\(item.line)\""
            if endLine > item.line { span += " data-md2-source-end-line=\"\(endLine)\"" }
            listItems.append("<li\(span)>\(content)</li>")
        }

        let startAttribute = if let startNumber, startNumber != 1 { " start=\"\(startNumber)\"" } else { "" }
        let className = hasTask ? " class=\"task-list\"" : ""
        return ("<\(tag)\(startAttribute)\(className)>\n\(listItems.joined(separator: "\n"))\n</\(tag)>", index)
    }

    private func paragraphBlock(
        from lines: [String], startIndex: Int, context: InlineContext, lineOffset: Int = 0
    ) -> (html: String, nextIndex: Int) {
        let paragraphEnd = paragraphEnd(from: lines, startIndex: startIndex)
        let nextIndex = max(paragraphEnd, startIndex + 1)
        let body = paragraphHTML(Array(lines[startIndex..<paragraphEnd]), context: context, startLine: lineOffset + startIndex + 1)
        return ("<p>\(body)</p>", nextIndex)
    }

    private func paragraphEnd(from lines: [String], startIndex: Int) -> Int {
        var index = startIndex
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmedMarkdownLine
            if trimmed.isEmpty ||
                MarkdownLine.heading(in: line) != nil ||
                MarkdownLine.fenceMarker(in: line) != nil ||
                MarkdownLine.isHorizontalRule(line) ||
                (index + 1 < lines.count && MarkdownLine.setextHeadingLevel(in: lines[index + 1]) != nil) ||
                trimmed == "[TOC]" ||
                MarkdownLine.isBlockquote(trimmed) ||
                isFootnoteDefinitionLine(line) ||
                parseListItem(line) != nil ||
                mathBlockContent(from: lines, startIndex: index) != nil ||
                tableShape(from: lines, startIndex: index) != nil {
                break
            }
            index += 1
        }
        return index
    }

    private func paragraphHTML(_ lines: [String], context: InlineContext, startLine: Int) -> String {
        let source = lines.enumerated().map { index, line in
            let hasHardBreak = line.hasSuffix("  ") || line.hasSuffix("\\")
            let content: String

            if line.hasSuffix("\\") {
                content = String(line.dropLast()).trimmingCharacters(in: .whitespaces)
            } else {
                content = line.trimmingCharacters(in: .whitespaces)
            }

            // A soft line break (a newline mid-paragraph) renders as a visible
            // <br>, matching the editor's WYSIWYG expectation; only the
            // paragraph's final line — when it carries no explicit hard break —
            // omits the trailing break. Soft and hard breaks thus converge here.
            if index == lines.count - 1 && !hasHardBreak {
                return content
            }
            return "\(content)\n"
        }.joined()
        return inlineHTML(source, context: context, paragraphStartLine: startLine)
    }

    // MARK: Footnotes

    /// Walk the same containers as the block renderer. Definitions cannot
    /// interrupt paragraphs, and code/math/front matter never define links.
    private func collectLinkReferences(_ lines: [String], into definitions: inout [String: LinkReference],
                                       listContinuation: Bool = false, budget: MarkdownParsingBudget) {
        guard budget.enter(lines: lines) else { return }
        defer { budget.leave() }
        var index = 0
        while index < lines.count {
            if Task.isCancelled || budget.exhausted { break }
            let trimmed = lines[index].trimmedMarkdownLine
            if trimmed.isEmpty { index += 1; continue }
            if index == 0, let block = frontMatterBlock(from: lines, startIndex: index, renderContent: false) {
                index = block.nextIndex; continue
            }
            if listContinuation, let block = indentedCodeBlock(from: lines, startIndex: index, renderContent: false) {
                index = block.nextIndex; continue
            }
            if let block = fencedCodeBlock(from: lines, startIndex: index, renderContent: false) {
                index = block.nextIndex; continue
            }
            if MarkdownLine.isBlockquote(trimmed) {
                var nested: [String] = []
                while index < lines.count, MarkdownLine.isBlockquote(lines[index].trimmedMarkdownLine) {
                    nested.append(MarkdownLine.blockquoteContent(lines[index].trimmedMarkdownLine)); index += 1
                }
                // An alert marker is a block header, not the first paragraph.
                if let first = nested.first, ["NOTE", "TIP", "IMPORTANT", "WARNING", "CAUTION"].contains(where: { first == "[!\($0)]" }) {
                    nested[0] = ""
                }
                collectLinkReferences(nested, into: &definitions, budget: budget)
                continue
            }
            if let block = indentedCodeBlock(from: lines, startIndex: index, renderContent: false) {
                index = block.nextIndex; continue
            }
            if let block = mathBlockContent(from: lines, startIndex: index) {
                index = block.nextIndex; continue
            }
            if let definition = LinkReference.parse(lines, at: index) {
                let key = LinkReference.normalize(escapeHTML(definition.label))
                if definitions[key] == nil { definitions[key] = definition.reference }
                index = definition.next; continue
            }
            if let note = parseFootnoteDefinition(from: lines, startIndex: index) {
                index = note.nextIndex; continue
            }
            if let item = parseListItem(lines[index]) {
                collectLinkReferences([item.text], into: &definitions, budget: budget)
                let continuation = collectListItemContinuation(from: lines, startIndex: index + 1, contentIndent: item.contentIndent)
                collectLinkReferences(
                    stripListIndent(continuation.lines, contentIndent: item.contentIndent).normalizedMarkdownLines,
                    into: &definitions,
                    listContinuation: true,
                    budget: budget
                )
                index = continuation.nextIndex; continue
            }
            if let table = tableShape(from: lines, startIndex: index) {
                index = table.end; continue
            }
            if MarkdownLine.heading(in: lines[index]) != nil || MarkdownLine.isHorizontalRule(lines[index]) || trimmed == "[TOC]" {
                index += 1; continue
            }
            if index + 1 < lines.count, MarkdownLine.setextHeadingLevel(in: lines[index + 1]) != nil {
                index += 2; continue
            }
            index = max(index + 1, paragraphEnd(from: lines, startIndex: index))
        }
    }

    /// Whole-document pre-scan that records footnote definitions (`[^id]: text`)
    /// and their indented continuation lines, while skipping fenced/indented code
    /// and display-math blocks so footnote-like text inside them is never treated
    /// as a definition. Running this before rendering lets references that appear
    /// before their definition still resolve and be numbered correctly.
    private func collectFootnoteDefinitions(_ lines: [String], into context: FootnoteContext) {
        var index = 0
        while index < lines.count {
            if let fence = fencedCodeBlock(from: lines, startIndex: index, renderContent: false) {
                index = fence.nextIndex
                continue
            }
            if let code = indentedCodeBlock(from: lines, startIndex: index, renderContent: false) {
                index = code.nextIndex
                continue
            }
            if let math = mathBlock(from: lines, startIndex: index) {
                index = math.nextIndex
                continue
            }
            if let definition = parseFootnoteDefinition(from: lines, startIndex: index) {
                context.define(label: definition.label, content: definition.content, line: index + 1)
                index = definition.nextIndex
                continue
            }
            index += 1
        }
    }

    /// Consumes a footnote definition (and its continuation lines) during the body
    /// walk so it produces no in-place output; the content was already captured by
    /// ``collectFootnoteDefinitions``.
    private func footnoteDefinitionBlock(from lines: [String], startIndex: Int) -> Int? {
        guard let definition = parseFootnoteDefinition(from: lines, startIndex: startIndex) else {
            return nil
        }
        return definition.nextIndex
    }

    /// Parses a `[^id]: text` definition starting at `startIndex`, gathering any
    /// following indented continuation lines (blank lines are kept only when an
    /// indented line follows them). Up to three leading spaces are allowed so a
    /// 4-space-indented line is left to indented-code handling instead.
    private func parseFootnoteDefinition(
        from lines: [String],
        startIndex: Int
    ) -> (label: String, content: [String], nextIndex: Int)? {
        let line = lines[startIndex]
        guard let match = firstMatch(in: line, pattern: #"^ {0,3}\[\^([^\]\s]+)\]:[ \t]?(.*)$"#),
              let labelRange = Range(match.range(at: 1), in: line),
              let textRange = Range(match.range(at: 2), in: line) else {
            return nil
        }

        let label = String(line[labelRange])
        var content = [String(line[textRange])]
        var index = startIndex + 1

        while index < lines.count {
            let candidate = lines[index]
            if candidate.trimmedMarkdownLine.isEmpty {
                // A blank line continues the definition only if an indented line
                // follows; otherwise it ends the definition.
                var lookahead = index
                while lookahead < lines.count, lines[lookahead].trimmedMarkdownLine.isEmpty {
                    lookahead += 1
                }
                guard lookahead < lines.count, isIndentedContinuation(lines[lookahead]) else {
                    break
                }
                content.append("")
                index += 1
                continue
            }

            guard isIndentedContinuation(candidate) else { break }
            content.append(candidate.trimmedMarkdownLine)
            index += 1
        }

        return (label, content, index)
    }

    private func isFootnoteDefinitionLine(_ line: String) -> Bool {
        firstMatch(in: line, pattern: #"^ {0,3}\[\^([^\]\s]+)\]:"#) != nil
    }

    private func isIndentedContinuation(_ line: String) -> Bool {
        let prefix = line.unicodeScalars.prefix { $0 == " " || $0 == "\t" }
        return prefix.contains("\t") || prefix.filter { $0 == " " }.count >= 2
    }

    /// Builds the trailing footnotes section from the referenced definitions, in
    /// first-reference order, each with a back-reference link per reference site.
    /// Returns `nil` when no footnote was referenced.
    private func footnoteSectionHTML(_ context: FootnoteContext, inlineContext: InlineContext) -> String? {
        guard context.hasReferences else { return nil }

        let items = context.referencedLabels.map { label -> String in
            let base = context.anchorBase(for: label)
            let raw = (context.content(for: label) ?? [])
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            // Keep syntax settings and link definitions inside footnotes without
            // registering recursive footnote/citation references during iteration.
            let rendered = inlineHTML(raw, context: InlineContext(
                footnotes: FootnoteContext(), citations: CitationContext(entries: [:], style: .authorYear),
                crossReferences: inlineContext.crossReferences,
                references: inlineContext.references, config: inlineContext.config))

            let count = context.referenceCount(for: label)
            let backrefs = (1...max(count, 1)).map { occurrence -> String in
                let anchor = occurrence == 1 ? "fnref-\(base)" : "fnref-\(base)-\(occurrence)"
                return "<a class=\"footnote-backref\" href=\"#\(anchor)\" aria-label=\"Back to reference\">↩</a>"
            }.joined(separator: " ")

            // Footnote items map back to the definition's source line so the
            // footnotes section can anchor a mode switch like any other block.
            let sourceLine = context.definitionLine(for: label)
                .map { " data-md2-source-line=\"\($0)\"" } ?? ""
            return "<li id=\"fn-\(base)\"\(sourceLine)>\(rendered) \(backrefs)</li>"
        }.joined(separator: "\n")

        return """
        <section class="footnotes">
        <ol>
        \(items)
        </ol>
        </section>
        """
    }

    private func tableOfContents(_ outline: [Heading]) -> String {
        guard !outline.isEmpty else { return "<nav class=\"toc\"></nav>" }

        let items = outline.map { heading in
            """
            <a class="toc-level-\(heading.level)" href="#\(escapeAttribute(heading.id))">\(escapeHTML(heading.title))</a>
            """
        }.joined(separator: "\n")

        return "<nav class=\"toc\">\n\(items)\n</nav>"
    }

    /// Parses one source line as a list item. `sourceLine` is the absolute
    /// 1-based line number recorded on the item; `lineIndex` is its raw index
    /// in the `lines` array. Callers that only test whether a line is a list
    /// item can omit both.
    private func parseListItem(_ line: String, sourceLine: Int = 0, lineIndex: Int = 0) -> ListItem? {
        let trimmed = line.trimmedMarkdownLine
        let indent = leadingIndentWidth(line)

        if trimmed.hasScalarPrefix("- ") || trimmed.hasScalarPrefix("* ") || trimmed.hasScalarPrefix("+ ") {
            var text = trimmed.droppingScalars(2)
            var checked: Bool?

            if text.hasScalarPrefix("[x] ") || text.hasScalarPrefix("[X] ") {
                checked = true
                text = text.droppingScalars(4)
            } else if text.hasScalarPrefix("[ ] ") {
                checked = false
                text = text.droppingScalars(4)
            }

            return ListItem(
                number: nil,
                checked: checked,
                text: text,
                indent: indent,
                contentIndent: listContentIndent(after: line, markerIndent: indent, delimiterWidth: 1),
                line: sourceLine,
                lineIndex: lineIndex
            )
        }

        // Markdown and the editor both cap the marker at nine ASCII digits.
        // Scan the short prefix by scalar so a joining mark in the item text
        // cannot invalidate the boundary after the marker's whitespace.
        let scalars = trimmed.unicodeScalars
        var cursor = scalars.startIndex
        var digits = 0
        var number = 0
        while cursor < scalars.endIndex, (48...57).contains(scalars[cursor].value) {
            guard digits < 9 else { return nil }
            number = number * 10 + Int(scalars[cursor].value - 48)
            digits += 1
            scalars.formIndex(after: &cursor)
        }
        guard digits > 0, cursor < scalars.endIndex,
              scalars[cursor] == "." || scalars[cursor] == ")" else { return nil }
        scalars.formIndex(after: &cursor)
        let gapStart = cursor
        while cursor < scalars.endIndex, scalars[cursor] == " " || scalars[cursor] == "\t" {
            scalars.formIndex(after: &cursor)
        }
        guard cursor != gapStart, cursor < scalars.endIndex else { return nil }

        return ListItem(
            number: number,
            checked: nil,
            text: String(scalars[cursor...]),
            indent: indent,
            contentIndent: listContentIndent(after: line, markerIndent: indent, delimiterWidth: digits + 1),
            line: sourceLine,
            lineIndex: lineIndex
        )
    }

    private func isStandaloneImageLine(_ line: String) -> Bool {
        let trimmed = line.trimmedMarkdownLine
        return firstMatch(in: trimmed, pattern: #"^!\[[^\]]*\]\([^)]*\)(?:\{[^}]*\})?$"#) != nil
    }

    /// Column at which a list item's content begins: the marker indent, plus the
    /// marker delimiter width, plus the gap of spaces before the content. The gap
    /// is clamped to 1…4 — five or more spaces start an indented code block inside
    /// the item rather than widening the content column (CommonMark §5.2).
    private func listContentIndent(after line: String, markerIndent: Int, delimiterWidth: Int) -> Int {
        let rest = line.trimmingCharacters(in: .whitespaces).droppingScalars(delimiterWidth)
        return MarkdownIndentation.contentColumn(markerIndent: markerIndent, delimiterWidth: delimiterWidth, gap: rest)
    }

    /// Counts leading whitespace using four-column tab stops. Used to determine
    /// list-item nesting depth and the relative code indentation.
    private func leadingIndentWidth(_ line: String) -> Int {
        MarkdownIndentation.width(line)
    }

    private func tableAlignments(in line: String) -> [TableAlignment]? {
        let cells = splitTableLine(line)
        guard !cells.isEmpty else { return nil }

        var alignments: [TableAlignment] = []

        for cell in cells {
            let trimmed = cell.trimmingCharacters(in: .whitespaces)
            guard trimmed.range(of: #"^:?-+:?$"#, options: .regularExpression) != nil else {
                return nil
            }

            if trimmed.hasPrefix(":"), trimmed.hasSuffix(":") {
                alignments.append(.center)
            } else if trimmed.hasSuffix(":") {
                alignments.append(.right)
            } else {
                alignments.append(.left)
            }
        }

        return alignments
    }

    private func splitTableLine(_ line: String, sourceCells: ((String, Int) -> Void)? = nil) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        var offset = sourceCells == nil || trimmed.isEmpty ? 0 : (line as NSString).range(of: trimmed, options: .literal).location

        if trimmed.first == "|" {
            trimmed.removeFirst()
            offset += 1
        }

        if trimmed.last == "|" {
            trimmed.removeLast()
        }

        var cells: [String] = []
        var current = ""
        var isEscaped = false
        var activeBacktickCount = 0

        for character in trimmed {
            if isEscaped {
                current.append(character)
                isEscaped = false
                continue
            }

            if character == "\\" {
                current.append(character)
                isEscaped = true
                continue
            }

            if character == "`" {
                activeBacktickCount = activeBacktickCount == 0 ? 1 : 0
                current.append(character)
                continue
            }

            if character == "|", activeBacktickCount == 0 {
                if let sourceCells {
                    sourceCells(current, offset)
                    offset += current.utf16.count + 1
                }
                cells.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }

        sourceCells?(current, offset)
        cells.append(current)
        return cells
    }

    /// Renders inline Markdown by running an explicit, ordered pipeline of passes.
    /// The order is load-bearing: fragments that must survive HTML-escaping and the
    /// later passes (code, math, entities, autolinks, raw HTML, footnote anchors,
    /// images, and links) are swapped for placeholder tokens up front; the text is
    /// escaped once; emphasis then runs only over remaining Markdown text; finally
    /// the protected fragments are restored. Each pass is a named method below, so
    /// adding a new inline construct means inserting one entry at the right point
    /// in this list.
    ///
    /// The verbatim-span pass (code spans and both inline math forms) sits ahead of
    /// ``protectBackslashEscapes`` on purpose: the math delimiters (`$`, `\(`, `\)`)
    /// are built from backslash-escapable punctuation, so the escape pass would
    /// otherwise dismantle them before math ever saw them.
    private func inlineHTML(_ markdown: String, context: InlineContext? = nil, paragraphStartLine: Int? = nil,
                            trace: InlineSourceTrace? = nil) -> String {
        let protector = InlineProtector()
        var hasRawBlockHTML = false

        let pipeline: [(String) -> String] = [
            { protectVerbatimSpans($0, protector: protector, trace: trace) },
            { protectBackslashEscapes($0, protector: protector, trace: trace) },
            { protectHTMLEntities($0, protector: protector, trace: trace) },
            { protectAutolinks($0, protector: protector, trace: trace) },
            {
                let result = protectRawHTML($0, protector: protector, paragraphStartLine: paragraphStartLine, trace: trace)
                hasRawBlockHTML = result.hasRawBlockHTML
                return result.text
            },
            { applyFootnoteReferences($0, protector: protector, footnotes: context?.footnotes, trace: trace) },
            { applyCitations($0, protector: protector, citations: context?.citations, trace: trace) },
            { applyCrossReferences($0, protector: protector, crossReferences: context?.crossReferences, trace: trace) },
            { source in
                trace?.escapeHTML(in: source)
                return escapeHTML(source)
            },
            { renderImages($0, context: context, protector: protector, trace: trace) },
            { renderLinks($0, protector: protector, features: context?.config.inlineFeatures ?? .init(), trace: trace) },
            { renderReferenceLinks($0, context: context, protector: protector, trace: trace) },
            { protectBareAutolinks($0, protector: protector, trace: trace) },
            { renderOptionalInline($0, features: context?.config.inlineFeatures ?? .init(), trace: trace) },
            { renderEmphasis($0, trace: trace) }
        ]

        let transformed = pipeline.reduce(markdown) { text, pass in pass(text) }
        let withBreaks = if hasRawBlockHTML, let paragraphStartLine {
            sourceMappedBreaks(transformed, source: markdown, startLine: paragraphStartLine, protector: protector)
        } else {
            transformed.replacingOccurrences(of: "\n", with: "<br>")
        }
        return protector.restore(in: withBreaks)
    }

    /// WebKit may close the paragraph before an authored block tag. The next
    /// source line stays on its rendered break even if the following text is
    /// no longer inside the paragraph. Protected code/math can hide newlines.
    private func sourceMappedBreaks(_ text: String, source: String, startLine: Int, protector: InlineProtector) -> String {
        let newline = UInt8(ascii: "\n")
        var line = startLine
        var result = ""
        result.reserveCapacity(text.utf8.count)
        var start = text.startIndex
        while let end = text[start...].firstIndex(of: "\n") {
            let run = String(text[start..<end])
            let authored = protector.source(in: run)
            line += authored.utf8.count(where: { $0 == newline }) + 1
            result += "\(run)<br data-md2-source-next-line=\"\(line)\">"
            start = text.index(after: end)
        }
        let trailing = String(text[start...])
        let trailingBreaks = protector.source(in: trailing).utf8.count(where: { $0 == newline })
        // Some constructs, such as image resize attributes, discard source.
        // Preserve the layout without attaching an unproven source target.
        guard line - startLine + trailingBreaks == source.utf8.count(where: { $0 == newline }) else {
            return text.replacingOccurrences(of: "\n", with: "<br>")
        }
        result += trailing
        return result
    }

    /// Inline code spans `` `...` `` and inline math `$...$` / `\(...\)`, claimed
    /// by one reading-order scan (``VerbatimSpanScanner``) so the earliest opener
    /// owns its span and the content reaches its renderer verbatim: `$x$` inside
    /// `\(\text{$x$}\)` is TeX, not a nested span. Code content is escaped with
    /// newlines folded to spaces; math content is escaped TeX in a `math-inline`
    /// span. Each span is protected so later passes never reinterpret it.
    private func protectVerbatimSpans(_ text: String, protector: InlineProtector, trace: InlineSourceTrace? = nil) -> String {
        let spans = VerbatimSpanScanner.spans(in: text)
        guard !spans.isEmpty else { return text }

        // Span bounds are scalar indices; slicing the String keeps them exact.
        // The output always holds tokens, so it is never ASCII, and the slices'
        // inherited flags cost nothing (unlike `InlineProtector.resolveTokens`).
        var result = ""
        var edits: [(NSRange, String)] = []
        result.reserveCapacity(text.utf8.count)
        var cursor = text.startIndex
        for span in spans {
            result.append(contentsOf: text[cursor..<span.range.lowerBound])
            let protected = protectedFragment(for: span, in: text, protector: protector)
            result.append(protected)
            if let trace {
                let range = NSRange(span.range, in: text)
                trace.recordToken(range)
                if span.kind == .code { trace.recordCode(range) }
                edits.append((range, protected))
            }
            cursor = span.range.upperBound
        }
        result.append(contentsOf: text[cursor...])
        trace?.apply(edits, to: text)
        return result
    }

    private func protectedFragment(for span: VerbatimSpan, in text: String, protector: InlineProtector) -> String {
        let content = String(text[span.content])
        switch span.kind {
        case .code:
            var code = content.replacingOccurrences(of: "\n", with: " ")
            if code.hasPrefix(" "), code.hasSuffix(" "), code.contains(where: { $0 != " " }) {
                code = String(code.dropFirst().dropLast())
            }
            return protector.protect("<code>\(escapeHTML(code))</code>", source: escapeHTML(String(text[span.range])))
        case .dollarMath, .parenMath:
            let tex = escapeHTML(content)
            return protector.protect(
                "<span class=\"\(PreviewClass.math) \(PreviewClass.mathInline)\">\(tex)</span>",
                source: span.kind == .dollarMath ? "$\(tex)$" : "\\(\(tex)\\)"
            )
        }
    }

    /// Backslash-escaped punctuation (`\*`, `\_`, …); the escaped character is
    /// protected so it survives as a literal.
    private static let backslashEscapePattern = ##"\\([!"#$%&'()*+,\-./:;<=>?@\[\]\\^_`{|}~])"##

    private func protectBackslashEscapes(_ text: String, protector: InlineProtector, trace: InlineSourceTrace? = nil) -> String {
        replaceMatches(in: text, pattern: Self.backslashEscapePattern, trace: trace) { match, source in
            guard let escapedRange = Range(match.range(at: 1), in: source) else {
                return matchText(match, in: source)
            }

            trace?.recordToken(match.range)
            return protector.protect(escapeHTML(String(source[escapedRange])), source: escapeHTML(matchText(match, in: source)), literal: true)
        }
    }

    /// Pre-existing HTML entities (`&amp;`, `&#960;`, …), protected so the later
    /// `escapeHTML` pass does not double-escape the ampersand.
    private func protectHTMLEntities(_ text: String, protector: InlineProtector, trace: InlineSourceTrace? = nil) -> String {
        replaceMatches(in: text, pattern: #"&(?:#\d+|#[xX][0-9A-Fa-f]+|[A-Za-z][A-Za-z0-9]+);"#, trace: trace) { match, source in
            trace?.recordToken(match.range)
            return protector.protect(matchText(match, in: source), source: escapeHTML(matchText(match, in: source)), literal: true)
        }
    }

    /// Angle-bracket autolinks `<https://…>` / `<mailto:…>`, rendered to an anchor
    /// and protected. The destination index is built once per pass, so each
    /// autolink's "inside a link destination" check is a lookup instead of a
    /// backward scan over the preceding prefix.
    private func protectAutolinks(_ text: String, protector: InlineProtector, trace: InlineSourceTrace? = nil) -> String {
        let destinations = LinkDestinationIndex(scanning: text)
        return replaceMatches(in: text, pattern: #"<((?:https?|mailto):[^>\s]+)>"#, trace: trace) { match, source in
            guard let urlRange = Range(match.range(at: 1), in: source),
                  let wholeRange = Range(match.range, in: source),
                  !destinations.contains(wholeRange.lowerBound) else {
                return matchText(match, in: source)
            }

            let url = String(source[urlRange])
            trace?.recordToken(match.range, signature: url)
            let visible = escapeHTML(url)
            return protector.protect(
                "<a href=\"\(escapeAttribute(url))\">\(visible)</a>",
                source: "&lt;\(visible)&gt;"
            )
        }
    }

    /// Formatting HTML is rebuilt with inert attributes before it is protected.
    /// Everything outside this tag allowlist is escaped as visible source.
    private static let rawTagPattern = #"</?(?:(details|div|summary)|abbr|b|br|cite|code|del|em|i|img|kbd|mark|small|span|strong|sub|sup|u)(?:\s+[^<>]*)?/?>"#

    private func protectRawHTML(_ text: String, protector: InlineProtector,
                                paragraphStartLine: Int?, trace: InlineSourceTrace? = nil) -> (text: String, hasRawBlockHTML: Bool) {
        var line = paragraphStartLine
        var previousTag = text.startIndex
        var blockLines: [Int: Int] = [:]
        var hasRawBlockHTML = false
        let protected = replaceMatches(
            in: text,
            pattern: Self.rawTagPattern,
            trace: trace,
            prepare: { match, source in
                guard let currentLine = line, match.range(at: 1).location != NSNotFound else { return }
                hasRawBlockHTML = true
                guard let range = Range(match.range, in: source), !source[range].hasPrefix("</") else { return }
                // Earlier inline passes may have folded source breaks inside a
                // code or math token. Count the authored breaks between tags.
                let prefix = protector.source(in: String(source[previousTag..<range.lowerBound]))
                let tagLine = currentLine + prefix.utf8.count(where: { $0 == UInt8(ascii: "\n") })
                blockLines[match.range.location] = tagLine
                line = tagLine
                previousTag = range.lowerBound
            }
        ) { match, source in
            let tag = matchText(match, in: source)
            var sanitized = HTMLSafety.sanitizeTag(protector.restore(in: tag))
            trace?.recordToken(match.range, rawTag: sanitized, isBlock: match.range(at: 1).location != NSNotFound)
            if let tagLine = blockLines[match.range.location] {
                // WebKit ends the enclosing <p> before these tags. Attach the
                // source line after sanitizing, to the element that owns the text.
                sanitized = taggedWithSourceLines(sanitized, startLine: tagLine, endLine: tagLine)
            }
            return protector.protect(sanitized, source: escapeHTML(tag))
        }
        return (protected, hasRawBlockHTML)
    }

    /// Footnote references `[^id]`. Runs after code/HTML protection so footnote
    /// syntax inside inline code is never matched, and only ids that have a
    /// collected definition become links — others fall through as literal text.
    /// Rebuilds left-to-right so duplicate reference anchors follow reading order;
    /// each produced anchor is protected so HTML-escaping leaves it intact.
    private func applyFootnoteReferences(_ text: String, protector: InlineProtector, footnotes: FootnoteContext?,
                                         trace: InlineSourceTrace? = nil) -> String {
        guard let footnotes, footnotes.hasDefinitions,
              let regex = try? NSRegularExpression(pattern: #"\[\^([^\]\s]+)\]"#) else {
            return text
        }

        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: range)
        var rebuilt = ""
        var mapped: [(NSRange, String)] = []
        var cursor = text.startIndex

        for match in matches {
            guard let matchRange = Range(match.range, in: text) else { continue }
            rebuilt += text[cursor..<matchRange.lowerBound]

            if let labelRange = Range(match.range(at: 1), in: text),
               let reference = footnotes.registerReference(String(text[labelRange])) {
                let token = protector.protect(
                    "<sup class=\"footnote-ref\"><a id=\"\(reference.refAnchor)\" href=\"#\(reference.defAnchor)\">\(reference.number)</a></sup>",
                    source: escapeHTML(String(text[matchRange]))
                )
                rebuilt += token
                if let trace {
                    trace.recordToken(match.range)
                    mapped.append((match.range, token))
                }
            } else {
                rebuilt += text[matchRange]
            }

            cursor = matchRange.upperBound
        }

        rebuilt += text[cursor...]
        trace?.apply(mapped, to: text)
        return rebuilt
    }

    // MARK: Citations

    /// Citation pass (after footnotes, before HTML-escaping). Renders Pandoc-style
    /// `[@key]` parenthetical, `@key` in-text, `[-@key]` author-suppressed,
    /// `[@a; @b]` multiple, and `[@key, p. 42]` locator forms via `CitationContext`,
    /// protecting the produced HTML. Bare `@key` is recognized only when its key
    /// has a bibliography entry and the `@` does not follow a word character (so an
    /// email local part is never a citation).
    private func applyCitations(_ text: String, protector: InlineProtector, citations: CitationContext?,
                                trace: InlineSourceTrace? = nil) -> String {
        // Both forms (bracketed `[@…]` and bare `@key`) are matched in one pass and
        // rebuilt left-to-right — like `applyFootnoteReferences` and unlike the
        // reversed `replaceMatches` — so keys register in true first-citation order
        // (which numeric numbering and bibliography ordering depend on). Bare `@key`
        // is recognized only at a non-word boundary (not after a word char, `@`, or
        // `/`), so an email local part is never a citation.
        guard let citations,
              let regex = try? NSRegularExpression(
                pattern: #"(\[[^\[\]]*@[^\[\]]+\])|(?<![\w@/])@[A-Za-z0-9_][A-Za-z0-9_:\-]*"#
              ) else {
            return text
        }

        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: range)
        guard !matches.isEmpty else { return text }

        var rebuilt = ""
        var mapped: [(NSRange, String)] = []
        var cursor = text.startIndex
        for match in matches {
            guard let matchRange = Range(match.range, in: text) else { continue }
            rebuilt += text[cursor..<matchRange.lowerBound]
            let whole = String(text[matchRange])

            let replacement: String
            if match.range(at: 1).location != NSNotFound {
                // Bracketed citation; the interior is `whole` without `[` and `]`.
                let inner = String(whole.dropFirst().dropLast())
                replacement = renderBracketedCitation(inner, citations: citations, protector: protector) ?? whole
            } else {
                // Bare in-text citation `@key`; render only when the key is known.
                let key = String(whole.dropFirst())
                if citations.register(key) {
                    let item = CitationItem(key: key, suppressAuthor: false, locator: nil)
                    replacement = protector.protect(
                        "<span class=\"citation\">\(escapeHTML(citations.renderInText(item)))</span>",
                        source: escapeHTML(whole)
                    )
                } else {
                    replacement = whole
                }
            }
            rebuilt += replacement
            if let trace, replacement != whole {
                trace.recordToken(match.range)
                mapped.append((match.range, replacement))
            }
            cursor = matchRange.upperBound
        }
        rebuilt += text[cursor...]
        trace?.apply(mapped, to: text)
        return rebuilt
    }

    /// Renders the interior of a bracketed citation. Returns nil when the interior
    /// does not parse as citation items (so the `[…]` is left literal); raw key
    /// text when no item matches a bibliography entry (graceful fallback); or a
    /// protected, formatted citation span otherwise.
    private func renderBracketedCitation(_ inner: String, citations: CitationContext, protector: InlineProtector) -> String? {
        let items = parseCitationItems(inner)
        guard !items.isEmpty else { return nil }

        let known = items.contains { citations.entries[$0.key] != nil }
        guard known else {
            // No matching entry (unknown key or no bibliography loaded): show the
            // raw key(s) as plain text, dropping the `[@ ]` syntax.
            return items.map { $0.key }.joined(separator: "; ")
        }

        for item in items where citations.entries[item.key] != nil {
            citations.register(item.key)
        }
        let display = citations.renderParenthetical(items)
        return protector.protect("<span class=\"citation\">\(escapeHTML(display))</span>", source: escapeHTML("[\(inner)]"))
    }

    /// Parses the interior of `[ … ]` into citation items, splitting multiple
    /// citations on `;` and reading each item's author-suppression `-`, key, and
    /// optional locator. Returns an empty array when nothing parses.
    private func parseCitationItems(_ inner: String) -> [CitationItem] {
        inner.split(separator: ";").map(String.init).compactMap { part -> CitationItem? in
            let segment = part.trimmingCharacters(in: .whitespaces)
            guard let match = firstMatch(in: segment, pattern: #"^(-)?@([A-Za-z0-9_][A-Za-z0-9_:.\-]*)(?:,\s*(.+))?$"#),
                  let key = capture(match, 2, in: segment) else {
                return nil
            }
            let suppress = match.range(at: 1).location != NSNotFound
            let locator = capture(match, 3, in: segment)
            return CitationItem(key: key, suppressAuthor: suppress, locator: locator)
        }
    }

    /// The bibliography section, emitted when at least one citation was rendered
    /// against a loaded bibliography. Entries are ordered by `CitationContext`
    /// (alphabetical for author-year, citation order for numeric); a numbered
    /// style uses an `<ol>` so the list markers match the `[n]` citations.
    private func bibliographySectionHTML(_ citations: CitationContext) -> String? {
        guard citations.hasCitations, citations.hasBibliography else { return nil }
        let entries = citations.bibliographyEntries()
        guard !entries.isEmpty else { return nil }

        let listTag = citations.style == .numeric ? "ol" : "ul"
        let items = entries.map { entry in
            "<li id=\"bib-\(escapeAttribute(entry.key))\">\(formatBibliographyEntry(entry, citations: citations))</li>"
        }.joined(separator: "\n")

        return """
        <section class="bibliography">
        <\(listTag) class="bibliography-list">
        \(items)
        </\(listTag)>
        </section>
        """
    }

    /// Formats one bibliography entry: authors, year, italic title, then the
    /// container (journal/booktitle) and publisher when present. All fields are
    /// HTML-escaped; an entry with no usable fields falls back to its key.
    private func formatBibliographyEntry(_ entry: BibEntry, citations: CitationContext) -> String {
        var parts: [String] = []
        let authors = citations.fullAuthorList(entry)
        if !authors.isEmpty { parts.append(escapeHTML(authors)) }
        if let year = entry.year { parts.append("(\(escapeHTML(year)))") }
        if let title = entry.title { parts.append("<em>\(escapeHTML(title))</em>") }
        if let journal = entry.journal {
            parts.append(escapeHTML(journal))
        } else if let booktitle = entry.booktitle {
            parts.append("In \(escapeHTML(booktitle))")
        }
        if let publisher = entry.publisher { parts.append(escapeHTML(publisher)) }
        return parts.isEmpty ? escapeHTML(entry.key) : parts.joined(separator: ". ") + "."
    }

    // MARK: Cross-references

    /// Cross-reference pass (after citations, before HTML-escaping). Each
    /// `\ref{label}` becomes a protected provisional anchor that `render`
    /// resolves once the whole document is numbered, so a reference may precede
    /// its target or point into any container; a label that names no element
    /// renders as its literal text.
    private func applyCrossReferences(_ text: String, protector: InlineProtector, crossReferences: CrossReferenceContext?,
                                      trace: InlineSourceTrace? = nil) -> String {
        guard let crossReferences, text.contains(#"\ref{"#) else { return text }
        return replaceMatches(in: text, pattern: #"\\ref\{([^}]+)\}"#, trace: trace) { match, source in
            // A label holding an earlier pass's token (code, an entity, an escape)
            // can name no element, and its literal must restore through this
            // protector, so it stays in the text.
            guard let label = capture(match, 1, in: source),
                  !label.unicodeScalars.contains(InlineProtector.sentinelScalar) else {
                return matchText(match, in: source)
            }
            let literal = escapeHTML(matchText(match, in: source))
            // The literal skips the remaining passes, so it applies the
            // paragraph's soft line break itself.
            let anchor = crossReferences.provisionalAnchor(
                for: label,
                literal: literal.replacingOccurrences(of: "\n", with: "<br>")
            )
            trace?.recordToken(match.range)
            return protector.protect(anchor, source: literal)
        }
    }

    /// A line that is solely a labeled figure image renders as a block-level
    /// `<figure>` (rather than wrapped in a `<p>`); the inline pass produces the
    /// figure markup with its numbered caption.
    private func figureBlock(from lines: [String], startIndex: Int, context: InlineContext) -> (html: String, nextIndex: Int)? {
        let trimmed = lines[startIndex].trimmedMarkdownLine
        guard firstMatch(in: trimmed, pattern: #"^!\[[^\]]*\]\(\S+?(?:\s+&quot;.+?&quot;)?\)\{[^}]*#fig:[^}]*\}$"#) != nil
            || firstMatch(in: trimmed, pattern: #"^!\[[^\]]*\]\([^)]*\)\{[^}]*#fig:[^}]*\}$"#) != nil else {
            return nil
        }
        return (inlineHTML(trimmed, context: context), startIndex + 1)
    }

    /// The `fig:…` id inside an image attribute block, e.g. `#fig:flow` → `fig:flow`.
    private func figureLabel(in attributes: String) -> String? {
        firstCapture(in: attributes, pattern: #"#(fig:[A-Za-z0-9_.\-]+)"#)
    }

    /// Parses a Pandoc-style table caption line `: caption {#tbl:label}`,
    /// returning the caption text and label.
    private func parseTableCaption(_ line: String) -> (caption: String, label: String)? {
        guard let match = firstMatch(in: line, pattern: #"^\s*:\s+(.+?)\s*\{#(tbl:[A-Za-z0-9_.\-]+)\}\s*$"#),
              let caption = capture(match, 1, in: line),
              let label = capture(match, 2, in: line) else {
            return nil
        }
        return (caption, label)
    }

    /// Injects an id and a numbered `<caption>` into a rendered table so it is
    /// labeled and cross-referenceable.
    private func tableWithCaption(_ tableHTML: String, number: String, caption: String, label: String, context: InlineContext) -> String {
        let renderedCaption = inlineHTML(caption, context: context)
        let captionTag = "<caption class=\"tbl-caption\">Table \(number): \(renderedCaption)</caption>"
        let opening = "<table>"
        guard tableHTML.hasPrefix(opening) else { return tableHTML }
        return "<table id=\"\(escapeAttribute(label))\">\n\(captionTag)" + tableHTML.dropFirst(opening.count)
    }

    /// Bold/italic/strikethrough in precedence order (triple before double before
    /// single, for both `*` and `_`, plus `~~`). Runs on already-escaped text.
    private static let strikePattern = #"~~(.+?)~~"#

    private func renderEmphasis(_ text: String, trace: InlineSourceTrace? = nil) -> String {
        var text = text

        text = replaceMatches(in: text, pattern: #"\*\*\*(.+?)\*\*\*"#, trace: trace) { match, source in
            guard let range = Range(match.range(at: 1), in: source) else { return matchText(match, in: source) }
            trace?.retain(match.range(at: 1), replacing: match.range, prefix: "<strong><em>", suffix: "</em></strong>")
            return "<strong><em>\(source[range])</em></strong>"
        }

        text = replaceMatches(in: text, pattern: #"___(.+?)___"#, trace: trace) { match, source in
            guard let range = Range(match.range(at: 1), in: source) else { return matchText(match, in: source) }
            trace?.retain(match.range(at: 1), replacing: match.range, prefix: "<strong><em>", suffix: "</em></strong>")
            return "<strong><em>\(source[range])</em></strong>"
        }

        text = replaceMatches(in: text, pattern: Self.strikePattern) { match, source in
            guard let range = Range(match.range(at: 1), in: source) else { return matchText(match, in: source) }
            trace?.recordStrike(match.range)
            return "<del>\(source[range])</del>"
        }

        text = replaceMatches(in: text, pattern: #"\*\*(.+?)\*\*"#) { match, source in
            guard let range = Range(match.range(at: 1), in: source) else { return matchText(match, in: source) }
            return "<strong>\(source[range])</strong>"
        }

        text = replaceMatches(in: text, pattern: #"__(.+?)__"#) { match, source in
            guard let range = Range(match.range(at: 1), in: source) else { return matchText(match, in: source) }
            return "<strong>\(source[range])</strong>"
        }

        text = replaceMatches(in: text, pattern: #"(?<!\*)\*(?!\s)(.+?)(?<!\s)\*(?!\*)"#) { match, source in
            guard let range = Range(match.range(at: 1), in: source) else { return matchText(match, in: source) }
            return "<em>\(source[range])</em>"
        }

        text = replaceMatches(in: text, pattern: #"(?<!_)_(?!\s)(.+?)(?<!\s)_(?!_)"#) { match, source in
            guard let range = Range(match.range(at: 1), in: source) else { return matchText(match, in: source) }
            return "<em>\(source[range])</em>"
        }

        return text
    }

    /// Inline images `![alt](src "title")`, optionally followed by a Pandoc-style
    /// attribute block `{width=480}` / `{width=320 height=180}` / `{#fig:label}`.
    /// Explicit sizes win over dimensions inferred from the URL; both-dimension
    /// sizes reserve layout space through `.image-frame`. An image carrying a
    /// `#fig:label` id becomes a numbered, captioned `<figure>`.
    private func renderImages(_ text: String, context: InlineContext? = nil, protector: InlineProtector,
                              trace: InlineSourceTrace? = nil) -> String {
        var figureNumbers: [Int: String] = [:]
        return replaceMatches(
            in: text,
            pattern: #"!\[([^\]]*)\]\((&lt;.+?&gt;|\S+?)(?:\s+&quot;(.+?)&quot;)?\)(?:\{([^}]*)\})?"#,
            linkCandidates: true,
            trace: trace,
            prepare: { match, source in
                guard let context,
                      match.range(at: 4).location != NSNotFound,
                      let attrRange = Range(match.range(at: 4), in: source),
                      let label = self.figureLabel(in: String(source[attrRange])) else { return }
                figureNumbers[match.range.location] = context.crossReferences.assignFigure(label: label)
            }
        ) { match, source in
            guard let altRange = Range(match.range(at: 1), in: source),
                  let srcRange = Range(match.range(at: 2), in: source) else {
                return matchText(match, in: source)
            }

            let alt = String(source[altRange])
            let authoredSource = String(source[srcRange])
            // As for ordinary links, angle brackets delimit paths containing
            // spaces. They are syntax and must not reach the image URL.
            let src = authoredSource.hasPrefix("&lt;") && authoredSource.hasSuffix("&gt;")
                ? String(authoredSource.dropFirst(4).dropLast(4)) : authoredSource
            let destination = protector.restore(in: src)
            guard HTMLSafety.isSafeURL(destination) else {
                trace?.recordToken(match.range, editable: match.range(at: 1), signature: "inert image:" + destination)
                trace?.retain(match.range(at: 1), replacing: match.range)
                return alt
            }

            // `alt` and `title` are attribute values: protected code, math and
            // raw HTML keep their authored spelling there instead of splicing
            // renderer markup into the attribute.
            let title: String
            if match.range(at: 3).location != NSNotFound, let titleRange = Range(match.range(at: 3), in: source) {
                title = " title=\"\(protector.attributeText(in: String(source[titleRange])))\""
            } else {
                title = ""
            }

            // An optional `{…}` block immediately after the image. A block that
            // names width/height or a `#fig:` id is consumed; any other `{…}` is
            // preserved as literal text so unrelated braces after an image survive.
            var explicit: (width: Int?, height: Int?) = (nil, nil)
            var figLabel: String?
            var attributeBlock = ""
            var trailing = ""
            if match.range(at: 4).location != NSNotFound, let attrRange = Range(match.range(at: 4), in: source) {
                let attrText = String(source[attrRange])
                attributeBlock = "{\(attrText)}"
                figLabel = self.figureLabel(in: attrText)
                if self.looksLikeSizeAttributes(attrText) {
                    explicit = self.parseSizeAttributes(attrText)
                }
                if figLabel == nil, !self.looksLikeSizeAttributes(attrText) {
                    trailing = attributeBlock
                }
            }

            let altText = protector.attributeText(in: alt)
            func img(_ extra: String) -> String {
                "<img src=\"\(src)\" alt=\"\(altText)\"\(title)\(extra)>"
            }

            // The image element, sized from explicit attributes or the URL.
            let imageHTML: String
            if let width = explicit.width, let height = explicit.height {
                imageHTML = self.imageFrame(width: width, height: height, image: img(" width=\"\(width)\" height=\"\(height)\""))
            } else if let width = explicit.width {
                // Width only: the base `img` CSS keeps `height: auto`, so the
                // intrinsic aspect ratio is preserved and the image is not stretched.
                imageHTML = img(" width=\"\(width)\"")
            } else if let height = explicit.height {
                // Height only is rare and the base `height: auto` would override a
                // bare attribute, so pin it through an inline style instead.
                imageHTML = img(" style=\"height:\(height)px;\"")
            } else if let dimensions = self.imageDimensions(from: src) {
                imageHTML = self.imageFrame(
                    width: dimensions.width,
                    height: dimensions.height,
                    image: img(" width=\"\(dimensions.width)\" height=\"\(dimensions.height)\"")
                )
            } else {
                imageHTML = img("")
            }

            // The source stops at `)`. A consumed `{…}` block drops keys it does
            // not know, and the resolver expands an entry's source together with
            // its fragment, so a token DAG hidden in a dropped key must not
            // reach the source either.
            let syntax = String(self.matchText(match, in: source).dropLast(attributeBlock.count))

            // A `#fig:label` (with an active context to number it) becomes a
            // captioned, numbered figure; the caption renders simple inline markup
            // while the image attributes stay inert plain text.
            if let figLabel, let context {
                let number = figureNumbers[match.range.location]
                    ?? context.crossReferences.assignFigure(label: figLabel)
                trace?.recordToken(match.range, editable: match.range(at: 1), signature: "figure:" + destination,
                                   isBlock: true)
                let caption = self.renderEscapedInlineContent(alt, protector: protector, trace: trace?.child(match.range(at: 1)))
                return protector.protect(
                    "<figure class=\"figure\" id=\"\(self.escapeAttribute(figLabel))\">"
                        + imageHTML
                        + "<figcaption class=\"fig-caption\">Figure \(number): \(caption)</figcaption></figure>",
                    source: syntax
                )
            }

            let protected = protector.protect(imageHTML, source: syntax)
            trace?.recordWithLiteralSuffix(match.range, token: protected, suffix: trailing, signature: "image:" + destination)
            return protected + trailing
        }
    }

    /// Wraps a sized image in the layout-reserving frame: the span fixes the
    /// width and aspect ratio so the browser holds space before the image loads.
    private func imageFrame(width: Int, height: Int, image: String) -> String {
        "<span class=\"image-frame\" style=\"width: \(width)px; aspect-ratio: \(width) / \(height);\">\(image)</span>"
    }

    /// Whether a trailing `{…}` block names an image size attribute (`width=` or
    /// `height=`). Only such blocks are consumed as size specs.
    private func looksLikeSizeAttributes(_ attributes: String) -> Bool {
        firstMatch(in: attributes, pattern: #"(?i)(?:^|[\s,;])(?:width|height)\s*="#) != nil
    }

    /// Parses numeric `width`/`height` pixel values from a size block. Non-numeric
    /// or out-of-range values yield `nil` for that dimension, so an invalid
    /// attribute is ignored while the base image still renders.
    private func parseSizeAttributes(_ attributes: String) -> (width: Int?, height: Int?) {
        (width: sizeValue(named: "width", in: attributes),
         height: sizeValue(named: "height", in: attributes))
    }

    private func sizeValue(named name: String, in attributes: String) -> Int? {
        guard let match = firstMatch(in: attributes, pattern: "(?i)\\b\(name)\\s*=\\s*(\\d{1,5})\\b"),
              let range = Range(match.range(at: 1), in: attributes),
              let value = Int(attributes[range]),
              (1...10000).contains(value) else {
            return nil
        }
        return value
    }

    /// Inline links `[label](href "title")`. Angle-bracket destinations may
    /// contain spaces (`[label](<local path>)`); the brackets delimit the
    /// destination and are not part of the resulting href. Links whose scheme
    /// could execute script are dropped, keeping the label as inert text.
    private func renderLinks(_ text: String, protector: InlineProtector, features: InlineFeatures = .init(),
                             trace: InlineSourceTrace? = nil) -> String {
        replaceMatches(
            in: text,
            pattern: MarkdownLinkSyntax.inlineLinkPattern(input: .protectedEscapes),
            linkCandidates: true,
            trace: trace
        ) { match, source in
            guard let labelRange = Range(match.range(at: 1), in: source) else {
                return matchText(match, in: source)
            }

            // Drop links whose scheme could execute script (javascript:, etc.),
            // keeping the visible label as inert text so the content survives.
            let hrefRange = match.range(at: 2).location != NSNotFound
                ? match.range(at: 2)
                : match.range(at: 3)
            guard let hrefRange = Range(hrefRange, in: source) else {
                return matchText(match, in: source)
            }
            let href = String(source[hrefRange])
            let destination = protector.restore(in: href)
            let label = match.range(at: 1)
            guard HTMLSafety.isSafeURL(destination) else {
                trace?.recordToken(match.range, editable: label, signature: "inert link:" + destination)
                trace?.retain(label, replacing: match.range)
                return String(source[labelRange])
            }

            let title: String
            if match.range(at: 4).location != NSNotFound, let titleRange = Range(match.range(at: 4), in: source) {
                title = " title=\"\(protector.attributeText(in: String(source[titleRange])))\""
            } else {
                title = ""
            }

            trace?.recordToken(match.range, editable: label, signature: "link:" + destination + title)
            let labelTrace = trace?.child(label)
            let content = self.renderEscapedInlineContent(
                renderOptionalInline(String(source[labelRange]), features: features, trace: labelTrace),
                protector: protector, trace: labelTrace)
            return protector.protect("<a href=\"\(href)\"\(title)>\(content)</a>", source: self.matchText(match, in: source))
        }
    }

    /// Renders the small inline subset used inside link labels and figure captions.
    /// Input has already passed through `escapeHTML`, so generated links can be
    /// protected before emphasis runs and their `href` attributes stay untouched.
    private func renderEscapedInlineContent(_ text: String, protector: InlineProtector,
                                           trace: InlineSourceTrace? = nil) -> String {
        renderEmphasis(renderLinks(text, protector: protector, trace: trace), trace: trace)
    }

    /// Reference links `[label][key]` / `[label][]` / `[label]`. This pass rebuilds
    /// manually rather than through ``replaceMatches``: it pairs brackets once and
    /// walks left-to-right so definition lookup, image handling, and the
    /// not-a-link fallback can share one cursor.
    private func renderReferenceLinks(_ text: String, context: InlineContext?, protector: InlineProtector,
                                      trace: InlineSourceTrace? = nil) -> String {
        guard let context, !context.references.isEmpty else { return text }
        // Pair brackets once, including nested link text, instead of repeatedly
        // rescanning an unfinished run of opening brackets. Brackets are read
        // as scalars: a combining mark after `[`, or a prepended mark before
        // it, joins it into a larger grapheme.
        let scalars = text.unicodeScalars
        var stack: [String.Index] = []
        var closes: [String.Index: String.Index] = [:]
        for index in scalars.indices {
            if scalars[index] == "[" { stack.append(index) }
            if scalars[index] == "]", let start = stack.popLast() { closes[start] = index }
        }
        var result = ""
        var mapped: [(NSRange, String)] = []
        var cursor = scalars.startIndex
        while cursor < scalars.endIndex {
            let image = scalars[cursor] == "!" && scalars.index(after: cursor) < scalars.endIndex && scalars[scalars.index(after: cursor)] == "["
            let opening = image ? scalars.index(after: cursor) : cursor
            guard scalars[opening] == "[", let close = closes[opening] else {
                result.unicodeScalars.append(scalars[cursor]); cursor = scalars.index(after: cursor); continue
            }
            let label = String(scalars[scalars.index(after: opening)..<close])
            var key = label
            var explicitKey = false
            var end = scalars.index(after: close)
            if end < scalars.endIndex, scalars[end] == "[", let keyEnd = closes[end] {
                let explicit = String(scalars[scalars.index(after: end)..<keyEnd])
                key = explicit.isEmpty ? label : explicit
                explicitKey = !explicit.isEmpty
                end = scalars.index(after: keyEnd)
            }
            let originalKey = protector.source(in: key)
            let originalLabel = protector.source(in: label)
            // Reserved markers (`[!NOTE]`, `[^id]`, `[@key]`) are typed text, so
            // test the tokenized spelling: a leading construct such as an image
            // (`[![badge](b.svg)][ci]`) is never mistaken for one.
            guard !LinkReference.isReserved(label), !LinkReference.isReserved(key),
                  HTMLSafety.decodeEntities(originalKey).unicodeScalars.count <= 999,
                  let reference = context.references[LinkReference.normalize(originalKey)],
                  !protector.restore(in: label).contains("<a ") else {
                result.unicodeScalars.append(scalars[cursor]); cursor = scalars.index(after: cursor); continue
            }
            let title = reference.title.map { " title=\"\(escapeAttribute($0))\"" } ?? ""
            let labelRange = trace == nil ? NSRange() : NSRange(scalars.index(after: opening)..<close, in: text)
            let labelTrace = image ? nil : trace?.child(labelRange)
            let content = renderEmphasis(renderOptionalInline(label, features: context.config.inlineFeatures, trace: labelTrace),
                                         trace: labelTrace)
            let authored = String(scalars[cursor..<end])
            // Restore the definition destination before the safety check: an
            // authored token in the definition must not reach href/src as
            // renderer markup.
            let destination = protector.restore(in: reference.destination)
            let output: String
            if !HTMLSafety.isSafeURL(destination) {
                output = protector.protect(image ? escapeHTML(HTMLSafety.decodeEntities(originalLabel)) : content, source: authored)
            } else if image {
                let alt = protector.attributeText(in: label)
                output = protector.protect("<img src=\"\(escapeAttribute(destination))\" alt=\"\(alt)\"\(title)>", source: authored)
            } else {
                output = protector.protect("<a href=\"\(escapeAttribute(destination))\"\(title)>\(content)</a>", source: authored)
            }
            result += output
            if let trace {
                let whole = NSRange(cursor..<end, in: text)
                trace.recordToken(whole, editable: explicitKey && !image ? labelRange : nil,
                                  signature: (image ? "reference image:" : "reference:") + originalKey + ":" + destination + title)
                mapped.append((whole, output))
            }
            cursor = end
        }
        trace?.apply(mapped, to: text)
        return result
    }

    private func renderOptionalInline(_ source: String, features: InlineFeatures, trace: InlineSourceTrace? = nil) -> String {
        var text = source
        let patterns: [(Bool, String, String)] = [
            (features.highlight, #"(?<!=)==(?![=\s])(.+?)(?<![=\s])==(?!=)"#, "mark"),
            (features.superscript, #"(?<!\^)\^(?![\^\s])((?:\\ |[^\s^])+?)\^(?!\^)"#, "sup"),
            (features.subscriptEnabled, #"(?<!~)~(?![~\s])((?:\\ |[^\s~\x{3000}-\x{303F}\x{FF00}-\x{FF65}])+?)~(?!~)"#, "sub")
        ]
        for (enabled, pattern, tag) in patterns where enabled {
            text = replaceMatches(in: text, pattern: pattern, trace: trace) { match, source in
                guard let range = Range(match.range(at: 1), in: source) else { return matchText(match, in: source) }
                let content = String(source[range]).replacingOccurrences(of: "\\ ", with: " ")
                trace?.retain(match.range(at: 1), replacing: match.range, prefix: "<\(tag)>", suffix: "</\(tag)>",
                              shrinkingEscapedSpacesIn: String(source[range]))
                return "<\(tag)>\(content)</\(tag)>"
            }
        }
        return text
    }

    /// Characters that are valid left boundaries for a bare URL; most also
    /// terminate its body (see `bareURLBodyTerminators`). CJK/typographic
    /// punctuation (including full-width, vertical and small forms), and
    /// invisible format characters that ICU does not treat as `\s` and that
    /// never belong in a URL: the zero-width space, soft hyphen, word joiner,
    /// zero-width no-break space (BOM), and the bidi marks and isolates that
    /// wrap URLs in right-to-left text. ZWNJ/ZWJ (IDNA context joiners, emoji
    /// sequences) and the bidi embedding/override controls stay outside. The
    /// set contains no ASCII characters, so it is safe inside a regex class.
    /// Module-internal so `boundaryConstantMatchesSampleTable` can compare it;
    /// not public API.
    static let bareURLBoundaryCharacters: String = {
        let characters =
            "·–—‘’‚‛“”…、。〃〈〉《》「」『』【】〔〕〖〗〘〙〚〛〜〝〞〟〰〽・"
            + "！＂＃＄％＆＇（）＊＋，－．／：；＜＝＞？＠［＼］＾＿｀｛｜｝～｟｠｡｢｣､･"
            // U+FE10–U+FE19 vertical forms.
            + "︐︑︒︓︔︕︖︗︘︙"
            // U+FE30–U+FE4F CJK compatibility forms.
            + "︰︱︲︳︴︵︶︷︸︹︺︻︼︽︾︿﹀﹁﹂﹃﹄﹅﹆﹇﹈﹉﹊﹋﹌﹍﹎﹏"
            // U+FE50–U+FE6B small form variants (U+FE53 and U+FE67 are unassigned).
            + "﹐﹑﹒﹔﹕﹖﹗﹘﹙﹚﹛﹜﹝﹞﹟﹠﹡﹢﹣﹤﹥﹦﹨﹩﹪﹫"
            + "\u{200B}\u{00AD}\u{2060}\u{FEFF}"
            + "\u{061C}\u{200E}\u{200F}\u{2066}\u{2067}\u{2068}\u{2069}"
        precondition(
            characters.unicodeScalars.allSatisfy { !$0.isASCII },
            "bare URL boundary characters must be non-ASCII and regex-class safe"
        )
        return characters
    }()

    /// Structural lookalikes are valid left boundaries but must not terminate
    /// the URL body: ending `https://evil.com．trusted.com` at `．` would link
    /// `evil.com` while the text reads like a longer host. They are exactly the
    /// boundary characters whose compatibility form is `.`, `/`, `#`, `@`, `?`,
    /// `-` or `_` (full-width, vertical and small forms); `-` and `_` are
    /// host-valid, so their forms stay body content too.
    static let bareURLStructuralLookalikes = "．／＃＠？－＿" + "︖﹒﹖﹟﹣﹫" + "︳︴﹍﹎﹏"

    /// The URL-body terminators: the full boundary set minus the structural
    /// lookalikes above. The left-boundary lookbehind still uses the full set.
    static let bareURLBodyTerminators: String = {
        let lookalikes = Set(bareURLStructuralLookalikes)
        return String(bareURLBoundaryCharacters.filter { !lookalikes.contains($0) })
    }()

    /// IDNA dot equivalents browsers fold into `.` when resolving a host.
    static let idnaDots: Set<Character> = ["。", "．", "｡"]

    /// Full-width ASCII folds to its ASCII counterpart by this offset.
    private static let fullwidthASCIIDelta: UInt32 = 0xFEE0
    private static let fullwidthASCIIRange: ClosedRange<UInt32> = 0xFF01...0xFF5E
    private static let percentEncodedDot = "2e"

    /// Vertical and small forms in the boundary set fold to their single-scalar
    /// compatibility form (`﹫` reads as `@`, `︒` as `。`), as full-width ASCII
    /// does. Forms without one (`︙`, `︰`, the overlines) stay as written.
    private static let compatibilityFormRange: ClosedRange<UInt32> = 0xFE10...0xFE6B
    private static let compatibilityFormFolds: [UInt32: Unicode.Scalar] = {
        var folds: [UInt32: Unicode.Scalar] = [:]
        for scalar in bareURLBoundaryCharacters.unicodeScalars where compatibilityFormRange.contains(scalar.value) {
            let form = String(scalar).precomposedStringWithCompatibilityMapping.unicodeScalars
            if form.count == 1, let folded = form.first, folded != scalar {
                folds[scalar.value] = folded
            }
        }
        return folds
    }()

    /// Blank-rendering code points that are not format characters or marks.
    private static let blankRenderingFillers: Set<UInt32> = [
        0x115F, // HANGUL CHOSEONG FILLER
        0x1160, // HANGUL JUNGSEONG FILLER
        0x3164, // HANGUL FILLER
        0xFFA0, // HALFWIDTH HANGUL FILLER
        0x2800  // BRAILLE PATTERN BLANK
    ]

    /// Invisible in the rendered text: Unicode format/control (and stray
    /// combining) scalars, default-ignorable scalars, plus the blank-rendering
    /// fillers above.
    private static func isInvisibleContinuationScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isDefaultIgnorableCodePoint { return true }
        switch scalar.properties.generalCategory {
        case .format, .control, .nonspacingMark, .enclosingMark: return true
        default: break
        }
        return blankRenderingFillers.contains(scalar.value)
    }

    private static func normalizeContinuation(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        var scalar = scalar
        if compatibilityFormRange.contains(scalar.value), let folded = compatibilityFormFolds[scalar.value] {
            scalar = folded
        }
        if idnaDots.contains(Character(scalar)) { return "." }
        if fullwidthASCIIRange.contains(scalar.value),
           let normalized = Unicode.Scalar(scalar.value - fullwidthASCIIDelta) {
            return normalized
        }
        return scalar
    }

    /// True when `text` contains a dot followed by a host-label character.
    private static func hasDotBeforeHostLabel(_ text: Substring) -> Bool {
        var previous: Character?
        for character in text {
            if previous == ".", character.isLetter || character.isNumber || character == "-" || character == "_" {
                return true
            }
            previous = character
        }
        return false
    }

    private static func isHostLabelCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "-" || character == "_"
    }

    /// Han, kana and Hangul attach to the neighbouring word without a space
    /// and cannot pass for an ASCII host label.
    private static let cjkProseRegex = try! NSRegularExpression(
        pattern: #"\A[\p{sc=Han}\p{sc=Hiragana}\p{sc=Katakana}\p{sc=Hangul}]"#
    )

    private static func isCJKProseCharacter(_ character: Character) -> Bool {
        let text = String(character)
        return cjkProseRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// True when the visible continuation after an email address reads as
    /// more of its domain: an `@` straight after it, or a host-shaped prefix
    /// (host-label characters and dots) with a label that starts outside the
    /// CJK scripts. The first label fuses onto the final domain label
    /// (`foo@evil.co` + invisible + `m`); later labels follow a dot
    /// (`foo@evil.com。trusted.com`). CJK prose such as
    /// `foo@example.com。然后继续。` keeps the link.
    private static func continuationExtendsEmailDomain(_ visible: String) -> Bool {
        if visible.first == "@" { return true }
        var atLabelStart = true
        for character in visible {
            if character == "." {
                atLabelStart = true
            } else if isHostLabelCharacter(character) {
                if atLabelStart, !isCJKProseCharacter(character) { return true }
                atLabelStart = false
            } else {
                return false
            }
        }
        return false
    }

    /// Appends the browser-visible form of `text` to `result`; returns false
    /// when a delimiter ends the authority or, with `hostPrefixOnly`, once a
    /// visible scalar that cannot continue a host name has been appended.
    /// Markdown emphasis/strikethrough/highlight/sup/sub delimiters are
    /// markup, not visible authority text; fullwidth delimiters fold before
    /// the check.
    private static func appendVisibleContinuation(
        _ scalars: some Sequence<Unicode.Scalar>,
        to result: inout [Unicode.Scalar],
        hostPrefixOnly: Bool = false
    ) -> Bool {
        for scalar in scalars {
            if scalar == "/" || scalar == "?" || scalar == "#" { return false }
            let normalized: Unicode.Scalar
            if scalar.value > 0x20, scalar.value < 0x7F {
                // Printable, non-space ASCII is already visible and normalized.
                normalized = scalar
            } else {
                if scalar.properties.isWhitespace { return false }
                if isInvisibleContinuationScalar(scalar) { continue }
                normalized = normalizeContinuation(scalar)
            }
            switch normalized {
            case "*", "_", "~", "=", "^": continue
            default: result.append(normalized)
            }
            if hostPrefixOnly, normalized != ".", !isHostLabelCharacter(Character(normalized)) { return false }
        }
        return true
    }

    /// The visible continuation text a single authority check needs (a host is
    /// at most 253 characters; the window covers a few sentences of prose) and
    /// a hard source-iteration cap for hostile padding. Reaching either cap
    /// before a delimiter fails closed.
    private static let continuationVisibleBudget = 1_024
    private static let continuationSourceBudget = 2_048

    private struct VisibleContinuation {
        var scalars: [Unicode.Scalar]
        var exhausted: Bool
        var text: String { String(String.UnicodeScalarView(scalars)) }
    }

    /// Quote-aware image tag and alt extraction: a `>` inside a quoted title
    /// must not end the tag early.
    private static let imgTagRegex = try! NSRegularExpression(
        pattern: #"<img\b[^>"']*(?:"[^"]*"[^>"']*|'[^']*'[^>"']*)*>"#
    )
    private static let altAttributeRegex = try! NSRegularExpression(pattern: #"\balt="([^"]*)""#)
    /// Quote-aware tag tokenizer: a tag with quoted attributes is one token.
    private static let tagRegex = try! NSRegularExpression(
        pattern: #"<!--[\s\S]*?-->|<[^>"']*(?:"[^"]*"[^>"']*|'[^']*'[^>"']*)*>"#
    )
    private static let tagNameRegex = try! NSRegularExpression(pattern: #"^</?([A-Za-z][A-Za-z0-9]*)"#)
    private static let blockTagNames: Set<String> = [
        "br", "hr", "p", "div", "li", "ul", "ol", "blockquote", "pre", "table", "tr",
        "section", "figure", "figcaption", "h1", "h2", "h3", "h4", "h5", "h6"
    ]
    private static let namedEntitySpelling = try! NSRegularExpression(pattern: #"&[A-Za-z][A-Za-z0-9]+;"#)
    private static let mathSpanRegex = try! NSRegularExpression(
        pattern: #"<span class="math math-(?:inline|display)">([\s\S]*?)</span>"#
    )
    /// A whole footnote-reference fragment as `applyFootnoteReferences` emits
    /// it. Its only text is a generated note number, so the shape cannot carry
    /// authored authority text.
    private static let footnoteReferenceRegex = try! NSRegularExpression(
        pattern: ##"\A<sup class="footnote-ref"><a id="[^"]*" href="#[^"]*">[0-9]+</a></sup>\z"##
    )

    /// Walks the text after a bare URL or email, restoring protected tokens,
    /// stripping inline HTML, decoding entities/escapes, and skipping invisible
    /// characters, so the guard sees what a browser sees. Tags are stripped
    /// before entities are decoded: an entity-encoded `>` inside an attribute
    /// must not become a tag boundary. Both budgets fail closed.
    /// `hostPrefixOnly` ends the walk at the first visible scalar that cannot
    /// continue a host name, for checks that read only the host-shaped prefix.
    private func visibleContinuation(
        after start: String.Index,
        in text: String,
        protector: InlineProtector,
        hostPrefixOnly: Bool = false
    ) -> VisibleContinuation {
        var result: [Unicode.Scalar] = []
        var index = start
        var sourceBudget = Self.continuationSourceBudget
        while index < text.endIndex {
            let character = text[index]
            let scalarCount = character.unicodeScalars.count
            if scalarCount > sourceBudget {
                return VisibleContinuation(scalars: result, exhausted: true)
            }
            sourceBudget -= scalarCount
            // A sentinel joined into a larger grapheme (a prepend character
            // before the opening sentinel) cannot be scanned as a token; fail
            // closed rather than read the placeholder as visible text.
            if character != InlineProtector.sentinelCharacter,
               character.unicodeScalars.contains(InlineProtector.sentinelScalar) {
                return VisibleContinuation(scalars: result, exhausted: true)
            }
            // Read with the resolver's grammar: text it would leave literal is
            // read here as the visible characters it is.
            if character == InlineProtector.sentinelCharacter,
               let tokenRange = protector.token(at: index, in: text)?.range {
                // Restored fragments are HTML (code spans, links, entity
                // spellings). Substitute image alt text in place (a broken
                // image shows it), strip remaining tags, then decode entities
                // once in document order.
                let raw = protector.restore(in: String(text[tokenRange]))
                // A protected fragment's expanded text can be much larger than
                // its placeholder; charge it to the source budget before any
                // regex or decode work.
                let fragmentLength = raw.unicodeScalars.count
                if fragmentLength > sourceBudget {
                    return VisibleContinuation(scalars: result, exhausted: true)
                }
                sourceBudget -= fragmentLength
                // A footnote marker renders a generated superscript number, not
                // authority text. Skip it rather than read its digits as an
                // extension of the final host label; what follows it is still
                // checked as if it were adjacent.
                if Self.footnoteReferenceRegex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil {
                    index = tokenRange.upperBound
                    continue
                }
                // Inline math is typeset by KaTeX; its source text is not a
                // faithful visible model (control sequences, grouping braces
                // and ignored whitespace can all change the rendered text).
                // Fail closed for any math span in the continuation.
                if Self.mathSpanRegex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil {
                    return VisibleContinuation(scalars: result, exhausted: true)
                }
                // A cross-reference shows a number (or its literal) that is
                // decided only after the whole document renders; fail closed.
                if CrossReferenceContext.containsProvisionalAnchor(raw) {
                    return VisibleContinuation(scalars: result, exhausted: true)
                }
                // A block-level or void HTML boundary starts a new visible
                // line. Process the visible prefix before it; text after it
                // is not part of the authority. Image alt text is substituted
                // from complete quote-aware tags.
                var fragment = ""
                var cursor = raw.startIndex
                for tag in Self.imgTagRegex.matches(in: raw, range: NSRange(raw.startIndex..., in: raw)) {
                    guard let tagRange = Range(tag.range, in: raw) else {
                        return VisibleContinuation(scalars: result, exhausted: true)
                    }
                    fragment += raw[cursor..<tagRange.lowerBound]
                    let tagText = String(raw[tagRange])
                    if let alt = Self.altAttributeRegex.firstMatch(
                        in: tagText,
                        range: NSRange(tagText.startIndex..., in: tagText)
                    ), let altRange = Range(alt.range(at: 1), in: tagText) {
                        fragment += tagText[altRange]
                    }
                    cursor = tagRange.upperBound
                }
                fragment += raw[cursor...]
                var hitBlockBoundary = false
                for tag in Self.tagRegex.matches(in: fragment, range: NSRange(fragment.startIndex..., in: fragment)) {
                    guard let tagRange = Range(tag.range, in: fragment) else {
                        return VisibleContinuation(scalars: result, exhausted: true)
                    }
                    let tagText = String(fragment[tagRange])
                    guard let nameMatch = Self.tagNameRegex.firstMatch(
                        in: tagText,
                        range: NSRange(tagText.startIndex..., in: tagText)
                    ), let nameRange = Range(nameMatch.range(at: 1), in: tagText) else { continue }
                    if Self.blockTagNames.contains(tagText[nameRange].lowercased()) {
                        fragment = String(fragment[..<tagRange.lowerBound])
                        hitBlockBoundary = true
                        break
                    }
                }
                let stripped = Self.tagRegex.stringByReplacingMatches(
                    in: fragment,
                    range: NSRange(fragment.startIndex..., in: fragment),
                    withTemplate: ""
                )
                // A missing entity table would silently leave named spellings
                // opaque: fail closed instead.
                if !HTMLSafety.hasNamedEntityTable,
                   Self.namedEntitySpelling.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil {
                    return VisibleContinuation(scalars: result, exhausted: true)
                }
                let visibleText = HTMLSafety.decodeAllEntities(stripped)
                guard Self.appendVisibleContinuation(visibleText.unicodeScalars, to: &result, hostPrefixOnly: hostPrefixOnly) else {
                    return VisibleContinuation(scalars: result, exhausted: false)
                }
                if result.count > Self.continuationVisibleBudget {
                    return VisibleContinuation(scalars: result, exhausted: true)
                }
                if hitBlockBoundary {
                    return VisibleContinuation(scalars: result, exhausted: false)
                }
                index = tokenRange.upperBound
                continue
            }
            index = text.index(after: index)
            guard Self.appendVisibleContinuation(character.unicodeScalars, to: &result, hostPrefixOnly: hostPrefixOnly) else {
                return VisibleContinuation(scalars: result, exhausted: false)
            }
            if result.count > Self.continuationVisibleBudget {
                return VisibleContinuation(scalars: result, exhausted: true)
            }
        }
        return VisibleContinuation(scalars: result, exhausted: false)
    }

    /// The HTML for `trailing`, the authored text cut from the end of `prefix`
    /// (escaped text with literal tokens): the candidate's own text, so it
    /// renders as it would outside a URL. Escaping the authored spelling
    /// instead would show `&amp;` as the text `&amp;`. The walk steps back
    /// over the units `decodeEntities(source(in:))` maps to authored text: a
    /// token stands for its source, an escape the renderer added for one
    /// scalar, and anything else for itself. An entity name HTML does not
    /// define stays text, as GFM renders it (`&amp;hl;`). Nil when the cut
    /// falls inside a unit (`\&amp;`, whose `&` is escaped) or the units it
    /// covers do not read back as `trailing`.
    private static func cutTailHTML(in prefix: String, trailing: String, protector: InlineProtector) -> String? {
        let scalars = prefix.unicodeScalars
        // Tokens come from the one forward scan; a backward read could pair
        // a shared sentinel differently.
        var tokens: [Range<String.Index>] = []
        var cursor = scalars.startIndex
        while let token = protector.firstToken(in: prefix, from: cursor) {
            tokens.append(token.range)
            cursor = token.range.upperBound
        }
        var remaining = trailing.unicodeScalars.count
        var start = scalars.endIndex
        var cutTokens: [Range<String.Index>] = []
        while remaining > 0, start > scalars.startIndex {
            if let token = tokens.last, token.upperBound == start {
                tokens.removeLast()
                cutTokens.append(token)
                remaining -= HTMLSafety.decodeEntities(protector.source(in: String(prefix[token]))).unicodeScalars.count
                start = token.lowerBound
                continue
            }
            var unitStart = scalars.index(before: start)
            // Every `&` in escaped text starts one of these escapes, and none
            // is a prefix of another, so reading them backward agrees with
            // reading them forward.
            if scalars[unitStart] == ";" {
                for escape in rendererEscapes {
                    if let from = scalars.index(start, offsetBy: -escape.unicodeScalars.count, limitedBy: scalars.startIndex),
                       scalars[from..<start].elementsEqual(escape.unicodeScalars) {
                        unitStart = from
                        break
                    }
                }
            }
            start = unitStart
            remaining -= 1
        }
        guard remaining == 0,
              HTMLSafety.decodeEntities(protector.source(in: String(prefix[start...])))
                .unicodeScalars.elementsEqual(trailing.unicodeScalars) else { return nil }
        var html = ""
        cursor = start
        for token in cutTokens.reversed() {
            html += prefix[cursor..<token.lowerBound]
            let text = String(prefix[token])
            let fragment = protector.restore(in: text)
            html += isUndefinedNamedReference(fragment) ? HTMLEscaping.escape(fragment) : text
            cursor = token.upperBound
        }
        return html + prefix[cursor...]
    }

    /// The escapes `escapeHTML` writes into text, each one authored scalar.
    private static let rendererEscapes = ["&amp;", "&lt;", "&gt;", "&quot;"]

    /// Whether `fragment` is exactly a named reference that HTML does not
    /// define, which a browser shows as typed.
    private static func isUndefinedNamedReference(_ fragment: String) -> Bool {
        let whole = NSRange(fragment.startIndex..., in: fragment)
        return namedEntitySpelling.firstMatch(in: fragment, range: whole)?.range == whole
            && HTMLSafety.decodeAllEntities(fragment) == fragment
    }

    /// Runs after explicit links/images and protected code/math. Tokens for
    /// escaped punctuation/entities can be part of a URL; structural tokens
    /// terminate it so links never consume neighbouring code or another link.
    private func protectBareAutolinks(_ text: String, protector: InlineProtector, trace: InlineSourceTrace? = nil) -> String {
        let pattern = #"(?<![^\s*_~(\p{sc=Han}\#(Self.bareURLBoundaryCharacters)])(?:https?://|www\.)[^\s<>\#(Self.bareURLBodyTerminators)]+|(?<![\w.+\-])[-A-Za-z0-9_+.]+@[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)+"#
        return replaceMatches(in: text, pattern: pattern, trace: trace) { match, source in
            let candidate = matchText(match, in: source)
            var prefix = candidate
            var suffix = ""
            var firstNonLiteralToken: Range<String.Index>?
            // The resolver's grammar decides what is a token, so text it would
            // emit literally never cuts the URL. A literal token (an escape or
            // entity) is consumed whole and stays part of the URL.
            var cursor = candidate.startIndex
            while let token = protector.firstToken(in: candidate, from: cursor) {
                guard protector.isLiteral(token.index) else {
                    prefix = String(candidate[..<token.range.lowerBound])
                    suffix = String(candidate[token.range.lowerBound...])
                    firstNonLiteralToken = token.range
                    break
                }
                cursor = token.range.upperBound
            }
            // source() retains authored entity spellings for the trailing-entity
            // rule; decodeEntities removes the renderer's outer escaping only.
            var url = HTMLSafety.decodeEntities(protector.source(in: prefix))
            var trailing = ""
            // Scalar comparisons: a combining mark fused into the scheme's last
            // character, or after `<`, must not change how the candidate reads.
            let isURL = url.unicodeScalars.starts(with: "http://".unicodeScalars)
                || url.unicodeScalars.starts(with: "https://".unicodeScalars)
                || url.unicodeScalars.starts(with: "www.".unicodeScalars)
            if isURL {
                if let angle = url.unicodeScalars.firstIndex(of: "<") {
                    trailing = String(url[angle...])
                    url = String(url[..<angle])
                }
                var excessClosers = url.filter { $0 == ")" }.count - url.filter { $0 == "(" }.count
                while let last = url.last {
                    if "?!.,:*_~".contains(last) || (last == ")" && excessClosers > 0) {
                        if last == ")" { excessClosers -= 1 }
                        trailing.insert(url.removeLast(), at: trailing.startIndex)
                    } else if last == ";", let range = url.range(of: #"&[A-Za-z0-9]+;$"#, options: .regularExpression) {
                        trailing = String(url[range]) + trailing
                        url.removeSubrange(range)
                    } else { break }
                }
                let domainStart = url.range(of: "://")?.upperBound ?? url.startIndex
                let domain = url[domainStart...].prefix { $0 != "/" && $0 != "?" && $0 != "#" && $0 != ":" }
                let parts = domain.split(separator: ".", omittingEmptySubsequences: false)
                guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } }),
                      parts.suffix(2).allSatisfy({ !$0.contains("_") }) else { return candidate }
                // Only guard when the authority ends the URL. A path, query or
                // fragment keeps the host fixed; a port is part of the authority.
                let authorityAtEnd = !url[domainStart...].contains { $0 == "/" || $0 == "?" || $0 == "#" }
                if authorityAtEnd {
                    // A non-Character-aligned match range cannot be inspected;
                    // leave the candidate literal rather than link unchecked.
                    guard let matchRange = Range(match.range, in: source) else { return candidate }
                    // A non-literal token (code span, math, link/image) was cut
                    // from the URL. Its rendered text is visible, so read the
                    // continuation from the token's source start; starting
                    // after it hides a fused authority.
                    let start = firstNonLiteralToken.map { tokenRange in
                        source.index(
                            matchRange.lowerBound,
                            offsetBy: candidate.distance(from: candidate.startIndex, to: tokenRange.lowerBound)
                        )
                    } ?? matchRange.upperBound
                    let tail = visibleContinuation(after: start, in: source, protector: protector)
                    // A scan that hit its budget before a delimiter is unknown;
                    // fail closed rather than link the shorter host.
                    if tail.exhausted { return candidate }
                    var visible: [Unicode.Scalar] = []
                    // Punctuation stripped from the URL tail is still visible
                    // before the token (`https://evil.com.`x``). A trailing
                    // entity shows the character it names (`&period;` is a
                    // dot), so read it decoded; without the entity table that
                    // is unknown, so fail closed.
                    if !HTMLSafety.hasNamedEntityTable,
                       Self.namedEntitySpelling.firstMatch(in: trailing, range: NSRange(trailing.startIndex..., in: trailing)) != nil {
                        return candidate
                    }
                    if Self.appendVisibleContinuation(HTMLSafety.decodeAllEntities(trailing).unicodeScalars, to: &visible) {
                        visible.append(contentsOf: tail.scalars)
                    }
                    let visibleText = String(String.UnicodeScalarView(visible))
                    // The walk already stops at ASCII `/`, `?`, `#` and
                    // whitespace, so the whole visible string is the authority
                    // continuation. Fullwidth delimiters stay in it: a browser
                    // does not end the authority at them.
                    if visibleText.contains("@") { return candidate }
                    // A continuation that starts with a host-label character
                    // extends the final label: `evil.co` + invisible + `m`
                    // reads as `evil.com` while the anchor is `evil.co`.
                    if let first = visibleText.first,
                       first.isLetter || first.isNumber || first == "-" || first == "_" {
                        return candidate
                    }
                    // Check the encoded-dot prefix before folding replaces it.
                    if visibleText.first == "%",
                       visibleText.dropFirst().prefix(2).lowercased() == Self.percentEncodedDot {
                        return candidate
                    }
                    let folded = visibleText.replacingOccurrences(
                        of: "%2e",
                        with: ".",
                        options: .caseInsensitive
                    )
                    // Punctuation the guard stripped from the URL tail is still
                    // visible before the token; skip it so the dot/label rules
                    // see the host-shaped part.
                    let hostVisible = folded.drop {
                        !($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".")
                    }
                    // One or more IDNA dots followed by a host label fuses
                    // the visible continuation into a different authority.
                    let afterDots = hostVisible.drop { $0 == "." }
                    if afterDots.count < hostVisible.count {
                        // A further dot after the label is a longer authority
                        // even when the label is non-ASCII (IDNA folds it).
                        let label = afterDots.prefix { $0 != "." }
                        if label.count < afterDots.count { return candidate }
                        if let next = afterDots.first,
                           next.isASCII,
                           next.isLetter || next.isNumber || next == "-" || next == "_" {
                            return candidate
                        }
                    }
                    // Text that starts like a host label and contains a dot
                    // followed by a label also extends the authority past the
                    // anchor (`x。trusted.com` reads as `evil.comx.trusted.com`).
                    // A bare word with no such dot (`<em>end</em>`, or prose
                    // ending in a sentence-final dot) stays ordinary.
                    if let next = hostVisible.first,
                       next.isLetter || next.isNumber,
                       Self.hasDotBeforeHostLabel(hostVisible) {
                        return candidate
                    }
                }
            } else {
                guard let last = url.last, last.isLetter || last.isNumber else { return candidate }
                // The domain always ends an email address, so a continuation
                // that reads as more of the domain would show a longer address
                // than the mailto: target. Only the host-shaped prefix matters,
                // so the walk stops where it ends; a scan that fails closed
                // before then leaves the candidate literal.
                guard let matchRange = Range(match.range, in: source) else { return candidate }
                let tail = visibleContinuation(
                    after: matchRange.upperBound,
                    in: source,
                    protector: protector,
                    hostPrefixOnly: true
                )
                if tail.exhausted || Self.continuationExtendsEmailDomain(tail.text) { return candidate }
            }
            let destination = isURL
                ? (url.unicodeScalars.starts(with: "www.".unicodeScalars) ? "http://" + url : url)
                : "mailto:" + url
            // A cut inside a token keeps the authored spelling as text.
            let trailingHTML = trailing.isEmpty
                ? ""
                : Self.cutTailHTML(in: prefix, trailing: trailing, protector: protector) ?? escapeHTML(trailing)
            let token = protector.protect(
                "<a href=\"\(escapeAttribute(HTMLSafety.decodeEntities(destination)))\">\(escapeHTML(HTMLSafety.decodeEntities(url)))</a>",
                source: escapeHTML(url)
            )
            if let trace {
                let literalSuffix = trailingHTML + suffix
                if candidate.hasSuffix(literalSuffix) {
                    trace.recordWithLiteralSuffix(match.range, token: token, suffix: literalSuffix, signature: destination)
                } else {
                    trace.recordToken(match.range, signature: destination)
                }
            }
            return token + trailingHTML + suffix
        }
    }

    /// Infers image dimensions from common placeholder/CDN URL segments such as
    /// `200x100` or `image-1200x800.png`, allowing the browser to reserve space
    /// before a remote image succeeds or fails.
    private func imageDimensions(from escapedURL: String) -> (width: Int, height: Int)? {
        guard let match = firstMatch(
            in: escapedURL,
            pattern: #"(?i)(?:^|[\/._-])(\d{2,5})x(\d{2,5})(?:[\/._?#&-]|$)"#
        ),
              let widthRange = Range(match.range(at: 1), in: escapedURL),
              let heightRange = Range(match.range(at: 2), in: escapedURL),
              let width = Int(escapedURL[widthRange]),
              let height = Int(escapedURL[heightRange]),
              (1...10000).contains(width),
              (1...10000).contains(height) else {
            return nil
        }

        return (width, height)
    }

    /// Serializes math macros to a JSON object literal for KaTeX's `macros`
    /// option. JSON's `\\`-escaping yields the single backslashes KaTeX expects;
    /// `<`/`>` are unicode-escaped so a macro value can never break out of the
    /// surrounding `<script>`. An empty or unencodable map yields `{}`.
    private func serializeMathMacros(_ macros: [String: String]) -> String {
        guard !macros.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: macros, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e")
    }

    private func htmlDocument(body: String, config: RenderConfig, assetMode: RenderAssetMode, remoteResourcePolicy: RemoteResourcePolicy) -> String {
        // Gathered first: they run after `<main>`, but the policy that names
        // them must come before anything in the page.
        var scripts = PageScripts(assetMode: assetMode)
        scripts.add(.katex)
        scripts.add(.mhchem)
        scripts.addInline(mathBootstrap(macros: config.mathMacros))
        let diagrams = addDiagramScripts(for: body, to: &scripts,
            offlineArtifact: assetMode == .inline && remoteResourcePolicy == .blocked,
            imageLabel: config.alertLanguage == .simplifiedChinese
            ? "离线导出已省略图片" : "Image omitted from offline export")
        let notices = assetMode == .inline
            ? BundledWebNotices.math
                + (diagrams.hasFlowOrSequence ? BundledWebNotices.diagrams : "")
                + (diagrams.hasMermaid ? BundledWebNotices.mermaid : "")
            : ""
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="referrer" content="no-referrer">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        \(PageContentSecurityPolicy.metaTag(scriptSources: scripts.sources, assetMode: assetMode, remoteResourcePolicy: remoteResourcePolicy))
        \(assetMode.mathStylesheet)
        <style>
        :root {
            color-scheme: light dark;
            --text: light-dark(#1f2328, #f3f4f6);
            --muted: light-dark(#6b7280, #a1a1aa);
            --border: light-dark(#d8dee4, #3f3f46);
            --code-bg: light-dark(#f6f8fa, #27272a);
            --quote-bg: light-dark(#fbfbfc, #202024);
            --accent: light-dark(#2563eb, #60a5fa);
            --page: light-dark(#ffffff, #18181b);
        }

        html {
            background: var(--page);
        }

        body {
            margin: 0;
            color: var(--text);
            background: var(--page);
            font: 16px/1.68 -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
        }

        main {
            box-sizing: border-box;
            width: 100%;
            max-width: 1280px;
            margin: 0 auto;
            padding: 52px clamp(28px, 4vw, 64px) 80px;
            /* Emergency wrap points stay out of min-content sizing, so wide
               table cells still make the table scroll within its own block. */
            overflow-wrap: break-word;
        }

        h1, h2, h3, h4, h5, h6 {
            line-height: 1.25;
            margin: 1.35em 0 0.55em;
            letter-spacing: 0;
        }

        h1 {
            font-size: 2.15rem;
            border-bottom: 1px solid var(--border);
            padding-bottom: 0.28em;
        }

        h2 {
            font-size: 1.58rem;
            border-bottom: 1px solid var(--border);
            padding-bottom: 0.22em;
        }

        h3 { font-size: 1.24rem; }
        h4 { font-size: 1.08rem; }
        h5, h6 { font-size: 1rem; color: var(--muted); }

        p, ul, ol, blockquote, pre, table {
            margin: 0.85em 0;
        }

        a {
            color: var(--accent);
            text-decoration: none;
        }

        a:hover {
            text-decoration: underline;
        }

        code {
            background: var(--code-bg);
            border-radius: 5px;
            font-family: "SF Mono", Menlo, Consolas, monospace;
            font-size: 0.9em;
            padding: 0.12em 0.34em;
            overflow-wrap: anywhere;
        }

        pre {
            background: var(--code-bg);
            border-radius: 8px;
            overflow-x: auto;
            padding: 16px 18px;
        }

        pre code {
            display: block;
            background: transparent;
            border-radius: 0;
            padding: 0;
            white-space: pre;
        }

        .tok-keyword { color: light-dark(#9d174d, #f472b6); font-weight: 650; }
        .tok-type { color: light-dark(#0f766e, #5eead4); font-weight: 600; }
        .tok-string { color: light-dark(#166534, #86efac); }
        .tok-number { color: light-dark(#7c3aed, #c4b5fd); }
        .tok-comment { color: var(--muted); font-style: italic; }
        .tok-function { color: light-dark(#1d4ed8, #93c5fd); }

        blockquote {
            color: var(--muted);
            background: var(--quote-bg);
            border-left: 4px solid var(--border);
            padding: 0.45em 1em;
            /* Quotes soft-wrap to the pane width instead of running off as one
               long line with a horizontal scrollbar. `overflow-wrap: anywhere`
               also breaks long unbreakable tokens (paths/URLs). Fenced code
               blocks are unaffected: `pre code` is `white-space: pre`, which
               ignores these properties and keeps its own horizontal scroll. */
            overflow-wrap: anywhere;
            word-break: break-word;
        }

        .markdown-alert {
            margin: 0 0 1em;
            padding: 0.6em 1em;
            border-left: 4px solid var(--alert-color);
            background: var(--quote-bg);
            color: var(--text);
            overflow-wrap: anywhere;
        }
        .markdown-alert-note { --alert-color: light-dark(#0969da, #58a6ff); }
        .markdown-alert-tip { --alert-color: light-dark(#1a7f37, #3fb950); }
        .markdown-alert-important { --alert-color: light-dark(#8250df, #ab7df8); }
        .markdown-alert-warning { --alert-color: light-dark(#9a6700, #d29922); }
        .markdown-alert-caution { --alert-color: light-dark(#cf222e, #f85149); }
        .markdown-alert > .markdown-alert-title {
            color: var(--alert-color);
            font-weight: 650;
            margin: 0 0 0.4em;
            break-after: avoid;
        }
        .markdown-alert > :last-child { margin-bottom: 0; }
        mark {
            color: inherit;
            background: light-dark(#fff1a8, #665215);
            padding: 0.05em 0.12em;
            border-radius: 2px;
        }
        @media print {
            .markdown-alert { background: #fff; color: #1f2328; }
            .markdown-alert-note { --alert-color: #0969da; }
            .markdown-alert-tip { --alert-color: #1a7f37; }
            .markdown-alert-important { --alert-color: #8250df; }
            .markdown-alert-warning { --alert-color: #9a6700; }
            .markdown-alert-caution { --alert-color: #cf222e; }
            mark { color: #1f2328; background: #fff1a8; print-color-adjust: exact; -webkit-print-color-adjust: exact; }
        }

        table {
            width: 100%;
            border-collapse: collapse;
            display: block;
            overflow-x: auto;
        }

        th, td {
            border: 1px solid var(--border);
            padding: 8px 10px;
            text-align: left;
        }

        th {
            background: var(--code-bg);
            font-weight: 650;
        }

        img {
            display: block;
            max-width: 100%;
            height: auto;
            margin: 1.1em auto;
        }

        .image-frame {
            display: block;
            max-width: 100%;
            margin: 1.1em auto;
        }

        .image-frame img {
            width: 100%;
            height: 100%;
            object-fit: contain;
            margin: 0;
        }

        hr {
            border: 0;
            border-top: 1px solid var(--border);
            margin: 2em 0;
        }

        .front-matter {
            color: var(--muted);
        }

        .toc {
            border: 1px solid var(--border);
            border-radius: 8px;
            padding: 14px 16px;
            margin: 1em 0 1.4em;
        }

        .toc a {
            display: block;
            line-height: 1.8;
        }

        .toc-level-2 { padding-left: 16px; }
        .toc-level-3 { padding-left: 32px; }
        .toc-level-4 { padding-left: 48px; }
        .toc-level-5 { padding-left: 64px; }
        .toc-level-6 { padding-left: 80px; }

        .task-list {
            list-style: none;
            padding-left: 0;
        }

        li > .task-list {
            padding-left: 1.6em;
        }

        .task-list input {
            margin-right: 0.45em;
            cursor: pointer;
        }

        /* Typeset math inherits the preview foreground color for light/dark legibility. */
        .katex { color: var(--text); }
        .math-display {
            overflow-x: auto;
            overflow-y: hidden;
            margin: 1em 0;
            text-align: center;
        }
        .math-error {
            color: light-dark(#b91c1c, #f87171);
            font-family: "SF Mono", Menlo, Consolas, monospace;
            font-size: 0.9em;
        }

        /* Rendered diagrams are centered SVG, with horizontal scroll for wide ones. */
        .diagram {
            margin: 1.1em 0;
            text-align: center;
            overflow-x: auto;
            opacity: 1;
            transition: opacity 120ms ease-in;
        }
        .diagram svg {
            max-width: 100%;
            height: auto;
        }
        /* Keep diagram text/connectors legible against the preview background.
           Scoped away from Mermaid: it ships its own light/dark theme and colors
           some geometry (e.g. xychart-beta plot lines/bars) via SVG presentation
           attributes — forcing var(--text) here and reverting it back would
           resolve those strokes to the SVG initial `none`, blanking the series. */
        .diagram:not(.diagram-mermaid) text {
            fill: var(--text);
        }
        .diagram:not(.diagram-mermaid) path,
        .diagram:not(.diagram-mermaid) line,
        .diagram:not(.diagram-mermaid) rect,
        .diagram:not(.diagram-mermaid) ellipse,
        .diagram:not(.diagram-mermaid) polygon {
            stroke: var(--text);
        }
        /* While its engine has not rendered yet, a diagram hides its raw source
           (collapsed + transparent) so it never flashes as visible code, and
           reserves a little height to dampen the jump to the final SVG. */
        .diagram-pending {
            opacity: 0;
            font-size: 0;
            min-height: 2.5rem;
            overflow: hidden;
        }
        /* Once rendered (or failed), the diagram fades gently into view. */
        .diagram-ready {
            opacity: 1;
        }
        /* On parse failure the raw source is shown instead of a blank diagram. */
        .diagram-error {
            display: block;
            text-align: left;
            white-space: pre-wrap;
            color: light-dark(#b91c1c, #f87171);
            font-family: "SF Mono", Menlo, Consolas, monospace;
            font-size: 0.9em;
        }

        /* Footnote references render as a small superscript link; the footnotes
           section sits below the body, separated by a quiet rule, inheriting the
           preview foreground/link colors for light & dark legibility. */
        sup.footnote-ref {
            font-size: 0.75em;
            line-height: 0;
            white-space: nowrap;
        }
        sup.footnote-ref a {
            text-decoration: none;
        }
        section.footnotes {
            margin-top: 2.4em;
            padding-top: 1em;
            border-top: 1px solid var(--border);
            color: var(--muted);
            font-size: 0.9em;
        }
        section.footnotes ol {
            padding-left: 1.4em;
        }
        section.footnotes li {
            margin: 0.4em 0;
        }
        .footnote-backref {
            margin-left: 0.35em;
            text-decoration: none;
            font-size: 0.92em;
        }

        /* Inline citations inherit the body color; the bibliography sits below the
           document like the footnotes section, separated by a quiet rule. */
        .citation {
            white-space: nowrap;
        }
        .cross-ref {
            color: var(--accent);
            text-decoration: none;
        }
        section.bibliography {
            margin-top: 2.4em;
            padding-top: 1em;
            border-top: 1px solid var(--border);
            font-size: 0.92em;
        }
        .bibliography-list {
            padding-left: 1.6em;
        }
        ul.bibliography-list {
            list-style: none;
            padding-left: 0;
        }
        .bibliography-list li {
            margin: 0.5em 0;
            /* Hanging indent for author-year entries reads like a reference list. */
            padding-left: 1.6em;
            text-indent: -1.6em;
        }
        ol.bibliography-list li {
            padding-left: 0;
            text-indent: 0;
        }

        /* An auto-numbered display equation: the equation stays centered while its
           `(n)` is pushed to the right edge via flexbox. */
        .numbered-equation {
            display: flex;
            align-items: center;
            gap: 0.5em;
            margin: 1em 0;
        }
        .numbered-equation .math-display {
            flex: 1 1 auto;
            margin: 0;
        }
        .numbered-equation .eq-number {
            flex: 0 0 auto;
            color: var(--muted);
            font-variant-numeric: tabular-nums;
        }

        /* Numbered figures and table captions inherit the muted caption color. */
        figure.figure {
            margin: 1.1em 0;
            text-align: center;
        }
        figure.figure img,
        figure.figure .image-frame {
            margin: 0 auto;
        }
        .fig-caption,
        .tbl-caption {
            margin-top: 0.5em;
            color: var(--muted);
            font-size: 0.92em;
            text-align: center;
            caption-side: bottom;
        }

        @media (max-width: 720px) {
            main {
                padding: 32px 24px 60px;
            }
        }
        </style>
        </head>
        <body>
        <main>
        \(body)
        </main>
        \(scripts.elements.joined(separator: "\n"))\(notices)
        </body>
        </html>
        """
    }

    /// Runs after KaTeX, and renders the formulas already in the page.
    private func mathBootstrap(macros: [String: String]) -> String {
        """
        // Predefined macros from the math-macros front-matter field. The active
        // macro object is shared across render calls so that, with globalGroup
        // enabled, newcommand/def declared in one block persist into later blocks.
        window.__md2InitialMacros = \(serializeMathMacros(macros));
        window.__md2MathMacros = JSON.parse(JSON.stringify(window.__md2InitialMacros));
        (function () {
            var selector = ".\(PreviewClass.mathInline), .\(PreviewClass.mathDisplay)";

            // The formulas under `roots` (an element, the document, or an array
            // of elements), a root that is itself a formula included.
            function formulas(roots) {
                var list = Array.isArray(roots) ? roots : [roots || document];
                var found = [];
                for (var i = 0; i < list.length; i++) {
                    var root = list[i];
                    if (root.nodeType === 1 && root.matches(selector)) { found.push(root); }
                    if (!root.querySelectorAll) { continue; }
                    var inner = root.querySelectorAll(selector);
                    for (var j = 0; j < inner.length; j++) { found.push(inner[j]); }
                }
                return found;
            }

            // Compared by keys and values: the order of a map's JSON keys is not
            // guaranteed to match between two renders.
            function sameMacros(a, b) {
                var keys = Object.keys(a);
                if (keys.length !== Object.keys(b).length) { return false; }
                for (var i = 0; i < keys.length; i++) {
                    if (!Object.prototype.hasOwnProperty.call(b, keys[i]) || a[keys[i]] !== b[keys[i]]) { return false; }
                }
                return true;
            }

            function freshMacros() {
                return JSON.parse(JSON.stringify(window.__md2InitialMacros));
            }

            // Each formula keeps its TeX on its element, because KaTeX replaces
            // the text: a later pass can then render a formula that stayed in
            // the page, with the macros as they are now.
            function render(nodes, macros) {
                for (var i = 0; i < nodes.length; i++) {
                    var el = nodes[i];
                    var tex = typeof el.__md2Tex === "string" ? el.__md2Tex : el.textContent;
                    el.__md2Tex = tex;
                    el.classList.remove("\(PreviewClass.mathError)");
                    var display = el.classList.contains("\(PreviewClass.mathDisplay)");
                    try {
                        katex.render(tex, el, {
                            displayMode: display,
                            throwOnError: false,
                            globalGroup: true,
                            macros: macros
                        });
                    } catch (err) {
                        el.classList.add("\(PreviewClass.mathError)");
                        el.textContent = tex;
                    }
                }
            }

            // Renders every formula under `root` in document order. Called once
            // over the whole document at load, and by the live preview whenever
            // only a whole-document pass is correct. Re-seeds from the
            // front-matter macros so a pass starts fresh — globalGroup state
            // accumulated from a prior edit's blocks must not linger — and
            // records whether the formulas define macros of their own, so the
            // live preview knows a later formula may depend on an earlier one.
            window.__md2RenderMath = function (root) {
                if (typeof katex === "undefined") { return; }
                window.__md2MathMacros = freshMacros();
                render(formulas(root), window.__md2MathMacros);
                window.__md2MathDefines = !sameMacros(window.__md2MathMacros, window.__md2InitialMacros);
            };

            // Renders the formulas under `roots`, the nodes a live update
            // inserted, without touching the formulas that stayed. That is
            // enough only while no formula defines a macro: otherwise, or when
            // an inserted formula starts defining one, every formula under
            // `whole` renders again in document order.
            window.__md2RenderMathIn = function (roots, whole) {
                if (typeof katex === "undefined") { return; }
                if (window.__md2MathDefines !== false) {
                    window.__md2RenderMath(whole);
                    return;
                }
                var macros = freshMacros();
                render(formulas(roots), macros);
                if (!sameMacros(macros, window.__md2InitialMacros)) { window.__md2RenderMath(whole); }
            };

            // Replaces the front-matter macros a live update renders with.
            // Returns whether they changed, in which case every formula must
            // render again.
            window.__md2SetMathMacros = function (macros) {
                if (sameMacros(macros, window.__md2InitialMacros)) { return false; }
                window.__md2InitialMacros = macros;
                return true;
            };
        })();
        window.__md2RenderMath(document);
        """
    }

    /// Adds the diagram engine scripts and render bootstrap, but only for the
    /// diagram types the document actually uses. Documents without any diagrams
    /// pay nothing — notably the large Mermaid bundle is never loaded unless a
    /// `mermaid` block is present. Shared dependencies are added once, in
    /// dependency order, before the engines that consume them. The result
    /// identifies the attribution needed when the scripts are embedded.
    private func addDiagramScripts(for body: String, to scripts: inout PageScripts,
                                   offlineArtifact: Bool, imageLabel: String) -> (hasFlowOrSequence: Bool, hasMermaid: Bool) {
        let hasMermaid = body.contains(PreviewClass.diagramMermaid)
        let hasFlow = body.contains(PreviewClass.diagramFlow)
        let hasSequence = body.contains(PreviewClass.diagramSequence)
        let hasFlowOrSequence = hasFlow || hasSequence

        guard hasMermaid || hasFlowOrSequence else { return (false, false) }

        // Underscore + Raphael are shared dependencies; add each once, first.
        if hasSequence {
            scripts.add(.underscore)
        }
        if hasFlowOrSequence {
            scripts.add(.raphael)
        }
        if hasFlow {
            scripts.add(.flowchart)
        }
        if hasSequence {
            scripts.add(.sequence)
        }
        if hasMermaid {
            scripts.add(.mermaid)
        }

        let offline = offlineArtifact ? OfflineDiagramResources.script(imageLabel: imageLabel) : ""
        scripts.addInline(offline + diagramBootstrap)
        return (hasFlowOrSequence, hasMermaid)
    }

    /// Client-side bootstrap that renders each diagram placeholder via its
    /// engine. Each render is isolated in `try/catch` so one malformed diagram
    /// cannot blank the rest of the document; on failure the raw source is shown.
    /// Kept independent from the math bootstrap. Engine guards (`typeof …`) make
    /// it safe to run even when an engine script was not loaded.
    private let diagramBootstrap = """
    // Exposed as a re-runnable function (scoped to a root element) so the
    // live-preview content swap can re-render diagrams over freshly injected
    // content without reloading the page. Called once over the whole document
    // at load. Engine guards (`typeof …`) keep it safe when an engine script
    // was not loaded (e.g. a diagram type added after the initial load).
    // Mermaid sizes each node to its label's full un-wrapped width. Long plain
    // labels — especially CJK, which has no spaces to break on and which
    // Mermaid's `flowchart.wrappingWidth` never wraps — balloon a diagram's
    // natural width, so a PDF export scales it down until the text is
    // unreadable. Wrap long plain-text labels before render (Mermaid renders
    // `<br/>` as a line break) so the diagram lays out at a bounded width.
    function wrapLongLabels(source) {
        var LABEL_MIN = 15;   // wrap only when the label exceeds this many code points
        var LABEL_LINE = 15;  // break each display line at roughly this many code points
        // Characters that mark a label as not plain text: HTML/markup, edge
        // labels, markdown emphasis, or a fancier node shape (brackets inside
        // the label). A label containing any of these is left untouched.
        var FORBIDDEN = '<>|&"`*_(){}[]';
        function isPlain(label) {
            if (label.charAt(0) === "/") { return false; }  // parallelogram [/.../]
            for (var i = 0; i < label.length; i++) {
                if (FORBIDDEN.indexOf(label.charAt(i)) !== -1) { return false; }
            }
            return true;
        }
        function wrapText(label) {
            var chars = Array.from(label);
            var out = "";
            var i = 0;
            while (i < chars.length) {
                var end = i + LABEL_LINE;
                var cut = end;
                if (end < chars.length) {
                    // Latin: break at the last space before the limit. CJK has
                    // no spaces, so fall through and break between characters.
                    for (var j = end - 1; j > i; j--) {
                        if (chars[j] === " ") { cut = j + 1; break; }
                    }
                }
                out += chars.slice(i, cut).join("");
                i = cut;
                while (i < chars.length && chars[i] === " ") { i++; }
                if (i < chars.length) { out += "<br/>"; }
            }
            return out;
        }
        function wrap(match, id, label, open, close) {
            if (!isPlain(label) || Array.from(label).length <= LABEL_MIN) { return match; }
            return id + open + wrapText(label) + close;
        }
        function wrapNodeLabels(text) {
            var s = text;
            s = s.replace(/([A-Za-z0-9_][A-Za-z0-9_-]*)[[]([^\\]]+)]/g, function (m, id, label) { return wrap(m, id, label, "[", "]"); });
            s = s.replace(/([A-Za-z0-9_][A-Za-z0-9_-]*)[(]([^)]+)[)]/g, function (m, id, label) { return wrap(m, id, label, "(", ")"); });
            s = s.replace(/([A-Za-z0-9_][A-Za-z0-9_-]*)[{]([^}]+)[}]/g, function (m, id, label) { return wrap(m, id, label, "{", "}"); });
            return s;
        }
        // Styling and config text holds values, where `url(...)` looks just like
        // `id(label)`, and a `<br/>` in one breaks the diagram or loses the value.
        // These spans follow how the bundled Mermaid reads each form: front matter
        // only at the very start, a directive anywhere and across lines, a comment
        // only on its own line.
        var NOT_LABELS = [
            /^---\\s*[\\n\\r][\\s\\S]*?[\\n\\r]---\\s*[\\n\\r]+/,
            /%%[{][\\s\\S]*?[}]%%/,
            /(?:^|\\n)[ \\t]*%%(?![{])[^\\n]*/,
            // The space keeps `style-guide[...]` a node. The diagrams that accept
            // `url()` here read a statement to the end of its line, past any `;`, so
            // this does too. In a flowchart, where `;` ends one, the only cost is
            // that a label later on the same line stays unwrapped.
            /(?:^|[\\n;])[ \\t]*(?:style|linkStyle|classDef|class|click)[ \\t][^\\n]*/
        ];
        var spans = NOT_LABELS.map(function (span) { return span.source; }).join("|");
        // With one capturing group, `split` leaves the spans at the odd indexes.
        var parts = source.split(new RegExp("(" + spans + ")", "i"));
        for (var p = 0; p < parts.length; p += 2) { parts[p] = wrapNodeLabels(parts[p]); }
        return parts.join("");
    }

    // The elements matching `selector` under `roots` (an element, the document,
    // or an array of elements), a root that itself matches included: a live
    // update renders the top-level blocks it inserted, and a diagram can be
    // one of them.
    function diagramElements(roots, selector) {
        var list = Array.isArray(roots) ? roots : [roots || document];
        var found = [];
        for (var i = 0; i < list.length; i++) {
            var root = list[i];
            if (root.nodeType === 1 && root.matches(selector)) { found.push(root); }
            if (!root.querySelectorAll) { continue; }
            var inner = root.querySelectorAll(selector);
            for (var j = 0; j < inner.length; j++) { found.push(inner[j]); }
        }
        return found;
    }

    window.__md2RenderDiagrams = function (root) {
        window.__md2MermaidSeq = window.__md2MermaidSeq || 0;
        // Offscreen PDF export/print snapshots this page and must wait for
        // asynchronous diagram rendering (Mermaid) to finish first; otherwise the
        // capture races ahead and the diagram comes out blank. Track the number of
        // outstanding async renders and expose a settled flag the exporter polls.
        // Synchronous engines (flow/sequence) and KaTeX math are already done by
        // the load event, so only Mermaid contributes to the pending count.
        if (typeof window.__md2DiagramPending !== "number") { window.__md2DiagramPending = 0; }
        window.__md2DiagramsSettled = false;
        function settleOne() {
            window.__md2DiagramPending = Math.max(0, window.__md2DiagramPending - 1);
            if (window.__md2DiagramPending === 0) { window.__md2DiagramsSettled = true; }
        }
        var dark = window.matchMedia
            && window.matchMedia("(prefers-color-scheme: dark)").matches;
        // The live preview keeps diagrams that did not change, so it must know
        // which appearance they were drawn for.
        window.__md2DiagramDark = !!dark;

        // Drop the source-hiding pending state and fade the diagram in. Called
        // once an engine has populated the element, on the error/fallback path,
        // and when an engine is unavailable — so a block is never left blank.
        function reveal(el) {
            el.classList.remove("\(PreviewClass.diagramPending)");
            el.classList.add("\(PreviewClass.diagramReady)");
        }

        function fail(el, source) {
            el.classList.add("\(PreviewClass.diagramError)");
            el.textContent = source;
            reveal(el);
        }

        // flowchart.js — depends on the global `flowchart` (+ Raphael).
        var flows = diagramElements(root, ".\(PreviewClass.diagramFlow)");
        for (var i = 0; i < flows.length; i++) {
            var el = flows[i];
            var source = el.textContent;
            if (typeof flowchart === "undefined") { reveal(el); continue; }
            try {
                el.textContent = "";
                flowchart.parse(source).drawSVG(el);
                if (typeof md2OfflineDiagram === "function") { md2OfflineDiagram(el); }
                reveal(el);
            } catch (err) {
                fail(el, source);
            }
        }

        // js-sequence-diagrams — depends on the global `Diagram` (+ Underscore, Raphael).
        var seqs = diagramElements(root, ".\(PreviewClass.diagramSequence)");
        for (var j = 0; j < seqs.length; j++) {
            var sel = seqs[j];
            var ssource = sel.textContent;
            if (typeof Diagram === "undefined") { reveal(sel); continue; }
            try {
                sel.textContent = "";
                Diagram.parse(ssource).drawSVG(sel, { theme: "simple" });
                if (typeof md2OfflineDiagram === "function") { md2OfflineDiagram(sel); }
                reveal(sel);
            } catch (err) {
                fail(sel, ssource);
            }
        }

        // Mermaid — self-contained; render explicitly (startOnLoad disabled).
        var mers = diagramElements(root, ".\(PreviewClass.diagramMermaid)");
        if (typeof mermaid === "undefined") {
            for (var u = 0; u < mers.length; u++) { reveal(mers[u]); }
        } else if (mers.length) {
            // Diagram source is author data, like raw HTML. "strict" also runs
            // the finished SVG through the engine's sanitizer and turns off
            // `click` callbacks and `javascript:` links; "loose" skips all three.
            // A diagram cannot lower this: `securityLevel` is a `secure` key.
            try {
                mermaid.initialize({
                    startOnLoad: false,
                    theme: dark ? "dark" : "default",
                    securityLevel: "strict"
                });
            } catch (err) {}
            for (var k = 0; k < mers.length; k++) {
                (function (el, idx) {
                    var source = wrapLongLabels(el.textContent);
                    window.__md2DiagramPending++;
                    try {
                        mermaid.render("md2-mermaid-" + idx, source).then(function (result) {
                            if (typeof md2OfflineDiagram === "function") {
                                var template = document.createElement('template');
                                template.innerHTML = result.svg;
                                md2OfflineDiagram(template.content);
                                el.replaceChildren(template.content);
                            } else { el.innerHTML = result.svg; }
                            reveal(el);
                        }).catch(function () {
                            fail(el, source);
                        }).then(settleOne, settleOne);
                    } catch (err) {
                        fail(el, source);
                        settleOne();
                    }
                })(mers[k], window.__md2MermaidSeq++);
            }
        }

        // Every synchronous engine has run and each asynchronous Mermaid render has
        // been scheduled (bumping the pending count). If nothing is outstanding the
        // pass is settled now; otherwise settleOne() flips the flag once the last
        // render resolves or fails.
        if (window.__md2DiagramPending === 0) { window.__md2DiagramsSettled = true; }
    };
    window.__md2RenderDiagrams(document);
    """

    /// Applies `transform` to every match and returns the rebuilt string.
    ///
    /// Transforms are evaluated in descending match order, preserving the call
    /// order of stateful transforms, and the transformed strings are then
    /// assembled forward in one pass. A `prepare` closure runs once over all
    /// matches in ascending document order before the transforms; use it for
    /// state that must follow source order (figure numbering).
    /// Transforms MUST read only their own match and capture groups; they must
    /// not depend on replacements produced for other matches. `protectAutolinks`
    /// consults the preceding text only through the destination index built from
    /// this original source, and `renderImages` pre-assigns figures in
    /// `prepare` and reads them by label.
    private func replaceMatches(
        in source: String,
        pattern: String,
        linkCandidates: Bool = false,
        trace: InlineSourceTrace? = nil,
        prepare: ((NSTextCheckingResult, String) -> Void)? = nil,
        transform: (NSTextCheckingResult, String) -> String
    ) -> String {
        guard let regex = MarkdownRegex.expression(pattern) else {
            return source
        }

        let nsRange = NSRange(source.startIndex..<source.endIndex, in: source)
        let matches = linkCandidates
            ? MarkdownLinkSyntax.candidateRanges(in: source, includeImageMarker: pattern.hasPrefix("!"), input: .protectedEscapes).compactMap {
                regex.firstMatch(in: source, options: .anchored, range: $0)
            }
            : regex.matches(in: source, range: nsRange)
        guard !matches.isEmpty else { return source }

        if let prepare {
            for match in matches {
                prepare(match, source)
            }
        }

        var replacements = [String](repeating: "", count: matches.count)
        for (offset, match) in matches.enumerated().reversed() {
            replacements[offset] = transform(match, source)
        }

        var result = ""
        var mapped: [(NSRange, String)] = []
        result.reserveCapacity(source.utf8.count)
        var cursor = source.startIndex

        for (offset, match) in matches.enumerated() {
            guard let range = Range(match.range, in: source),
                  range.lowerBound >= cursor else { continue }
            result.append(contentsOf: source[cursor..<range.lowerBound])
            result.append(replacements[offset])
            if trace != nil { mapped.append((match.range, replacements[offset])) }
            cursor = range.upperBound
        }
        result.append(contentsOf: source[cursor...])
        trace?.apply(mapped, to: source)

        return result
    }

    private func firstMatch(in source: String, pattern: String) -> NSTextCheckingResult? {
        guard let regex = MarkdownRegex.expression(pattern) else {
            return nil
        }

        return regex.firstMatch(
            in: source,
            range: NSRange(source.startIndex..<source.endIndex, in: source)
        )
    }

    private func matchText(_ match: NSTextCheckingResult, in source: String) -> String {
        guard let range = Range(match.range, in: source) else { return "" }
        return String(source[range])
    }

    /// The string for a capture group, or nil when the group did not participate.
    private func capture(_ match: NSTextCheckingResult, _ index: Int, in source: String) -> String? {
        let nsRange = match.range(at: index)
        guard nsRange.location != NSNotFound, let range = Range(nsRange, in: source) else { return nil }
        return String(source[range])
    }

    /// The first capture group of the first match of `pattern` in `source`, if any.
    private func firstCapture(in source: String, pattern: String) -> String? {
        guard let match = firstMatch(in: source, pattern: pattern) else { return nil }
        return capture(match, 1, in: source)
    }

    private func escapeHTML(_ source: String) -> String {
        HTMLEscaping.escape(source)
    }

    private func escapeAttribute(_ source: String) -> String {
        HTMLEscaping.escapeAttribute(source)
    }
}

/// A page's `<script>` elements in run order, with the policy source each needs.
private struct PageScripts {
    let assetMode: RenderAssetMode
    private(set) var elements: [String] = []
    private(set) var sources: [String] = []

    mutating func add(_ asset: BundledWebAsset) {
        elements.append(assetMode.script(asset))
        sources.append(assetMode.scriptSource(asset))
    }

    mutating func addInline(_ code: String) {
        elements.append(InlineScript.element(code))
        sources.append(InlineScript.hashSource(code))
    }
}

/// Bundles the document-wide inline state threaded through block rendering into
/// the inline pipeline: footnotes, citations, and cross-references. Carrying one
/// value keeps the block-builder signatures stable as inline features are added.
private struct InlineContext {
    let footnotes: FootnoteContext
    let citations: CitationContext
    let crossReferences: CrossReferenceContext
    var references: [String: LinkReference] = [:]
    var config: RenderConfig = .init()
    var budget = MarkdownParsingBudget()
}

/// A fenced code-block info string that should render as a diagram rather than
/// as code. The raw case value is the lower-cased Markdown info string.
private enum DiagramKind: String {
    case mermaid
    case flow
    case sequence

    init?(infoString: String) {
        let normalized = infoString.trimmingCharacters(in: .whitespaces).lowercased()
        self.init(rawValue: normalized)
    }

    var cssClass: String {
        switch self {
        case .mermaid:
            return PreviewClass.diagramMermaid
        case .flow:
            return PreviewClass.diagramFlow
        case .sequence:
            return PreviewClass.diagramSequence
        }
    }
}

/// The nearest-opener rule for inline link and image destinations (`](…`),
/// applied one Unicode scalar at a time — the unit the inline patterns match, so
/// a combining mark after a parenthesis does not hide it. A `(` straight after
/// `]` opens a destination, and the first unescaped `)` that brings the paren
/// balance back below that `(` closes it. A position is inside a destination
/// when the most recent opener before it has not closed, so the state is the
/// global balance plus the open opener's level. A backslash skips the next unit
/// for balance purposes, but a raw `](` still opens when its `]` is escaped,
/// matching the original backward search.
///
/// ``LinkDestinationIndex`` replays the rule over a whole string for random
/// access. ``VerbatimSpanScanner`` feeds it the scan's output prefix, so link
/// syntax inside an already-claimed span reads as one opaque unit, as that
/// span's placeholder token does for every later pass.
private struct LinkDestinationTracker {
    enum Unit {
        case backslash
        case openParen
        case closeParen
        case closeBracket
        case other

        init(_ scalar: Unicode.Scalar) {
            switch scalar {
            case "\\": self = .backslash
            case "(": self = .openParen
            case ")": self = .closeParen
            case "]": self = .closeBracket
            default: self = .other
            }
        }
    }

    enum Event {
        case opened
        case closed
    }

    private var balance = 0
    /// The balance just after the open opener's `(`, while it is open.
    private var openLevel: Int?
    private var afterBracket = false
    private var escaping = false

    var isInsideDestination: Bool { openLevel != nil }

    /// Whether `text` holds a raw `](`, without which no destination can open.
    /// Both scalars are ASCII, so a byte walk decides it — far cheaper than a
    /// substring search on this per-paragraph path.
    static func mayOpenDestination(in text: String) -> Bool {
        var previous: UInt8 = 0
        for byte in text.utf8 {
            if byte == UInt8(ascii: "("), previous == UInt8(ascii: "]") { return true }
            previous = byte
        }
        return false
    }

    @discardableResult
    mutating func consume(_ unit: Unit) -> Event? {
        if escaping {
            escaping = false
            afterBracket = unit == .closeBracket
            return nil
        }

        let opensDestination = afterBracket
        afterBracket = false
        switch unit {
        case .backslash:
            escaping = true
        case .openParen:
            balance += 1
            if opensDestination {
                openLevel = balance
                return .opened
            }
        case .closeParen:
            balance -= 1
            if let level = openLevel, balance < level {
                openLevel = nil
                return .closed
            }
        case .closeBracket:
            afterBracket = true
        case .other:
            break
        }
        return nil
    }
}

/// A precomputed view of inline link and image destinations for one inline
/// pass (autolinks): ``LinkDestinationTracker`` replayed over the text once,
/// recording each opener's start (just after its `(`) and its close. A lookup
/// binary-searches the opener at or before a position and reports whether that
/// position lies before the close. An opener still open when the next one
/// appears keeps a `nil` close: every later lookup consults the newer opener,
/// so the older one's eventual close cannot matter.
private struct LinkDestinationIndex {
    private struct Span {
        let start: String.Index
        var close: String.Index?
    }

    private let spans: [Span]

    init(scanning text: String) {
        // Most inline passes contain no link syntax at all; skip the scalar walk
        // (and its allocations) in that common case.
        guard LinkDestinationTracker.mayOpenDestination(in: text) else {
            spans = []
            return
        }

        let scalars = text.unicodeScalars
        var tracker = LinkDestinationTracker()
        var spans: [Span] = []
        var cursor = scalars.startIndex
        while cursor < scalars.endIndex {
            let next = scalars.index(after: cursor)
            switch tracker.consume(.init(scalars[cursor])) {
            case .opened:
                spans.append(Span(start: next, close: nil))
            case .closed:
                spans[spans.count - 1].close = cursor
            case nil:
                break
            }
            cursor = next
        }
        self.spans = spans
    }

    func contains(_ index: String.Index) -> Bool {
        guard !spans.isEmpty else { return false }

        var low = 0
        var high = spans.count
        while low < high {
            let middle = (low + high) / 2
            if spans[middle].start <= index {
                low = middle + 1
            } else {
                high = middle
            }
        }
        guard low > 0 else { return false }

        let span = spans[low - 1]
        guard let close = span.close else { return true }
        return index < close
    }
}

/// One inline code span or inline math span claimed by ``VerbatimSpanScanner``.
private struct VerbatimSpan {
    enum Kind {
        case code
        case dollarMath
        case parenMath
    }

    let kind: Kind
    /// The whole span, delimiters included.
    let range: Range<String.Index>
    /// The verbatim content between the delimiters.
    let content: Range<String.Index>
}

/// Claims inline code spans, `$...$` math, and `\(...\)` math in one
/// left-to-right scan over Unicode scalars, so delimiter ownership follows
/// reading order: the earliest opener with a valid closer owns its span, and
/// nothing inside it is reinterpreted. Independent sequential passes could not
/// establish that — `$x$` inside `\(\text{$x$}\)` was claimed first and
/// restored as nested HTML, so the outer TeX silently lost its dollar signs.
///
/// Each delimiter keeps the guards the former regex passes encoded:
/// - A code span opens at a maximal backtick run and closes at the next run of
///   exactly the same length; a run with no such closer is literal.
/// - `$` opens when it is not preceded by `$` or `\` and not followed by
///   whitespace or `$`. It closes at the first `$` that is not preceded by
///   whitespace and not followed by `$`; any other `$` ends the attempt.
/// - `\(` opens when its backslash is not preceded by a backslash and does not
///   sit inside a link or image destination, and closes at the first `\)`; an
///   empty span is literal.
/// - Inside both math forms a backslash pairs with the next scalar, so `\$`
///   and `\)` cannot close early and TeX commands stay intact; a backslash
///   before a line terminator or at the end ends the attempt.
///
/// Code spans bind tighter than math, as the former pass order made them: a
/// math span may contain a whole code span, whose backticks are then TeX
/// source, but never closes inside one, so the code span in "costs $5, set
/// `$HOME`" survives. Between the two math forms reading order decides, and
/// the other form's delimiters inside an owned span are plain TeX.
///
/// The scan is linear. Backtick runs are paired once up front. A failed `$`
/// attempt stops at the first `$` it reaches, and no later `$` opener lies
/// before that point. A failed `\(` attempt records where it stopped, because
/// every later opener before that point reads the same items from its own
/// content start and would fail the same way.
private struct VerbatimSpanScanner {
    private struct CodeSpan {
        let content: Range<String.Index>
        let end: String.Index
    }

    private let scalars: String.UnicodeScalarView
    /// Code spans keyed by the index of their opening run.
    private let codeSpans: [String.Index: CodeSpan]
    /// `nil` when the text holds no `](`, so no `\(` can sit in a destination.
    private var destinations: LinkDestinationTracker?
    /// `\(` attempts opening before this index fail without reading.
    private var parenFailureFrontier: String.Index?
    private var spans: [VerbatimSpan] = []

    static func spans(in text: String) -> [VerbatimSpan] {
        guard mayOpenSpan(text) else { return [] }
        var scanner = VerbatimSpanScanner(text)
        scanner.scan()
        return scanner.spans
    }

    private init(_ text: String) {
        scalars = text.unicodeScalars
        codeSpans = Self.pairCodeSpans(in: scalars)
        if LinkDestinationTracker.mayOpenDestination(in: text) {
            destinations = LinkDestinationTracker()
        }
    }

    /// Whether `text` holds a backtick, a `$`, or a `\(`, the only places a span
    /// can open. One byte walk, since all three are ASCII.
    private static func mayOpenSpan(_ text: String) -> Bool {
        var previous: UInt8 = 0
        for byte in text.utf8 {
            if byte == UInt8(ascii: "`") || byte == UInt8(ascii: "$")
                || (byte == UInt8(ascii: "(") && previous == UInt8(ascii: "\\")) {
                return true
            }
            previous = byte
        }
        return false
    }

    /// Pairs backtick runs left to right as the code-span grammar does: a maximal
    /// run opens, the next run of exactly the same length closes, and a run with
    /// no such successor is literal. Successors are found in one right-to-left
    /// sweep, so no run rescans the text for its closer.
    private static func pairCodeSpans(in scalars: String.UnicodeScalarView) -> [String.Index: CodeSpan] {
        var runs: [(start: String.Index, end: String.Index, length: Int)] = []
        var cursor = scalars.startIndex
        while let start = scalars[cursor...].firstIndex(of: "`") {
            var end = start
            var length = 0
            while end < scalars.endIndex, scalars[end] == "`" {
                end = scalars.index(after: end)
                length += 1
            }
            runs.append((start, end, length))
            cursor = end
        }
        guard runs.count > 1 else { return [:] }

        var successors = [Int?](repeating: nil, count: runs.count)
        var latestByLength: [Int: Int] = [:]
        for index in runs.indices.reversed() {
            successors[index] = latestByLength[runs[index].length]
            latestByLength[runs[index].length] = index
        }

        var codeSpans: [String.Index: CodeSpan] = [:]
        var index = 0
        while index < runs.count {
            guard let closer = successors[index] else {
                index += 1
                continue
            }
            codeSpans[runs[index].start] = CodeSpan(content: runs[index].end..<runs[closer].start, end: runs[closer].end)
            index = closer + 1
        }
        return codeSpans
    }

    private mutating func scan() {
        var cursor = scalars.startIndex
        while cursor < scalars.endIndex {
            let scalar = scalars[cursor]
            if let span = span(openingWith: scalar, at: cursor) {
                spans.append(span)
                // The claimed span becomes one placeholder token downstream.
                destinations?.consume(.other)
                cursor = span.range.upperBound
            } else {
                destinations?.consume(.init(scalar))
                cursor = scalars.index(after: cursor)
            }
        }
    }

    private mutating func span(openingWith scalar: Unicode.Scalar, at start: String.Index) -> VerbatimSpan? {
        switch scalar {
        case "`":
            return codeSpans[start].map { VerbatimSpan(kind: .code, range: start..<$0.end, content: $0.content) }
        case "$":
            let previous = precedingScalar(start)
            guard previous != "$", previous != "\\" else { return nil }
            return dollarMath(openingAt: start)
        case "\\":
            let next = scalars.index(after: start)
            guard next < scalars.endIndex, scalars[next] == "(", precedingScalar(start) != "\\",
                  destinations?.isInsideDestination != true else { return nil }
            return parenMath(openingAt: start)
        default:
            return nil
        }
    }

    private func precedingScalar(_ index: String.Index) -> Unicode.Scalar? {
        index > scalars.startIndex ? scalars[scalars.index(before: index)] : nil
    }

    private func dollarMath(openingAt start: String.Index) -> VerbatimSpan? {
        let contentStart = scalars.index(after: start)
        guard contentStart < scalars.endIndex,
              scalars[contentStart] != "$",
              !scalars[contentStart].properties.isWhitespace else { return nil }

        var cursor = contentStart
        while cursor < scalars.endIndex {
            guard scalars[cursor] == "$" else {
                guard let next = contentItemEnd(at: cursor) else { return nil }
                cursor = next
                continue
            }
            // Content cannot hold a bare `$`: the first one closes or ends the attempt.
            let end = scalars.index(after: cursor)
            guard !scalars[scalars.index(before: cursor)].properties.isWhitespace,
                  end == scalars.endIndex || scalars[end] != "$" else { return nil }
            return VerbatimSpan(kind: .dollarMath, range: start..<end, content: contentStart..<cursor)
        }
        return nil
    }

    private mutating func parenMath(openingAt start: String.Index) -> VerbatimSpan? {
        if let frontier = parenFailureFrontier, start < frontier { return nil }

        let contentStart = scalars.index(start, offsetBy: 2)
        var cursor = contentStart
        while cursor < scalars.endIndex {
            // The closer is tried only after at least one content item.
            if cursor > contentStart, scalars[cursor] == "\\" {
                let next = scalars.index(after: cursor)
                if next < scalars.endIndex, scalars[next] == ")" {
                    return VerbatimSpan(kind: .parenMath, range: start..<scalars.index(after: next), content: contentStart..<cursor)
                }
            }
            guard let next = contentItemEnd(at: cursor) else { break }
            cursor = next
        }
        parenFailureFrontier = cursor
        return nil
    }

    /// The end of the math-content item at `cursor`: a whole code span, a
    /// backslash and the scalar it escapes, or one scalar. A backslash right
    /// before a code span stands alone, because code binds tighter and the code
    /// span is the next item. `nil` when a backslash has nothing it may escape —
    /// a line terminator or the end of the text — which ends the attempt, as the
    /// `\\.` alternative did in the former patterns.
    private func contentItemEnd(at cursor: String.Index) -> String.Index? {
        let scalar = scalars[cursor]
        let next = scalars.index(after: cursor)
        if scalar == "`" {
            return codeSpans[cursor]?.end ?? next
        }
        guard scalar == "\\" else { return next }
        guard next < scalars.endIndex else { return nil }

        let escaped = scalars[next]
        if escaped == "`", codeSpans[next] != nil { return next }
        return Self.isLineTerminator(escaped) ? nil : scalars.index(after: next)
    }

    /// The scalars a regular-expression `.` does not match.
    private static func isLineTerminator(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0A...0x0D, 0x85, 0x2028, 0x2029:
            return true
        default:
            return false
        }
    }
}

/// Holds the three parallel facts inline rendering swaps out for placeholder
/// tokens so they survive HTML-escaping and the later regex passes untouched:
/// the rendered `fragments`, the authored `sources` (recovered by bare-URL and
/// reference-link matching, and by attribute text), and the indexes marked
/// `literals` (escapes and entities, which stand for plain text: bare-URL
/// matching reads through them and attribute text emits their rendered form).
/// A reference type so the ordered pipeline passes share one accumulator.
///
/// Every source is HTML-escaped authored text, matching the escaped text the
/// later passes see, so any mix of sources and literal fragments is safe in a
/// double-quoted attribute value.
///
/// `restore(in:)`, `source(in:)`, and `attributeText(in:)` share one linear
/// resolver. Tokens have the form `\u{E000}<nonce><n>\u{E000}`, and
/// `protect` is append-only: an entry at index N can only contain tokens with
/// index < N. The resolver expands each entry once against already-expanded
/// lower indexes (the `expandedCount` watermark), then scans the requested text
/// once and replaces each token by direct index lookup.
///
/// The nonce is random per protector and never reaches the output, so author
/// text cannot spell one of its tokens: a typed placeholder spelling, malformed
/// or well-formed, stays literal wherever it lands, including inside a fragment
/// rebuilt from authored source. Typed tokens once resolved to real fragments,
/// which let a small document re-insert large fragments many times and repeat
/// a link next to arbitrary text.
private final class InlineProtector {
    private var fragments: [String] = []
    private var sources: [String] = []
    private var literals: Set<Int> = []
    private var expanded: [Bool] = []

    static let sentinelScalar: Unicode.Scalar = "\u{E000}"
    /// The sentinel as a Character, for the guard's fast-path check.
    static let sentinelCharacter = Character(String(sentinelScalar))

    /// What a token holds between its opening sentinel and its index: this
    /// protector's nonce, three private-use scalars (about 38 bits) other than
    /// the sentinel. It is shorter than the fixed `MD2-` it replaces; a longer
    /// nonce (ASCII hex) made every token longer for each later pass to scan,
    /// and token-dense lines measurably slower.
    private let tokenPrefix: String
    private let tokenPrefixScalars: [Unicode.Scalar]

    init() {
        var prefix = ""
        for _ in 0..<3 {
            prefix.unicodeScalars.append(Unicode.Scalar(UInt32.random(in: 0xE001...0xF8FF))!)
        }
        tokenPrefix = prefix
        tokenPrefixScalars = Array(prefix.unicodeScalars)
    }

    /// Stores `fragment` and returns the private-use-area token standing in for it.
    /// `source` is the HTML-escaped authored spelling the fragment replaces; it
    /// may contain tokens of earlier entries, which resolve to their sources.
    func protect(_ fragment: String, source: String, literal: Bool = false) -> String {
        let token = "\(Self.sentinelCharacter)\(tokenPrefix)\(fragments.count)\(Self.sentinelCharacter)"
        if literal { literals.insert(fragments.count) }
        sources.append(source)
        fragments.append(fragment)
        expanded.append(false)
        return token
    }

    /// Returns `text` with every source token replaced by the authored spelling.
    func source(in text: String) -> String {
        resolve(text, emitting: .source)
    }

    func isLiteral(_ index: Int) -> Bool { literals.contains(index) }

    /// Returns `text` with every fragment token replaced by its rendered HTML.
    func restore(in text: String) -> String {
        resolve(text, emitting: .fragment)
    }

    /// Returns escaped `text` as a double-quoted attribute value (image `alt`,
    /// link `title`): escapes and entities resolve to the literal they stand
    /// for, and every other construct keeps its authored spelling, so renderer
    /// markup never reaches the attribute.
    func attributeText(in text: String) -> String {
        resolve(text, emitting: .attributeText)
    }

    private enum Emission {
        case fragment
        case source
        /// Chooses a view per top-level token; `ensureExpanded` has already
        /// resolved nested tokens in both views.
        case attributeText
    }

    private func resolve(_ text: String, emitting: Emission) -> String {
        guard text.unicodeScalars.contains(Self.sentinelScalar) else { return text }
        return resolveTokens(in: text, limit: fragments.count, emitting: emitting)
    }

    /// Expands `target` and every lower entry it reaches, iteratively. Entries
    /// that no reachable text references stay unexpanded, so a discarded
    /// fragment cannot amplify memory: a crafted token DAG hidden in a
    /// discarded attribute is never materialized.
    private func ensureExpanded(_ target: Int) {
        if expanded[target] { return }
        var stack: [Int] = [target]
        while let index = stack.last {
            if expanded[index] {
                stack.removeLast()
                continue
            }
            let pending = tokenIndices(in: fragments[index], limit: index)
                + tokenIndices(in: sources[index], limit: index)
            let unexpanded = pending.filter { !expanded[$0] }
            if unexpanded.isEmpty {
                fragments[index] = resolveTokens(in: fragments[index], limit: index, emitting: .fragment)
                sources[index] = resolveTokens(in: sources[index], limit: index, emitting: .source)
                expanded[index] = true
                stack.removeLast()
            } else {
                stack.append(contentsOf: unexpanded)
            }
        }
    }

    /// One forward scan. Tokens with an index below `limit` are expanded on
    /// demand; everything else is copied literally, including malformed tokens
    /// and indexes at or above the limit. The scan uses Unicode scalars so a
    /// combining mark after the sentinel cannot hide a well-formed token.
    ///
    /// Each literal run is copied as `String(text[run])`: slicing keeps the
    /// scalar-aligned bounds exact even mid-grapheme, and the copy rescans its
    /// bytes, so restored output that is all ASCII keeps the stdlib's ASCII
    /// flag. Both alternatives are slower overall. Appending through
    /// `unicodeScalars` re-encodes scalar by scalar (about 20× slower on
    /// token-dense text). Appending the `Substring` directly inherits the
    /// flags of the whole text, which holds non-ASCII sentinels, so the output
    /// loses the ASCII fast path for every later `NSRange` conversion.
    private func resolveTokens(in text: String, limit: Int, emitting: Emission) -> String {
        guard text.unicodeScalars.contains(Self.sentinelScalar) else { return text }

        var result = ""
        result.reserveCapacity(text.utf8.count)
        var cursor = text.startIndex
        while let token = firstToken(in: text, from: cursor, limit: limit) {
            result.append(String(text[cursor..<token.range.lowerBound]))
            ensureExpanded(token.index)
            result.append(entry(token.index, emitting: emitting))
            cursor = token.range.upperBound
        }
        result.append(String(text[cursor...]))
        return result
    }

    private func tokenIndices(in text: String, limit: Int) -> [Int] {
        var indices: [Int] = []
        var cursor = text.startIndex
        while let token = firstToken(in: text, from: cursor, limit: limit) {
            indices.append(token.index)
            cursor = token.range.upperBound
        }
        return indices
    }

    private func entry(_ index: Int, emitting: Emission) -> String {
        switch emitting {
        case .fragment: return fragments[index]
        case .source: return sources[index]
        case .attributeText: return isLiteral(index) ? fragments[index] : sources[index]
        }
    }

    /// The first token at or after `start` whose index is below `limit`, found
    /// the way the resolver reads tokens: a token is consumed whole, so its
    /// closing sentinel cannot open another, and any other sentinel is one
    /// literal scalar. This is the one token scan; the resolver passes its
    /// entry count as `limit`, and callers that only locate tokens pass none.
    func firstToken(
        in text: String,
        from start: String.Index,
        limit: Int = .max
    ) -> (index: Int, range: Range<String.Index>)? {
        let scalars = text.unicodeScalars
        var cursor = start
        while let sentinel = scalars[cursor...].firstIndex(of: Self.sentinelScalar) {
            if let token = token(at: sentinel, in: text), token.index < limit { return token }
            cursor = scalars.index(after: sentinel)
        }
        return nil
    }

    /// Parses `\u{E000}<nonce><canonical decimal>\u{E000}` starting at
    /// `start`, with this protector's nonce; this is the one token grammar.
    /// Only ASCII digits count. Leading zeros, overflow, and a missing closing
    /// sentinel are malformed and leave the text literal. Scalar-based so a
    /// following combining mark does not change the token.
    func token(at start: String.Index, in text: String) -> (index: Int, range: Range<String.Index>)? {
        let scalars = text.unicodeScalars
        guard start < scalars.endIndex, scalars[start] == Self.sentinelScalar else { return nil }
        var cursor = scalars.index(after: start)
        for expected in tokenPrefixScalars {
            guard cursor < scalars.endIndex, scalars[cursor] == expected else { return nil }
            cursor = scalars.index(after: cursor)
        }

        var value = 0
        var digits = 0
        var leadingZero = false
        while cursor < scalars.endIndex {
            let scalar = scalars[cursor]
            guard scalar.value >= 0x30, scalar.value <= 0x39 else { break }
            let digit = Int(scalar.value - 0x30)
            if digits == 0 { leadingZero = digit == 0 }
            if value > (Int.max - digit) / 10 { return nil }
            value = value * 10 + digit
            digits += 1
            cursor = scalars.index(after: cursor)
        }

        guard digits > 0, !(leadingZero && digits > 1),
              cursor < scalars.endIndex, scalars[cursor] == Self.sentinelScalar else { return nil }
        return (value, start..<scalars.index(after: cursor))
    }
}

private struct ListItem {
    /// The parsed marker number for ordered items, including zero.
    let number: Int?
    let checked: Bool?
    let text: String
    /// Raw leading-indentation width in columns (a tab counts as 4). Used to
    /// derive nesting depth when building nested lists.
    let indent: Int
    /// Column where the item's content begins (marker indent + marker width).
    /// A continuation line must reach this column to belong to the item, so a
    /// line indented past the marker but short of the content column (CommonMark
    /// example 255: `- one` then ` two`) stays a sibling paragraph.
    let contentIndent: Int
    /// Absolute 1-based source line of the item, so a task checkbox can carry
    /// the line a preview click must toggle (`data-md2-task-line`).
    let line: Int
    /// Raw index into the `lines` array the item was collected from. Lets
    /// `listBlock` map an `items` index back to a source line after blank lines
    /// between items have been absorbed into a single (loose) list.
    let lineIndex: Int
    /// Block-content lines under the item's marker, in source order. Structural
    /// indentation is normalized in original columns; code text remains literal.
    /// `buildList` dedents and renders these as the item's body so nested block
    /// content stays inside the `<li>` instead of leaking to the top-level walk.
    var continuation: [String] = []
}

private enum TableAlignment {
    case left
    case center
    case right

    var htmlAttribute: String {
        switch self {
        case .left:
            return #" style="text-align:left""#
        case .center:
            return #" style="text-align:center""#
        case .right:
            return #" style="text-align:right""#
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// Document-wide footnote state. Footnotes need shared, order-dependent
/// bookkeeping that the stateless per-block inline rendering cannot provide:
/// definitions are collected up front, references are numbered by first
/// appearance, and each reference site gets a unique anchor so the trailing
/// footnotes section can link back to every occurrence.
private final class FootnoteContext {
    /// label -> raw content lines, populated by the definition pre-scan.
    private var definitions: [String: [String]] = [:]
    /// label -> 1-based source line of the definition, for preview anchoring.
    private var definitionLines: [String: Int] = [:]
    /// Referenced labels in first-reference order; the index + 1 is the number.
    private var order: [String] = []
    /// label -> number of references seen so far (drives back-reference anchors).
    private var counts: [String: Int] = [:]
    /// label -> sanitized, document-unique anchor base, computed once.
    private var anchorBases: [String: String] = [:]
    private var usedAnchorBases: Set<String> = []

    var hasDefinitions: Bool { !definitions.isEmpty }
    var hasReferences: Bool { !order.isEmpty }
    var referencedLabels: [String] { order }

    func define(label: String, content: [String], line: Int? = nil) {
        // First definition wins, mirroring common Markdown footnote behavior.
        if definitions[label] == nil {
            definitions[label] = content
            definitionLines[label] = line
        }
    }

    func content(for label: String) -> [String]? {
        definitions[label]
    }

    func definitionLine(for label: String) -> Int? {
        definitionLines[label]
    }

    func referenceCount(for label: String) -> Int {
        counts[label, default: 0]
    }

    /// Records a reference to `label`. Returns the display number and the
    /// reference/definition anchors, or `nil` when the label has no definition
    /// (so the caller leaves the `[^id]` text literal).
    func registerReference(_ label: String) -> (number: Int, refAnchor: String, defAnchor: String)? {
        guard definitions[label] != nil else { return nil }

        let number: Int
        if let existing = order.firstIndex(of: label) {
            number = existing + 1
        } else {
            order.append(label)
            number = order.count
        }

        let occurrence = counts[label, default: 0] + 1
        counts[label] = occurrence

        let base = anchorBase(for: label)
        let refAnchor = occurrence == 1 ? "fnref-\(base)" : "fnref-\(base)-\(occurrence)"
        return (number, refAnchor, "fn-\(base)")
    }

    /// A slugified, document-unique anchor base for a label, stable across calls.
    func anchorBase(for label: String) -> String {
        if let existing = anchorBases[label] { return existing }

        var slug = ""
        var lastWasDash = false
        for scalar in label.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                slug.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash {
                slug.append("-")
                lastWasDash = true
            }
        }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let stem = slug.isEmpty ? "fn" : slug

        var candidate = stem
        var suffix = 2
        while usedAnchorBases.contains(candidate) {
            candidate = "\(stem)-\(suffix)"
            suffix += 1
        }

        usedAnchorBases.insert(candidate)
        anchorBases[label] = candidate
        return candidate
    }
}

extension MarkdownRenderer {
    static func sourceStructure(_ lines: [MarkdownSourceLine], collectingInline: Bool = false) -> MarkdownSourceStructure? {
        let fragments = lines.enumerated().map {
            MarkdownSourceStructure.Fragment(line: $0.offset, offset: $0.element.offset, body: $0.element.body)
        }
        var result = MarkdownSourceStructure(count: lines.count)
        let budget = MarkdownParsingBudget()
        let renderer = MarkdownRenderer()
        renderer.walkSource(fragments, parent: nil, listContinuation: false, budget: budget,
                            collectingInline: collectingInline, into: &result)
        return budget.exhausted || Task.isCancelled || !result.complete ? nil : result
    }

    private func walkSource(_ fragments: [MarkdownSourceStructure.Fragment], parent: Int?, listContinuation: Bool,
                            budget: MarkdownParsingBudget, collectingInline: Bool, into result: inout MarkdownSourceStructure) {
        let lines = fragments.map(\.body)
        guard budget.enter(lines: lines) else { return }
        defer { budget.leave() }
        var index = 0

        func record(_ range: Range<Int>, kind: MarkdownSourceStructure.Kind, parent: Int?) {
            for position in range {
                let source = fragments[position]
                result.rows[source.line] = .init(kind: kind, parent: parent, blockStart: fragments[range.lowerBound].line,
                                                 bodyOffset: source.offset)
            }
        }

        while index < lines.count, result.complete, !budget.exhausted, !Task.isCancelled {
            let line = lines[index]
            let trimmed = line.trimmedMarkdownLine
            let start = index
            let fragment = fragments[start]
            if trimmed.isEmpty {
                index += 1
                record(start..<index, kind: .blank, parent: parent)
                continue
            }
            if index == 0, trimmed == "---",
               let matter = frontMatterBlock(from: lines, startIndex: index, renderContent: false) {
                index = matter.nextIndex
                record(start..<index, kind: .opaque, parent: parent)
                continue
            }
            if !listContinuation || !MarkdownLine.isIndentedCode(line) {
                if let fence = fencedCodeBlock(from: lines, startIndex: index, renderContent: false) {
                    index = fence.nextIndex
                    record(start..<index, kind: .literal, parent: parent)
                    continue
                }
                if MarkdownLine.isBlockquote(trimmed) {
                    index = blockquoteEnd(from: lines, startIndex: index)
                    let scope = result.append(.quote, row: fragment.line, parent: parent)
                    let nested = fragments[start..<index].map {
                        $0.replacingPrefix(with: MarkdownLine.blockquoteContent($0.body.trimmedMarkdownLine))
                    }
                    if let first = nested.first, quoteAlertKind(first.body) != nil {
                        record(start..<start + 1, kind: .opaque, parent: scope)
                        walkSource(Array(nested.dropFirst()), parent: scope, listContinuation: false, budget: budget,
                                   collectingInline: collectingInline, into: &result)
                    } else {
                        walkSource(nested, parent: scope, listContinuation: false, budget: budget,
                                   collectingInline: collectingInline, into: &result)
                    }
                    continue
                }
            }
            if let code = indentedCodeBlock(from: lines, startIndex: index, renderContent: false) {
                index = code.nextIndex
                record(start..<index, kind: .literal, parent: parent)
                continue
            }
            if let formula = mathBlockContent(from: lines, startIndex: index) {
                index = formula.nextIndex
                record(start..<index, kind: .formula, parent: parent)
                continue
            }
            if let definition = LinkReference.parse(lines, at: index) {
                index = definition.next
                record(start..<index, kind: .opaque, parent: parent)
                continue
            }
            if trimmed == "[TOC]" {
                index += 1
                record(start..<index, kind: .opaque, parent: parent)
                continue
            }
            if let table = tableShape(from: lines, startIndex: index) {
                index = table.end
                if collectingInline {
                    for i in start..<index where i != start + 1 {
                        let row = fragments[i]
                        var cells: [[MarkdownSourceStructure.Fragment]] = []
                        _ = splitTableLine(row.body) { cell, offset in
                            guard !cell.isEmpty else { return }
                            cells.append([.init(line: row.line, offset: row.offset + offset, body: cell)])
                        }
                        result.inlineUnits.append(contentsOf: cells)
                    }
                }
                if index < lines.count, let caption = parseTableCaption(lines[index]) {
                    let location = (lines[index] as NSString).range(of: caption.caption, options: .literal).location
                    if collectingInline, location != NSNotFound {
                        let row = fragments[index]
                        result.inlineUnits.append([.init(line: row.line, offset: row.offset + location, body: caption.caption)])
                    }
                    index += 1
                }
                record(start..<index, kind: .table, parent: parent)
                continue
            }
            if index + 1 < lines.count, MarkdownLine.setextHeadingLevel(in: lines[index + 1]) != nil {
                let current = lines[index].trimmedMarkdownLine
                if !current.isEmpty, MarkdownLine.heading(in: current) == nil,
                   MarkdownLine.fenceMarker(in: current) == nil, !MarkdownLine.isBlockquote(current),
                   !MarkdownLine.isHorizontalRule(current), parseListItem(current) == nil {
                    index += 2
                    record(start..<index, kind: .heading, parent: parent)
                    if collectingInline { result.inlineUnits.append([fragment]) }
                    continue
                }
            }
            if let heading = MarkdownLine.heading(in: line) {
                index += 1
                record(start..<index, kind: .heading, parent: parent)
                if collectingInline { result.inlineUnits.append([fragment.replacingPrefix(with: heading.title)]) }
                continue
            }
            if MarkdownLine.isHorizontalRule(line) {
                index += 1
                record(start..<index, kind: .rule, parent: parent)
                continue
            }
            if let end = footnoteDefinitionBlock(from: lines, startIndex: index) {
                index = end
                record(start..<index, kind: .opaque, parent: parent)
                continue
            }
            if parseListItem(line) != nil {
                let run = collectListItems(from: lines, startIndex: index)
                let levels = nestingLevels(for: run.items)
                var stack: [Int] = []
                index = run.nextIndex
                record(start..<index, kind: .blank, parent: parent)
                for (item, level) in zip(run.items, levels) {
                    guard level < MarkdownParsingBudget.maximumDepth else {
                        result.complete = false
                        return
                    }
                    if stack.count > level { stack.removeSubrange(level...) }
                    let row = fragments[item.lineIndex]
                    let sourceParent = stack.last ?? parent
                    let node = result.append(.item(contentColumn: item.contentIndent), row: row.line, parent: sourceParent)
                    stack.append(node)
                    record(item.lineIndex..<item.lineIndex + 1, kind: .item, parent: sourceParent)
                    if collectingInline, LinkReference.parse([item.text], at: 0) == nil {
                        result.inlineUnits.append([row.replacingPrefix(with: item.text)])
                    }
                    if !item.continuation.isEmpty {
                        let dedented = stripListIndent(item.continuation, contentIndent: item.contentIndent)
                        let content = dedented.components(separatedBy: "\n")
                        let first = item.lineIndex + 1
                        let subrows = zip(fragments[first..<first + content.count], content).map { $0.replacingPrefix(with: $1) }
                        walkSource(subrows, parent: node, listContinuation: true, budget: budget,
                                   collectingInline: collectingInline, into: &result)
                    }
                }
                continue
            }
            let end = paragraphEnd(from: lines, startIndex: index)
            index = max(start + 1, end)
            record(start..<index, kind: end == start ? .opaque : .paragraph, parent: parent)
            if collectingInline, end > start {
                result.inlineUnits.append(Array(fragments[start..<end]))
            }
        }
    }
}

package struct MarkdownInlineSyntaxRanges {
    package var inlineCode: [NSRange] = []
    package var strike: [NSRange] = []
    struct Token: Equatable {
        let span: NSRange
        let editable: NSRange?
        let signature: String?
        let rawTag: String?
        let isBlock: Bool
    }

    var tokens: [Token] = []
    var literal: [NSRange] = []
    var rows: [MarkdownSourceStructure.Row] = []
    var complete = true
}

extension MarkdownRenderer {
    /// Syntax spans in original UTF-16 coordinates. The emphasis pass sees a
    /// single non-delimiter token for each protected construct.
    package static func inlineSyntaxRanges(_ source: String, checkingContext: Bool = false) -> MarkdownInlineSyntaxRanges {
        var result = MarkdownInlineSyntaxRanges()
        if !checkingContext, !source.utf8.contains(where: { $0 == 96 || $0 == 126 }) { return result }
        if !checkingContext, let local = lineLocalInlineRanges(in: source) {
            return local
        }
        let lines = MarkdownSourceLine.scan(source)
        guard let structure = sourceStructure(lines, collectingInline: true) else {
            result.complete = false
            return result
        }
        let renderer = MarkdownRenderer()
        let rawLines = lines.map(\.body)
        let budget = MarkdownParsingBudget()
        var references: [String: LinkReference] = [:]
        renderer.collectLinkReferences(rawLines, into: &references, budget: budget)
        let metadataLines = renderer.metadataLines(from: rawLines, budget: budget)
        let footnotes = FootnoteContext()
        renderer.collectFootnoteDefinitions(metadataLines, into: footnotes)
        let citations = CitationContext(entries: [:], style: .authorYear)
        let crossReferences = CrossReferenceContext(numberAllEquations: false)
        let context = InlineContext(footnotes: footnotes, citations: citations, crossReferences: crossReferences,
                                    references: references, budget: budget)
        if checkingContext {
            result.rows = structure.rows
            for (line, row) in zip(lines, structure.rows) where row.kind == .literal || row.kind == .formula || row.kind == .opaque {
                result.literal.append(NSRange(location: line.offset, length: line.end - line.offset))
            }
        }
        let recorder = InlineSourceTrace.Recorder()
        for unit in structure.inlineUnits where !budget.exhausted && !Task.isCancelled {
            guard checkingContext || unit.contains(where: { fragment in
                fragment.body.utf8.contains(96) || fragment.body.utf8.contains(126)
                    || (footnotes.hasDefinitions && fragment.body.utf8.contains(91))
            }) else { continue }
            let mapped = InlineSourceMap(unit)
            let trace = InlineSourceTrace(positions: mapped.offsets, recorder: recorder)
            _ = renderer.inlineHTML(mapped.text, context: context, trace: trace)
        }
        for label in footnotes.referencedLabels where !budget.exhausted && !Task.isCancelled {
            guard let oneBased = footnotes.definitionLine(for: label),
                  let definition = renderer.parseFootnoteDefinition(from: metadataLines, startIndex: oneBased - 1)
            else { continue }
            let fragments = definition.content.enumerated().compactMap { index, body -> MarkdownSourceStructure.Fragment? in
                let row = lines[oneBased - 1 + index]
                let visible = body.trimmingCharacters(in: .whitespaces)
                guard !visible.isEmpty else { return nil }
                let range = (row.body as NSString).range(of: visible, options: [.backwards, .literal])
                guard range.location != NSNotFound else { return nil }
                return .init(line: oneBased - 1 + index, offset: row.offset + range.location, body: visible)
            }
            let mapped = InlineSourceMap(fragments, separator: " ")
            let trace = InlineSourceTrace(positions: mapped.offsets, recorder: recorder)
            _ = renderer.inlineHTML(mapped.text, context: InlineContext(footnotes: FootnoteContext(), citations: citations,
                crossReferences: crossReferences, references: references, budget: budget), trace: trace)
        }
        result.complete = !budget.exhausted && !Task.isCancelled && recorder.complete
        result.inlineCode = recorder.code.sorted { $0.location < $1.location }
        result.strike = recorder.strike.sorted { $0.location < $1.location }
        result.tokens = recorder.tokens.sorted { $0.span.location < $1.span.location }
        return result
    }

    /// A document with no container, reference, or math boundary that can claim
    /// these lines can resolve complete code pairs without tracing the block
    /// tree. Unclaimed backticks can pair across a soft break, so they still
    /// require the full walk.
    private static func lineLocalInlineRanges(in source: String) -> MarkdownInlineSyntaxRanges? {
        var contiguous = source
        return contiguous.withUTF8 { bytes in
            if bytes.count >= MarkdownParsingBudget.maximumWork / 3 || bytes.starts(with: [45, 45, 45]) { return nil }
            var result = MarkdownInlineSyntaxRanges()
            let recorder = InlineSourceTrace.Recorder()
            let renderer = MarkdownRenderer()
            var cursor = 0
            var offset = 0
            var previousPipe = false
            while cursor < bytes.count {
                let first = bytes[cursor]
                if first == 32 || first == 9 || first == 62 || first == 60 || first == 36 || first == 92 {
                    return nil
                }
                if first == 0xC2 || first == 0xE1 || first == 0xE2 || first == 0xE3 {
                    let width = first < 0xE0 ? 2 : 3
                    guard cursor + width <= bytes.count else { return nil }
                    let scalar = String(decoding: bytes[cursor..<cursor + width], as: UTF8.self).unicodeScalars.first
                    if let scalar, CharacterSet.whitespaces.contains(scalar) { return nil }
                }
                let lineStart = cursor
                let lineOffset = offset
                var runs = 0
                var opener = NSRange()
                var closer = NSRange()
                var pipe = false
                var alignment = true
                var complex = false
                var definition = false
                var hasStrike = false
                while cursor < bytes.count {
                    let byte = bytes[cursor]
                    if byte == 10 || byte == 13 { break }
                    switch byte {
                    case 96:
                        let beginning = offset
                        repeat {
                            offset += 1
                            cursor += 1
                        } while cursor < bytes.count && bytes[cursor] == 96
                        let count = offset - beginning
                        if beginning == lineOffset, count >= 3 { return nil }
                        runs += 1
                        if runs == 1 { opener = NSRange(location: beginning, length: count) }
                        if runs == 2 { closer = NSRange(location: beginning, length: count) }
                        alignment = false
                        continue
                    case 126:
                        if cursor + 1 < bytes.count, bytes[cursor + 1] == 126 {
                            if cursor == lineStart, cursor + 2 < bytes.count, bytes[cursor + 2] == 126 { return nil }
                            hasStrike = true
                        }
                    case 124: pipe = true
                    case 58: definition = first == 91
                    case 36, 60, 91, 92, 93: complex = true
                    default: break
                    }
                    alignment = alignment && (byte == 45 || byte == 124 || byte == 58 || byte == 32 || byte == 9)
                    // Only a scalar's leading byte advances the UTF-16 index.
                    if byte < 128 || byte >= 192 { offset += byte >= 240 ? 2 : 1 }
                    cursor += 1
                }
                if definition || (previousPipe && alignment && cursor > lineStart) { return nil }
                previousPipe = pipe
                if complex && (runs != 0 || hasStrike) || (runs != 0 && (runs != 2 || opener.length != closer.length)) {
                    // An unclaimed opener can match after a soft break. Rich
                    // inline syntax can change which code spans remain visible.
                    return nil
                }
                if hasStrike {
                    let line = String(decoding: bytes[lineStart..<cursor], as: UTF8.self)
                    let mapped = InlineSourceMap([.init(line: 0, offset: lineOffset, body: line)])
                    let trace = InlineSourceTrace(positions: mapped.offsets, recorder: recorder)
                    _ = renderer.inlineHTML(mapped.text, trace: trace)
                } else if runs == 2 {
                    recorder.code.append(NSRange(location: opener.location, length: NSMaxRange(closer) - opener.location))
                }
                if cursor < bytes.count {
                    let terminator = bytes[cursor]
                    offset += 1
                    cursor += 1
                    if terminator == 13, cursor < bytes.count, bytes[cursor] == 10 {
                        offset += 1
                        cursor += 1
                    }
                }
                if Task.isCancelled { return nil }
            }
            result.inlineCode = recorder.code
            result.strike = recorder.strike
            result.complete = recorder.complete
            return result
        }
    }
}

private struct InlineSourceMap {
    private(set) var text = ""
    private(set) var offsets: [NSRange] = []

    init(_ fragments: [MarkdownSourceStructure.Fragment], separator: String = "\n") {
        for (index, piece) in fragments.enumerated() {
            let original = piece.body as NSString
            let hardBreak = fragments.count > 1 && piece.body.hasSuffix("\\")
            let withoutBreak = hardBreak ? String(piece.body.dropLast()) : piece.body
            let contents = withoutBreak.trimmingCharacters(in: .whitespaces)
            let first = contents.isEmpty ? 0 : original.range(of: contents, options: .literal).location
            let count = contents.utf16.count
            text += contents
            for local in 0..<count {
                offsets.append(NSRange(location: piece.offset + first + local, length: 1))
            }
            if index < fragments.count - 1 {
                text += separator
                offsets.append(NSRange(location: piece.offset + original.length, length: 0))
            }
        }
    }

}

/// The renderer's existing passes report which authored UTF-16 positions
/// survived each replacement. Generated wrappers and protected tokens retain
/// the bounds of the construct that produced them.
private final class InlineSourceTrace {
    final class Recorder {
        var code: [NSRange] = []
        var strike: [NSRange] = []
        var tokens: [MarkdownInlineSyntaxRanges.Token] = []
        var complete = true
    }

    private var positions: [NSRange]
    private let recorder: Recorder
    private var overrides: [NSRange: [NSRange]] = [:]

    init(positions: [NSRange], recorder: Recorder) {
        self.positions = positions
        self.recorder = recorder
    }

    private func project(_ range: NSRange) -> NSRange? {
        guard range.location >= 0, range.location < positions.count, range.length > 0,
              range.length <= positions.count - range.location else { return nil }
        let start = positions[range.location].location
        let end = NSMaxRange(positions[NSMaxRange(range) - 1])
        return NSRange(location: start, length: max(0, end - start))
    }

    func child(_ range: NSRange) -> InlineSourceTrace? {
        guard range.location >= 0, range.location <= positions.count,
              range.length <= positions.count - range.location else { return nil }
        return .init(positions: Array(positions[range.location..<NSMaxRange(range)]), recorder: recorder)
    }

    func recordToken(_ range: NSRange, editable: NSRange? = nil, signature: String? = nil,
                     rawTag: String? = nil, isBlock: Bool = false) {
        guard let span = project(range) else { return }
        let label = editable.flatMap(project)
        recorder.tokens.append(.init(span: span, editable: label, signature: signature, rawTag: rawTag, isBlock: isBlock))
    }

    func recordCode(_ range: NSRange) {
        if let span = project(range) { recorder.code.append(span) }
    }

    func recordStrike(_ range: NSRange) {
        if let span = project(range) { recorder.strike.append(span) }
    }

    func retain(_ content: NSRange, replacing whole: NSRange, prefix: String = "", suffix: String = "",
                shrinkingEscapedSpacesIn source: String? = nil) {
        guard let span = project(whole), let child = child(content) else { return }
        if let source {
            let text = source as NSString
            var replacements: [(NSRange, String)] = []
            var cursor = 0
            while cursor < text.length {
                let found = text.range(of: "\\ ", options: .literal, range: NSRange(location: cursor, length: text.length - cursor))
                if found.location == NSNotFound { break }
                replacements.append((found, " "))
                cursor = NSMaxRange(found)
            }
            child.apply(replacements, to: source)
        }
        overrides[whole] = Array(repeating: span, count: prefix.utf16.count)
            + child.positions + Array(repeating: span, count: suffix.utf16.count)
    }

    func recordWithLiteralSuffix(_ whole: NSRange, token: String, suffix: String, signature: String) {
        let suffixLength = suffix.utf16.count
        let protected = NSRange(location: whole.location, length: whole.length - suffixLength)
        guard let span = project(protected) else { return }
        recordToken(protected, signature: signature)
        overrides[whole] = Array(repeating: span, count: token.utf16.count)
            + positions[NSMaxRange(protected)..<NSMaxRange(whole)]
    }

    func apply(_ edits: [(NSRange, String)], to source: String) {
        guard !edits.isEmpty else { return }
        let original = source as NSString
        guard original.length == positions.count else {
            recorder.complete = false
            return
        }
        var updated: [NSRange] = []
        updated.reserveCapacity(positions.count)
        var cursor = 0
        for (range, replacement) in edits where range.location >= cursor {
            guard let span = project(range) else { continue }
            updated.append(contentsOf: positions[cursor..<range.location])
            if let replacementPositions = overrides[range], replacementPositions.count == replacement.utf16.count {
                updated.append(contentsOf: replacementPositions)
            } else if original.substring(with: range) == replacement {
                updated.append(contentsOf: positions[range.location..<NSMaxRange(range)])
            } else {
                updated.append(contentsOf: repeatElement(span, count: replacement.utf16.count))
            }
            cursor = NSMaxRange(range)
        }
        updated.append(contentsOf: positions[cursor...])
        positions = updated
        overrides.removeAll(keepingCapacity: true)
    }

    func escapeHTML(in text: String) {
        var offset = 0
        var edits: [(NSRange, String)] = []
        for scalar in text.unicodeScalars {
            if scalar.isASCII {
                let character = String(scalar)
                let escaped = HTMLEscaping.escape(character)
                if escaped != character { edits.append((NSRange(location: offset, length: 1), escaped)) }
            }
            offset += scalar.value > 0xFFFF ? 2 : 1
        }
        apply(edits, to: text)
    }
}
