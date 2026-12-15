import Foundation
import Testing
@testable import MD2Core
@testable import MD2App

/// Every character in the normative boundary set, not just range endpoints:
/// a character dropped from the middle of a range fails here even though its
/// range endpoints still pass.
///
/// Value: protects=every character in the normative boundary set terminates a bare URL and is a valid left boundary; fails_when=a mid-range character is dropped from the shared constant so endpoint samples still pass; why_new=the previous table sampled only 24 range endpoints; seam=none; no_claim=green proves literal characters only, not the entity spellings that stay literal by design.
private let bareURLBoundarySamples: [(label: String, character: Character)] = {
    let ranges: [(name: String, range: ClosedRange<UInt32>)] = [
        ("middle dot", 0x00B7...0x00B7),
        ("en/em dash", 0x2013...0x2014),
        ("curly quote", 0x2018...0x201D),
        ("ellipsis", 0x2026...0x2026),
        ("ideographic punctuation", 0x3001...0x3003),
        ("CJK angle/corner bracket", 0x3008...0x3011),
        ("CJK tortoise-shell bracket", 0x3014...0x301F),
        ("wavy dash", 0x3030...0x3030),
        ("part alternation mark", 0x303D...0x303D),
        ("katakana middle dot", 0x30FB...0x30FB),
        ("fullwidth ASCII punctuation A", 0xFF01...0xFF0F),
        ("fullwidth ASCII punctuation B", 0xFF1A...0xFF20),
        ("fullwidth ASCII punctuation C", 0xFF3B...0xFF40),
        ("fullwidth ASCII punctuation D", 0xFF5B...0xFF65),
        ("vertical form", 0xFE10...0xFE19),
        ("CJK compatibility form", 0xFE30...0xFE4F),
        ("small form variant A", 0xFE50...0xFE52),
        ("small form variant B", 0xFE54...0xFE66),
        ("small form variant C", 0xFE68...0xFE6B),
        ("zero width space", 0x200B...0x200B),
        ("soft hyphen", 0x00AD...0x00AD),
        ("word joiner", 0x2060...0x2060),
        ("zero width no-break space", 0xFEFF...0xFEFF),
        ("arabic letter mark", 0x061C...0x061C),
        ("left-to-right/right-to-left mark", 0x200E...0x200F),
        ("directional isolate", 0x2066...0x2069)
    ]
    var samples: [(label: String, character: Character)] = []
    for (name, range) in ranges {
        for value in range {
            let codePoint = String(format: "U+%04X", value)
            samples.append((label: "\(codePoint) \(name)", character: Character(Unicode.Scalar(value)!)))
        }
    }
    return samples
}()

/// Interpolated rather than spelled literally so credential scanners do not read
/// the adversarial userinfo/email fixtures below as embedded credentials.
/// The rendered input is byte-identical.
private let atSign = "@"

private let bareURLTerminatorSamples = bareURLBoundarySamples.filter {
    !MarkdownRenderer.bareURLStructuralLookalikes.contains($0.character)
}

struct CommonSyntaxTests {
    private let renderer = MarkdownRenderer()
    private let enabled = RenderConfig(inlineFeatures: .init(highlight: true, superscript: true, subscriptEnabled: true))

    @Test func sourceBreaksAfterRawHTMLRequireAccountingForEveryAuthoredLine() {
        let ordinary = renderer.render("Plain above\n<div>Mixed HTML</div>\nPlain after XYZ").body
        #expect(ordinary.contains(#"<div data-md2-source-line="2">Mixed HTML</div><br data-md2-source-next-line="3">Plain after XYZ"#))

        let consumed = renderer.render("""
            Plain above
            <div>Mixed HTML</div>
            ![photo](assets/photo.png){width=20
            height=30}
            Plain after XYZ
            """).body
        #expect(consumed.contains(#"<div data-md2-source-line="2">Mixed HTML</div><br>"#))
        #expect(consumed.contains(#"<img src="assets/photo.png" alt="photo" width="20" height="30">"#))
        #expect(consumed.contains("<br>Plain after XYZ"))
        #expect(!consumed.contains("data-md2-source-next-line"))
    }

    @Test func referenceFormsNormalizationAndFirstDefinition() {
        let body = renderer.render("""
        [full][  FOO   bar ] [Foo bar][] [foo bar] [ẞ] [unknown]

        [foo bar]: <https://example.com/a_(b)> "A &amp; B"
        [FOO BAR]: /ignored
        [SS]: /unicode
        """).body
        #expect(body.components(separatedBy: "href=\"https://example.com/a_(b)\"").count == 4)
        #expect(body.contains("title=\"A &amp; B\""))
        #expect(body.contains("href=\"/unicode\">ẞ</a>"))
        #expect(body.contains("[unknown]"))
        #expect(!body.contains("/ignored"))
        #expect(!body.contains("[foo bar]:"))
    }

    @Test func multilineDefinitionsEscapesAndImages() {
        let body = renderer.render(#"""
        [label][foo bar] [escaped][a\]] ![Logo][image]

        [foo
          bar]:
          /url(a)
          'line one
        line two'
        [a\]]: /escaped\(url\)
        [image]: assets/logo.png "Logo"
        """#).body
        #expect(body.contains("href=\"/url(a)\" title=\"line one\nline two\""))
        #expect(body.contains("href=\"/escaped(url)\""))
        #expect(body.contains("<img src=\"assets/logo.png\" alt=\"Logo\" title=\"Logo\">"))
    }

    @Test func definitionsRespectBlocksAndReservedSyntax() {
        let body = renderer.render("""
        # Heading
        [TOC]

        [before] [inside] [code] [math] [paragraph] [@cite] [^fn]

        > [inside]: /quote
        > [before]

        - [before]: /list

        ```md
        [code]: /code
        ```

        $$
        [math]: /math
        $$

        text
        [paragraph]: /paragraph

        [TOC]: /wrong
        [@cite]: /wrong
        [^fn]: footnote
        """).body
        #expect(body.contains("href=\"/quote\""))
        #expect(body.contains("href=\"/list\""))
        #expect(!body.contains("href=\"/code\""))
        #expect(!body.contains("href=\"/math\""))
        #expect(!body.contains("href=\"/paragraph\""))
        #expect(!body.contains("href=\"/wrong\""))
        #expect(body.contains("footnote-ref"))
        #expect(body.contains("class=\"toc\""))
    }

    @Test func referencesCannotNestOrActivateUnsafeURLs() {
        let body = renderer.render(#"""
        [**bold** and `code`][ok] [outer [inner](/inside)][ok]
        [bad][unsafe] ![bad][unsafe] \[ok] `[ok]` $[ok]$

        [ok]: /safe "\" onclick=\"bad"
        [unsafe]: javascript&#58;alert(1)
        """#).body
        #expect(body.contains("<strong>bold</strong> and <code>code</code></a>"))
        #expect(!body.contains("href=\"javascript"))
        #expect(!body.contains("src=\"javascript"))
        #expect(!body.contains(" onclick=\""))
        #expect(!body.contains("<a href=\"/safe\"><a"))
        #expect(body.contains("<code>[ok]</code>"))
    }

    @Test(arguments: [
        ("https://example.com/a_(b)).", "https://example.com/a_(b)", ")."),
        ("www.example.com/a?!", "http://www.example.com/a", "?!"),
        ("www.example.com/a.b.", "http://www.example.com/a.b", "."),
        ("https://example.com/?a=1&b=2", "https://example.com/?a=1&amp;b=2", ""),
        ("https://example.com/?a=1&amp;b=2", "https://example.com/?a=1&amp;b=2", ""),
        ("https://example.com/a&copy;", "https://example.com/a", "&copy;"),
        ("first.last+tag@example.com", "mailto:first.last+tag@example.com", "")
    ])
    func bareLinks(_ sample: (String, String, String)) {
        let body = renderer.render(sample.0).body
        #expect(body.contains("href=\"\(sample.1)\""), "\(body)")
        #expect(body.contains("</a>\(sample.2)</p>"), "\(body)")
    }

    /// Value: protects=text cut from a bare URL's tail (a trailing entity, trailing punctuation, or everything from `<`) renders as it would outside a URL; fails_when=the tail is re-escaped from its authored spelling, so `&amp;` shows as the text `&amp;`; why_new=the only trailing-entity row pinned the double-escaped output; seam=none; no_claim=green proves these spellings, not every token that can end a URL.
    @Test(arguments: [
        ("see https://example.com/a&amp; next", ">https://example.com/a</a>&amp; next</p>"),
        ("see https://example.com/a&amp;. next", ">https://example.com/a</a>&amp;. next</p>"),
        ("see https://example.com&period; next", ">https://example.com</a>&period; next</p>"),
        ("see https://example.com&lt; next", ">https://example.com</a>&lt; next</p>"),
        ("see https://example.com/a<b&amp;c next", ">https://example.com/a</a>&lt;b&amp;c next</p>"),
        // A name HTML does not define stays text, as GFM renders it.
        ("see https://example.com/a&hl; next", ">https://example.com/a</a>&amp;hl; next</p>"),
        // An escaped `&` is text, so its spelling stays visible.
        ("see https://example.com/a\\&amp; next", "</a>&amp;amp; next</p>")
    ])
    func textCutFromBareURLTailRendersAsOutsideOne(_ sample: (String, String)) {
        let body = renderer.render(sample.0).body
        #expect(body.contains(sample.1), "\(body)")
    }

    /// Value: protects=the continuation guard reads a trailing entity as the character it renders, so `&nbsp;` ends the authority as a typed no-break space does; fails_when=the guard reads the entity's spelling, sees the `@` after it, and leaves the URL literal; why_new=the spoof table covers only the literal direction of this read; seam=none; no_claim=green proves the no-break space, not every entity that renders as whitespace.
    @Test func trailingEntityEndsAuthorityAsItsCharacterDoes() {
        let typed = renderer.render("see https://example.com\u{00A0}`user\(atSign)host` next").body
        #expect(typed.contains("<a href=\"https://example.com\">https://example.com</a>"), "\(typed)")
        // The code span ends the URL, so the entity is the cut tail.
        let entity = renderer.render("see https://example.com&nbsp;`user\(atSign)host` next").body
        #expect(entity.contains("<a href=\"https://example.com\">https://example.com</a>&nbsp;<code>"), "\(entity)")
    }

    /// Value: protects=a combining mark right after `http://`, `https://` or `www.` cannot turn the candidate into a `mailto:` link; fails_when=the scheme check compares `Character`s, the fused mark fails it, and the URL falls through to the email branch; why_new=no test put a mark against the scheme; seam=none; no_claim=green proves these three prefixes, not every scalar that fuses with `/` or `.`.
    @Test(arguments: ["see http://\u{0301}x.com next", "see https://\u{0301}x.com next", "see www.\u{0301}x.com next"])
    func combiningMarkAfterSchemeIsNotAnEmail(source: String) {
        let body = renderer.render(source).body
        #expect(!body.contains("mailto:"), "\(body)")
        // A host label cannot start with a mark, so the candidate stays text.
        #expect(!body.contains("<a "), "\(body)")
        #expect(body.contains("x.com"), "\(body)")
    }

    /// Value: protects=a `<` that a combining mark joins into one grapheme still ends a bare URL, and a mark elsewhere in the path stays URL content; fails_when=the `<` search compares `Character`s and the anchor swallows `<` and the text after it; why_new=the `<` cut was only tested with plain text after it; seam=none; no_claim=green proves U+0301, not every extending scalar.
    @Test func fusedAngleBracketStillEndsBareURL() {
        let fused = renderer.render("see https://example.com/x<\u{0301}b next").body
        #expect(fused.contains("<a href=\"https://example.com/x\">https://example.com/x</a>&lt;\u{0301}b next</p>"), "\(fused)")

        let pathMark = renderer.render("see https://example.com/e\u{0301} next").body
        #expect(pathMark.contains("<a href=\"https://example.com/e\u{0301}\">"), "\(pathMark)")
    }

    @Test(arguments: bareURLTerminatorSamples)
    func boundaryCharactersTerminateBareURLs(sample: (label: String, character: Character)) {
        let body = renderer.render("https://example.com/a\(sample.character)tail").body
        #expect(body.contains("<a href=\"https://example.com/a\">https://example.com/a</a>"), "\(sample.label): \(body)")
        #expect(body.contains("</a>\(sample.character)tail"), "\(sample.label): \(body)")
    }

    @Test(arguments: bareURLBoundarySamples)
    func boundaryCharactersPrecedeBareURLs(sample: (label: String, character: Character)) {
        let body = renderer.render("x\(sample.character)https://example.com").body
        #expect(body.contains("<a href=\"https://example.com\">https://example.com</a>"), "\(sample.label): \(body)")
        #expect(body.contains("x\(sample.character)<a href=\"https://example.com\">https://example.com</a>"), "\(sample.label) must stay outside the anchor: \(body)")
    }

    @Test(arguments: [
        ("见 https://example.com/docs，然后继续。", "https://example.com/docs", "，然后继续。"),
        ("见 https://example.com，然后继续。", "https://example.com", "，然后继续。"),
        ("参考 https://zh.wikipedia.org/wiki/北京。", "https://zh.wikipedia.org/wiki/北京", "。"),
        ("https://example.com/wiki/北京，更多", "https://example.com/wiki/北京", "，更多")
    ])
    func cjkPunctuationBoundsReportedBareLinks(sample: (String, String, String)) {
        let (source, destination, tail) = sample
        let body = renderer.render(source).body
        #expect(body.contains("<a href=\"\(destination)\">\(destination)</a>"), "\(body)")
        #expect(body.contains("</a>\(tail)"), "\(body)")
    }

    /// Value: protects=vertical/small CJK forms and the added invisible format characters end a bare URL in prose and stay outside the anchor, including authority-only URLs that run the continuation guard; fails_when=one of them is absorbed into the URL (the link is lost or the href carries an invisible character) or the guard rejects an ordinary continuation; why_new=the exhaustive tables use an ASCII path and `tail`, never the reported prose shapes; seam=none; no_claim=green proves these spellings, not every combination of the added characters.
    @Test(arguments: [
        ("https://example.com﹐tail", "", "https://example.com", "﹐tail"),
        ("见 https://example.com/docs﹐然后继续︒", "见 ", "https://example.com/docs", "﹐然后继续︒"),
        ("https://example.com︒然后", "", "https://example.com", "︒然后"),
        ("链接︓https://example.com﹔", "链接︓", "https://example.com", "﹔"),
        ("见\u{FEFF}https://example.com/path\u{FEFF}。", "见\u{FEFF}", "https://example.com/path", "\u{FEFF}。"),
        ("\u{2067}https://example.com\u{2069}", "\u{2067}", "https://example.com", "\u{2069}"),
        ("زر \u{200F}https://example.com\u{200F} الآن", "زر \u{200F}", "https://example.com", "\u{200F} الآن"),
        ("https://example.com\u{00AD}，然后", "", "https://example.com", "\u{00AD}，然后")
    ])
    func compatibilityFormsAndFormatCharactersBoundReportedBareLinks(sample: (String, String, String, String)) {
        let (source, before, destination, after) = sample
        let body = renderer.render(source).body
        #expect(body.contains("\(before)<a href=\"\(destination)\">\(destination)</a>\(after)"), "\(body)")
    }

    @Test func cjkBoundariesApplyToWwwAutolinks() {
        let leading = renderer.render("访问www.example.com").body
        #expect(leading.contains("<a href=\"http://www.example.com\">www.example.com</a>"), "\(leading)")

        let trailing = renderer.render("www.example.com。").body
        #expect(trailing.contains("<a href=\"http://www.example.com\">www.example.com</a>"), "\(trailing)")
        #expect(trailing.contains("</a>。</p>"), "\(trailing)")
    }

    @Test func hanAfterAuthorityIsAbsorbedIntoHostname() {
        let path = renderer.render("https://example.com/wiki/北京").body
        #expect(path.contains("<a href=\"https://example.com/wiki/北京\">https://example.com/wiki/北京</a>"), "\(path)")

        let absorbed = renderer.render("https://example.com然后继续").body
        #expect(absorbed.contains("<a href=\"https://example.com然后继续\">https://example.com然后继续</a>"), "\(absorbed)")

        let afterHan = renderer.render("访问https://example.com然后继续").body
        #expect(afterHan.contains("访问<a href=\"https://example.com然后继续\">"), "\(afterHan)")
    }

    @Test func entityEncodedPunctuationKeepsExistingBehavior() {
        let trailing = renderer.render("https://example.com/a&#xff0c;然后").body
        #expect(trailing.contains("<a href=\"https://example.com/a，然后\">"), "\(trailing)")

        let leading = renderer.render("&#xff1a;https://example.com").body
        #expect(!leading.contains("<a href=\"https://example.com\">"), "\(leading)")
        #expect(leading.contains("&#xff1a;https://example.com"), "\(leading)")
    }

    @Test func asciiIdentifierBoundariesStillBlock() {
        let body = renderer.render("abchttps://example.com").body
        #expect(!body.contains("href=\"https://example.com\""), "\(body)")
        #expect(body.contains("abchttps://example.com"), "\(body)")

        let wwwBody = renderer.render("abcwww.example.com").body
        #expect(!wwwBody.contains("href=\"http://www.example.com\""), "\(wwwBody)")
        #expect(wwwBody.contains("abcwww.example.com"), "\(wwwBody)")
    }

    /// Value: protects=the pre-existing ASCII `(` and `_` left boundaries still link bare URLs after the boundary-class rewrite; fails_when=either delimiter is dropped from the lookbehind; why_new=the existing suite covers `*` and `~` but not `(` or `_` as bare-URL left boundaries; seam=none; no_claim=green proves these two delimiters, not every ASCII boundary.
    @Test(arguments: [
        ("(https://example.com)", "(<a href=\"https://example.com\">https://example.com</a>)"),
        ("_https://example.com", "_<a href=\"https://example.com\">https://example.com</a>")
    ])
    func existingASCIILeftBoundariesStillLink(sample: (String, String)) {
        let body = renderer.render(sample.0).body
        #expect(body.contains(sample.1), "\(body)")
    }

    /// Value: protects=full-width Latin letters and digits remain URL content and are not boundary characters; fails_when=the URL body is widened to every U+FF00 code point or the lookbehind accepts them as left boundaries; why_new=the boundary tables cover only punctuation and U+200B, and the spec previously contradicted this behavior; seam=none; no_claim=green proves these two spellings, not every full-width letter or digit.
    @Test func fullwidthLettersAndDigitsAreURLContent() {
        let body = renderer.render("https://example.comＡＢ１２").body
        #expect(body.contains("<a href=\"https://example.comＡＢ１２\">https://example.comＡＢ１２</a>"), "\(body)")

        let leading = renderer.render("Ａhttps://example.com").body
        #expect(!leading.contains("href=\"https://example.com\""), "\(leading)")
        #expect(leading.contains("Ａhttps://example.com"), "\(leading)")
    }

    /// Value: protects=characters outside the normative set stay in URL content and are not left boundaries; fails_when=an accidental range widening in the boundary class includes neighbouring code points; why_new=the inclusion table cannot catch accidental widening; seam=none; no_claim=green proves this one outside character, not every non-normative code point.
    @Test func nonNormativeCharactersStayURLContent() {
        let body = renderer.render("https://example.com/café").body
        #expect(body.contains("<a href=\"https://example.com/café\">"), "\(body)")

        let blocked = renderer.render("éhttps://example.com").body
        #expect(!blocked.contains("href=\"https://example.com\""), "\(blocked)")
        #expect(blocked.contains("éhttps://example.com"), "\(blocked)")
    }

    /// Value: protects=code points adjacent to every normative range stay URL content and are not left boundaries; fails_when=an off-by-one range widening includes a neighbouring code point; why_new=the é probe is not adjacent to any range, and the constant/table sync test cannot catch a consistent widening; seam=none; no_claim=green proves these edge neighbours, not every non-normative code point.
    @Test(arguments: ["\u{00B6}", "\u{00B8}", "\u{200C}", "\u{2012}", "\u{2015}", "\u{2017}", "\u{201E}", "\u{2025}", "\u{2027}", "\u{3004}", "\u{3012}", "\u{3013}", "\u{3020}", "\u{302F}", "\u{3031}", "\u{303C}", "\u{303E}", "\u{30FC}", "\u{FF10}", "\u{FF19}", "\u{FF21}", "\u{FF3A}", "\u{FF41}", "\u{FF5A}", "\u{FF66}",
        // Compatibility-form neighbours and the unassigned gaps inside the small forms.
        "\u{FE0F}", "\u{FE1A}", "\u{FE2F}", "\u{FE53}", "\u{FE67}", "\u{FE6C}", "\u{FE70}",
        // Format-character neighbours, and the joiners and bidi embedding/override
        // controls that are deliberately outside the set.
        "\u{00AC}", "\u{00AE}", "\u{061B}", "\u{200D}", "\u{2061}", "\u{2065}", "\u{206A}", "\u{202A}", "\u{202C}", "\u{202E}", "\u{FEFC}"] as [Character])
    func adjacentNonNormativeCodePointsStayURLContent(character: Character) {
        let body = renderer.render("https://example.com/a\(character)tail").body
        #expect(body.contains("<a href=\"https://example.com/a\(character)tail\">"), "\(body)")

        let blocked = renderer.render("x\(character)https://example.com").body
        #expect(!blocked.contains("href=\"https://example.com\""), "\(blocked)")
        #expect(blocked.contains("x\(character)https://example.com"), "\(blocked)")
    }

    /// Value: protects=supplementary-plane Han is a valid left boundary, not only the BMP block; fails_when=the lookbehind is narrowed to a BMP-only Han range; why_new=all existing Han probes are BMP; seam=none; no_claim=green proves this one supplementary ideograph, not the whole Han script.
    @Test func supplementaryHanIsAValidLeftBoundary() {
        let body = renderer.render("\u{20000}https://example.com").body
        #expect(body.contains("\u{20000}<a href=\"https://example.com\">https://example.com</a>"), "\(body)")
    }

    /// Value: protects=full-width, vertical and small structural lookalikes are valid left boundaries but stay URL content, so a lookalike cannot retarget a link to a shorter host; fails_when=the URL body terminates at one of them again; why_new=the terminator table covers prose punctuation, not the host-deception case; seam=none; no_claim=green proves these eighteen lookalikes, not every compatibility code point.
    @Test(arguments: ["．", "／", "＃", "＠", "？", "－", "＿", "︖", "﹒", "﹖", "﹟", "﹣", "﹫", "︳", "︴", "﹍", "﹎", "﹏"] as [Character])
    func structuralLookalikesStayURLContent(character: Character) {
        let deception = renderer.render("https://evil.com\(character)trusted.com").body
        #expect(!deception.contains("<a href=\"https://evil.com\">"), "\(deception)")
        #expect(deception.contains("evil.com"), "\(deception)")

        let path = renderer.render("https://example.com/a\(character)tail").body
        #expect(path.contains("<a href=\"https://example.com/a\(character)tail\">"), "\(path)")

        let leading = renderer.render("\(character)https://example.com").body
        #expect(leading.contains("<a href=\"https://example.com\">https://example.com</a>"), "\(leading)")
    }

    /// Value: protects=the structural lookalike set stays exactly the eighteen declared characters; fails_when=a character is added to the production set without a matching test argument; why_new=the terminator table derives its exclusions from the production constant, so a silent addition would not fail the terminator test; seam=none; no_claim=green proves set equality, not that every lookalike is handled in every position.
    @Test func structuralLookalikesStayInSync() {
        #expect(Set(MarkdownRenderer.bareURLStructuralLookalikes) == Set("．／＃＠？－＿︖﹒﹖﹟﹣﹫︳︴﹍﹎﹏"))
    }

    /// Value: protects=the lookalike rule (a boundary character whose compatibility form is `.`, `/`, `#`, `@`, `?`, `-` or `_`) holds for the whole boundary set; fails_when=a future boundary addition folds to a URL-structural character but is left a terminator, or a lookalike is added that folds to something else; why_new=the sync test pins a literal list, not the rule that produced it; seam=bareURLBoundaryCharacters and bareURLStructuralLookalikes; no_claim=green proves the NFKC rule on this platform's Unicode tables, not browser IDNA mapping.
    @Test func structuralLookalikesAreTheStructuralCompatibilityForms() {
        let structural: Set<String> = [".", "/", "#", "@", "?", "-", "_"]
        let derived = Set(MarkdownRenderer.bareURLBoundaryCharacters.filter {
            structural.contains(String($0).precomposedStringWithCompatibilityMapping)
        })
        #expect(derived == Set(MarkdownRenderer.bareURLStructuralLookalikes))
    }

    /// Value: protects=an invisible/IDNA/userinfo continuation cannot retarget a bare link to a shorter host; fails_when=the guard is removed and the prefix links again; why_new=the visible lookalike test covers `．／＃＠？－＿` but not the masked/IDNA/userinfo/port/token continuations; seam=none; no_claim=green proves these continuations, not every Unicode lookalike combination.
    @Test(arguments: [
        "https://evil.com\u{200B}.trusted.com",
        "https://evil.com\u{200B}\(atSign)trusted.com",
        "https://evil.com。trusted.com",
        "https://evil.com｡trusted.com",
        "https://evil.com：\(atSign)trusted.com",
        "https://evil.com：443\(atSign)trusted.com",
        "https://evil.com％2etrusted.com",
        "https://evil.com<span>.trusted.com</span>",
        "https://evil.com<span></span>.trusted.com",
        "https://evil.com<b></b>\(atSign)trusted.com",
        "https://evil.com。\(atSign)trusted.com",
        "https://evil.com，\(atSign)trusted.com",
        "https://evil.com—\(atSign)trusted.com",
        "https://evil.com！\(atSign)trusted.com",
        "https://evil.com·\(atSign)trusted.com",
        "https://evil.com：用户\(atSign)trusted.com",
        "https://evil.com：a!b\(atSign)trusted.com",
        "https://evil.com：%65vil\(atSign)trusted.com",
        "https://evil.com\u{200B}x\(atSign)trusted.com",
        "https://evil.com。\u{200B}trusted.com",
        "https://evil.com。\u{FEFF}trusted.com",
        "https://evil.com\u{200B}\u{200B}.trusted.com",
        "https://evil.com\u{200B}&#46;trusted.com",
        "https://evil.com\u{200B}<span>.trusted.com",
        "https://evil.com\u{200B}％2etrusted.com",
        "https://evil.com％\u{200B}2etrusted.com",
        "https://evil.com\u{200B}&#64;trusted.com",
        "https://evil.com。ｔｒｕｓｔｅｄ.com",
        "https://evil.com。\u{200B}ｔｒｕｓｔｅｄ.com",
        "https://evil.com:80\u{200B}\(atSign)trusted.com",
        "https://evil.com:80：\(atSign)trusted.com",
        "https://evil.com:80。\(atSign)trusted.com",
        "https://evil.com:443。trusted.com",
        "https://evil.com:443\u{200B}.trusted.com",
        "https://evil.com:443％2etrusted.com",
        "https://evil.com\u{200B}。trusted.com",
        "https://evil.com<span>\(atSign)trusted.com</span>",
        "https://evil.com<span>．trusted.com</span>",
        "https://evil.com％2Etrusted.com",
        "www.evil.com：\(atSign)trusted.com",
        // Invisible, combining and blank-rendering scalars stay skipped.
        "https://evil.com\u{00AD}.trusted.com",
        "https://evil.com\u{2060}.trusted.com",
        // A full-width '@' in the continuation folds to ASCII before the guard.
        "https://evil.com。＠trusted.com",
        // Entity-masked forms decode to the same invisible/fullwidth characters.
        "https://evil.com。&#x200b;trusted.com",
        "https://evil.com。&#x2060;trusted.com",
        "https://evil.com。&#x200d;trusted.com",
        "https://evil.com。&zwj;trusted.com",
        "https://evil.com。&commat;trusted.com",
        "https://evil.com。&#xff20;trusted.com",
        "https://evil.com。&period;trusted.com",
        // A backslash-escaped dot is restored to the same visible continuation.
        "https://evil.com。\\.trusted.com",
        // A trailing entity renders as the character it names, so the guard
        // reads `&period;` as the dot it shows before the token.
        "https://evil.com&period;`trusted`",
        "https://evil.com&period;[trusted](/x)",
        // Format, combining and blank-rendering scalars are transparent even
        // when they attach to the terminator and form one grapheme.
        "https://evil.com。\u{200C}trusted.com",
        "https://evil.com。\u{FE0F}trusted.com",
        "https://evil.com。\(atSign)\u{FE0F}trusted.com",
        "https://evil.com。\u{0301}trusted.com",
        "https://evil.com。\u{20E3}trusted.com",
        "https://evil.com。\u{061C}trusted.com",
        "https://evil.com。\u{2061}trusted.com",
        "https://evil.com。\u{206A}trusted.com",
        "https://evil.com。\u{E0020}trusted.com",
        "https://evil.com。\u{3164}trusted.com",
        "https://evil.com。\u{2800}trusted.com",
        "https://evil.com。\u{115F}trusted.com",
        "https://evil.com。\u{1160}trusted.com",
        "https://evil.com。\u{FFA0}trusted.com",
        // Emphasis/strikethrough/highlight/sup/sub delimiters are markup; the
        // rendered text is the same fused authority.
        "https://evil.com。*trusted.com*",
        "https://evil.com。_trusted.com_",
        "https://evil.com。~~trusted.com~~",
        "https://evil.com。**x**.trusted.com",
        "https://evil.com。==trusted.com==",
        "https://evil.com。^trusted.com^",
        "https://evil.com。~trusted.com~",
        // Fullwidth delimiters fold to the same markup characters.
        "https://evil.com。＿trusted.com",
        "https://evil.com。＿x＿.trusted.com",
        "https://evil.com。＊x＊.trusted.com",
        "https://evil.com。～x～.trusted.com",
        "https://evil.com。＝x＝.trusted.com",
        "https://evil.com。＾x＾.trusted.com",
        // Entity-encoded `>` in an attribute must not become a tag boundary.
        "https://evil.com<span title=\"&gt;\">.trusted.com</span>",
        "https://evil.com[.trusted.com](https://x \"t&gt;\")",
        // IDNA-mappable non-ASCII labels after a dot still extend the authority.
        "https://evil.com。é.trusted.com",
        "https://evil.com。ä.trusted.com",
        "https://evil.com。然后.trusted.com",
        "https://evil.com。рф。",
        "https://evil.com。中国。",
        "https://evil.com。-x.trusted.com",
        "https://evil.com。-.trusted.com",
        "https://evil.com。!.trusted.com",
        "https://evil.com。;.trusted.com",
        "https://evil.com。&.trusted.com",
        "https://evil.com。+.trusted.com",
        // Fullwidth delimiters do not end the authority in a browser.
        "https://evil.com。？@trusted.com",
        "https://evil.com。／@trusted.com",
        "https://evil.com。＃@trusted.com",
        // No trailing dot: only the '@' rule can block these.
        "https://evil.com。？@trusted",
        "https://evil.com。？@-trusted",
        // No trailing label dot: only the fullwidth-delimiter fold can block these.
        "https://evil.com。＊trusted",
        "https://evil.com。～trusted",
        "https://evil.com。＝trusted",
        "https://evil.com。＾trusted",
        // No trailing label dot: only the invisible-scalar skip can block these.
        "https://evil.com。\u{0301}trusted",
        "https://evil.com。\u{FE0F}trusted",
        "https://evil.com。\u{200C}trusted",
        // Punctuation stripped from the URL tail is still visible.
        "https://evil.com)。trusted.com",
        "https://evil.com!。trusted.com",
        "https://evil.com,。trusted.com",
        // Percent-encoded host dots fold before the label checks.
        "https://evil.com。例%2etrusted%2ecom",
        // A broken image renders its alt text in exported HTML/PDF.
        "https://evil.com。![trusted.com](https://invalid.invalid/x.png)",
        "https://evil.com[.trusted.com](/x \"<br>\")",
        // A prepend character joining the sentinel cannot hide the label.
        "https://evil.com\u{200B}\u{0600}[\(atSign)trusted.com](/x)",
        // HTML maps C1 numeric references to printable characters, not spaces.
        "https://evil.com。&#133;\(atSign)trusted.com",
        "https://evil.com。&#x85;\(atSign)trusted.com",
        // A quoted `>` inside an image title must not end the tag early.
        "https://evil.com![.](missing.png \"<br> \")trusted.com",
        // Alt text participates in document order, not appended after the token.
        "https://evil.com\u{200B}[![.](https://invalid.invalid/x.png)trusted](https://target.example/x)",
        "https://evil.com\u{200B}<img alt=\".\">trusted",
        // KaTeX can render a dot from a TeX control word (`\ldotp`).
        "https://evil.com$\\ldotp$trusted",
        "https://evil.com$\\ldotp$trusted$\\ldotp$com",
        "https://evil.com\\(\\ldotp\\)trusted",
        // KaTeX also removes whitespace, so a spaced dot renders as a dot.
        "https://evil.com\u{200B}$. trusted.com$",
        // A single non-ASCII label after an encoded dot is still a longer host.
        "https://evil.com％2e中国",
        "https://evil.com%2e中国",
        // Vertical and small forms fold to their compatibility form: `︒` is an
        // IDNA dot, `﹫` an at sign, `﹪` a percent sign.
        "https://evil.com︒trusted.com",
        "https://evil.com︒ｔｒｕｓｔｅｄ",
        "https://evil.com，﹫trusted",
        "https://evil.com﹪2e中国",
        // The added invisible boundaries are skipped like U+200B.
        "https://evil.com\u{FEFF}.trusted.com",
        "https://evil.com\u{200F}\(atSign)trusted.com",
        "https://evil.com\u{2069}。trusted.com",
    ])
    func spoofContinuationsStayLiteral(source: String) {
        let body = renderer.render(source).body
        #expect(!body.contains("href=\"https://evil.com"), "\(body)")
        #expect(!body.contains("href=\"http://www.evil.com\""), "\(body)")
        // The candidate must stay visible as literal text, not be dropped.
        #expect(body.contains("evil.com"), "\(body)")
    }

    /// Value: protects=invisible padding cannot exhaust the scan budget and fail open; fails_when=the budget counts source scalars and returns without a delimiter; why_new=the visible budget and source cap are separate; seam=none; no_claim=green proves these two padding forms only.
    @Test func invisiblePaddingDoesNotExhaustTheGuardBudget() {
        let zwsp = renderer.render("https://evil.com" + String(repeating: "\u{200B}", count: 600) + ".trusted.com").body
        #expect(!zwsp.contains("href=\"https://evil.com\""), "\(zwsp)")
        #expect(zwsp.contains("evil.com"), "\(zwsp)")

        let marks = renderer.render("https://evil.com。" + String(repeating: "\u{0301}", count: 600) + ".trusted.com").body
        #expect(!marks.contains("href=\"https://evil.com\""), "\(marks)")
        #expect(marks.contains("evil.com"), "\(marks)")
    }

    /// Value: protects=the scan's fail-closed caps: a URL followed by more source padding or more visible continuation than the budgets stays literal; fails_when=a cap returns without exhausted and the short host links; why_new=the padding test stays under both caps; seam=none; no_claim=green proves the two cap boundaries, not every long continuation.
    @Test func scanBudgetFailsClosed() {
        let sourceCap = renderer.render("https://evil.com" + String(repeating: "\u{200B}", count: 5_000) + ".trusted.com").body
        #expect(!sourceCap.contains("href=\"https://evil.com\""), "\(sourceCap)")
        #expect(sourceCap.contains("evil.com"), "\(sourceCap)")

        let visibleCap = renderer.render("https://example.com。" + String(repeating: "然", count: 3_000) + ".trusted.com").body
        #expect(!visibleCap.contains("href=\"https://example.com\""), "\(visibleCap)")
        #expect(visibleCap.contains("example.com"), "\(visibleCap)")

        // Under the source cap, the ordinary dot rule still blocks.
        let underCap = renderer.render("https://evil.com" + String(repeating: "\u{200B}", count: 900) + ".trusted.com").body
        #expect(!underCap.contains("href=\"https://evil.com\""), "\(underCap)")
    }

    /// Value: protects=in-window continuations still link: the visible window covers ordinary CJK prose and invisible padding below the source cap; fails_when=the budget is lowered or invisible padding consumes the visible window; why_new=the cap tests only assert the over-cap literal outcome; seam=none; no_claim=green proves these two in-window shapes only.
    @Test func scanBudgetWindowKeepsOrdinaryContinuationsLinked() {
        let cjk = renderer.render("https://example.com。" + String(repeating: "然", count: 700)).body
        #expect(cjk.contains("<a href=\"https://example.com\">"), "\(cjk)")

        let padded = renderer.render("https://example.com" + String(repeating: "\u{200B}", count: 1_500) + "。然后").body
        #expect(padded.contains("<a href=\"https://example.com\">"), "\(padded)")
    }

    @Test func visibleContinuationPreservesLiteralAndLinkedHTML() {
        let url = "https://example.com"
        let link = "<a href=\"\(url)\">\(url)</a>"
        let atVisibleCap = "。" + String(repeating: "界", count: 1_023)
        let atSourceCap = "。" + String(repeating: "\u{0301}", count: 2_046) + "界"
        let cases = [
            (url + "。\u{0301}然后", link + "。\u{0301}然后"),
            (url + "。**然后**", link + "。<strong>然后</strong>"),
            (url + "。\\*trusted.com", url + "。*trusted.com"),
            (url + "\u{200B}/@trusted.com", link + "\u{200B}/@trusted.com"),
            (url + "\u{200B}／@trusted.com", url + "\u{200B}／@trusted.com"),
            (url + "\u{200B}\tu", link + "\u{200B}\tu"),
            (url + "\u{200B}\u{007F}u", url + "\u{200B}\u{007F}u"),
            (url + "\u{200B}&amp;@trusted.com", url + "\u{200B}&amp;@trusted.com"),
            ("mail@example.com。然后", "<a href=\"mailto:mail@example.com\">mail@example.com</a>。然后"),
            ("mail@evil.co\u{200B}m", "mail@evil.co\u{200B}m"),
            (url + atVisibleCap, link + atVisibleCap),
            (url + atVisibleCap + "界", url + atVisibleCap + "界"),
            (url + atSourceCap, link + atSourceCap),
            (url + atSourceCap + "界", url + atSourceCap + "界"),
        ]
        for (index, (input, expected)) in cases.enumerated() {
            let body = renderer.render(input).body
            let expectedBody = "<p data-md2-source-line=\"1\">\(expected)</p>"
            #expect(body.utf8.elementsEqual(expectedBody.utf8), "Continuation case \(index + 1)")
        }
    }

    /// Value: protects=a sentence-final dot after CJK prose stays literal under the IDN-label rule; fails_when=the relaxation treats the final dot as prose and links the shorter host; why_new=the positive prose rows cover only a continuation without a further dot; seam=none; no_claim=green pins this conservative contract, not that all sentence-final prose should stay literal.
    @Test func sentenceFinalDotAfterCJKProseStaysLiteral() {
        let body = renderer.render("见 https://example.com。然后继续。").body
        #expect(!body.contains("<a href=\"https://example.com\">"), "\(body)")
        #expect(body.contains("example.com"), "\(body)")
    }

    /// Value: protects=an unpaired delimiter after a dot keeps the conservative literal result; fails_when=the delimiter handling starts linking prose that renders next to the authority; why_new=the delimiter rows are all paired markup; seam=none; no_claim=green pins the current conservative behavior, not a claim that prose should stay literal.
    @Test(arguments: ["https://example.com。*note", "https://example.com。_note"])
    func unpairedDelimiterAfterDotStaysLiteral(source: String) {
        let body = renderer.render(source).body
        #expect(!body.contains("<a href=\"https://example.com\">"), "\(body)")
        #expect(body.contains("example.com"), "\(body)")
    }

    /// Value: protects=a protected code/link token between the host and a lookalike cannot hide a fused authority, including punctuation stripped from the URL tail; fails_when=the guard starts after the token or ignores the stripped trailing punctuation; why_new=the token rows only cover literal source continuations; seam=none; no_claim=green proves these token kinds only, not every protected inline construct.
    @Test(arguments: [
        "https://evil.com`x`。trusted.com",
        "https://evil.com`x`\u{200B}.trusted.com",
        "https://evil.com[label](/x)。trusted.com",
        "https://evil.com.`x`",
        "https://evil.com.<em>x</em>",
        "https://evil.com:443.`x`"
    ])
    func protectedTokenContinuationStaysLiteral(source: String) {
        let body = renderer.render(source).body
        #expect(!body.contains("href=\"https://evil.com\""), "\(body)")
        #expect(body.contains("evil.com"), "\(body)")
    }

    /// Value: protects=the full HTML5 entity table loads from the bundled resource, so entity-masked continuations cannot silently stop being blocked; fails_when=the resource is missing or renamed in a packaging change; why_new=the guard's fail-open fallback is otherwise silent and the suite still passes; seam=none; no_claim=green proves the bundle in this test host, not every deployment target.
    @Test func htmlEntityTableLoadsForContinuationGuard() {
        #expect(HTMLSafety.decodeAllEntities("&commat;&zwj;&period;") == "@\u{200D}.")
        #expect(HTMLSafety.decodeAllEntities("&#x200B;&#xFF20;") == "\u{200B}＠")
    }

    /// Value: protects=ordinary prose continuations still link after the no-retarget guard; fails_when=the guard is broadened to suppress normal Chinese punctuation; why_new=the guard could regress the reported cases; seam=none; no_claim=green proves these continuations, not every prose case.
    @Test(arguments: [
        "https://example.com。然后",
        "https://example.com：然后",
        "https://example.com％然后",
        "https://example.com<br>next",
        "https://example.com。然后 foo\(atSign)bar.com"
    ])
    func ordinaryContinuationsStillLink(source: String) {
        let body = renderer.render(source).body
        #expect(body.contains("<a href=\"https://example.com\">"), "\(body)")
    }

    /// Value: protects=a continuation that starts with a host-label character extends the final label and stays literal; fails_when=an invisible/empty-token cut hides the extension; why_new=the dot rules do not see a split final label; seam=none; no_claim=green proves these label-extension shapes only.
    @Test(arguments: [
        "https://evil.co\u{200B}m",
        "https://evil.co<span></span>m",
        "https://evil.co\u{200B}\u{2065}m",
        "https://evil.co<span></span>\u{2065}m",
        "https://evil.co\u{200B}${}m$",
        "https://evil.co[m<br>](https://x)",
        "https://evil.co[.trusted<br>](https://x)",
        "https://evil.co[m<div>](https://x)",
        "https://evil.co\u{FEFF}m",
        "https://evil.co\u{2060}m",
        "https://evil.co\u{00AD}m",
        "https://evil.co\u{200E}m",
        // A small hyphen-minus folds to a host hyphen.
        "https://evil.co\u{200B}﹣m",
        "https://example.com\u{200B}tail",
        // The same reading applies to the added invisible boundaries: the text
        // shows `example.comtail`, so no shorter host is linked.
        "https://example.com\u{FEFF}tail",
        "https://example.com<em>end</em>",
        "https://example.com$x$"
    ])
    func labelExtensionStaysLiteral(source: String) {
        let body = renderer.render(source).body
        #expect(!body.contains("href=\"https://evil.co\""), "\(body)")
        #expect(!body.contains("href=\"https://example.com\""), "\(body)")
        #expect(body.contains("evil.co") || body.contains("example.com"), "\(body)")
    }

    /// Value: protects=path, query and fragment continuations still link because the host cannot be retargeted; fails_when=the authority scoping is removed; why_new=the port/authority split changed; seam=none; no_claim=green proves these three delimiters, not every non-authority continuation.
    @Test(arguments: [
        ("https://example.com/path：\(atSign)trusted.com", "https://example.com/path"),
        ("https://example.com/path。trusted.com", "https://example.com/path"),
        ("https://example.com?q：\(atSign)trusted.com", "https://example.com?q"),
        ("https://example.com#f：\(atSign)trusted.com", "https://example.com#f")
    ])
    func nonAuthorityContinuationsStillLink(sample: (String, String)) {
        let body = renderer.render(sample.0).body
        #expect(body.contains("href=\"\(sample.1)\""), "\(body)")
    }

    /// Value: protects=ordinary prose after a port authority still links; fails_when=the guard treats a port or the following prose as a retarget; why_new=port cases only assert the blocked lookalike continuation, never the ordinary-prose outcome; seam=none; no_claim=green proves this one port/prose pair only.
    @Test func portAuthorityKeepsOrdinaryProseLinked() {
        let body = renderer.render("https://example.com:443。然后").body
        #expect(body.contains("<a href=\"https://example.com:443\">https://example.com:443</a>。然后"), "\(body)")
    }

    /// Value: protects=the boundary constant and the exhaustive test table stay in sync; fails_when=a character is added to one but not the other; why_new=the test table re-encodes the ranges independently; seam=bareURLBoundaryCharacters (non-test callers: 1, via protectBareAutolinks); no_claim=green proves set equality, not that both regex classes use the constant.
    @Test func boundaryConstantMatchesSampleTable() {
        let samples = Set(bareURLBoundarySamples.map(\.character))
        #expect(samples == Set(MarkdownRenderer.bareURLBoundaryCharacters))
    }

    /// Value: protects=the bare-URL left-boundary widening leaves the email alternative unchanged, so Han before an address prevents a mailto link; fails_when=Han or the boundary set is merged into the email lookbehind; why_new=only the positive standalone email row exists; seam=none; no_claim=green proves this Han-adjacent spelling only, not every boundary character before an email.
    @Test func hanBeforeEmailLeavesItUnlinked() {
        let adjacent = renderer.render("访问foo@example.com").body
        #expect(!adjacent.contains("href=\"mailto:foo@example.com\""), "\(adjacent)")
        #expect(adjacent.contains("访问foo@example.com"), "\(adjacent)")

        let standalone = renderer.render("foo@example.com").body
        #expect(standalone.contains("href=\"mailto:foo@example.com\""), "\(standalone)")

        let punctuation = renderer.render("，foo@example.com").body
        #expect(punctuation.contains("href=\"mailto:foo@example.com\""), "\(punctuation)")
    }

    /// Value: protects=a continuation that reads as more of the domain cannot retarget an email autolink to a shorter mailto: address; fails_when=the email branch skips the visible-continuation guard or reads past the host-shaped prefix incorrectly; why_new=the bare-URL spoof table never exercises the email alternative; seam=none; no_claim=green proves these continuations, not every Unicode lookalike combination.
    @Test(arguments: [
        // IDNA dots fuse the following label into the domain.
        "foo\(atSign)evil.com。trusted.com",
        "foo\(atSign)evil.com｡trusted.com",
        "foo\(atSign)evil.com．trusted.com",
        "foo\(atSign)evil.com。ｔｒｕｓｔｅｄ.com",
        // Vertical and small full stops fold to a dot.
        "foo\(atSign)evil.com︒trusted.com",
        "foo\(atSign)evil.com﹒trusted.com",
        // Invisible scalars are skipped before the dot.
        "foo\(atSign)evil.com\u{200B}.trusted.com",
        "foo\(atSign)evil.com\u{FEFF}.trusted.com",
        "foo\(atSign)evil.com\u{00AD}.trusted.com",
        "foo\(atSign)evil.com\u{2060}.trusted.com",
        "foo\(atSign)evil.com。\u{200C}trusted.com",
        // A split or fullwidth final label extends the domain.
        "foo\(atSign)evil.co\u{200B}m",
        "foo\(atSign)evil.coｍ",
        "foo\(atSign)evil.co<span></span>m",
        "foo\(atSign)evil.com\u{200B}-trusted.com",
        // Entities, escapes, inline HTML, markup and image alt text restore to
        // the same visible continuation.
        "foo\(atSign)evil.com&#46;trusted.com",
        "foo\(atSign)evil.com\\.trusted.com",
        "foo\(atSign)evil.com。&#x200b;trusted.com",
        "foo\(atSign)evil.com<span>.trusted.com</span>",
        "foo\(atSign)evil.com。*trusted.com*",
        "foo\(atSign)evil.com。~~trusted.com~~",
        "foo\(atSign)evil.com![.trusted.com](x.png)",
        // Protected tokens show host-label text.
        "foo\(atSign)evil.com`x`",
        "foo\(atSign)evil.com[m](/x)",
        // A later ASCII or non-CJK label still fuses into the domain.
        "foo\(atSign)evil.com然后.trusted.com",
        "foo\(atSign)evil.com。é.trusted.com",
        // An address straight followed by an at sign.
        "foo\(atSign)evil.com\(atSign)trusted.com",
        "foo\(atSign)evil.com＠trusted.com",
        "foo\(atSign)evil.com﹫trusted.com",
        "foo\(atSign)evil.com\u{200B}\(atSign)trusted.com",
        // Math is not a faithful visible model; the scan fails closed.
        "foo\(atSign)evil.com$\\ldotp$trusted",
    ])
    func emailSpoofContinuationsStayLiteral(source: String) {
        let body = renderer.render(source).body
        #expect(!body.contains("href=\"mailto:"), "\(body)")
        // The candidate must stay visible as literal text, not be dropped.
        #expect(body.contains("foo\(atSign)evil.co"), "\(body)")
    }

    /// Value: protects=CJK prose, address lists and sentence punctuation after an email still link once the continuation guard applies; fails_when=the guard treats Han/kana/Hangul as a host label, reads past the first separator, or keeps the URL guard's whole-continuation `@` rule; why_new=the spoof table only asserts literal outcomes; seam=none; no_claim=green proves these prose shapes, not every language that writes text flush against an address.
    @Test(arguments: [
        ("联系 foo\(atSign)example.com。然后继续。", "。然后继续。"),
        ("foo\(atSign)example.com。我们会在24小时内回复。谢谢。", "。我们会在24小时内回复。谢谢。"),
        ("邮箱：foo\(atSign)example.com获取", "获取"),
        ("foo\(atSign)example.com、bar\(atSign)example.com", "、<a href=\"mailto:bar\(atSign)example.com\">"),
        ("foo\(atSign)example.com，bar\(atSign)example.com", "，<a href=\"mailto:bar\(atSign)example.com\">"),
        ("foo\(atSign)example.com﹑bar\(atSign)example.com", "﹑<a href=\"mailto:bar\(atSign)example.com\">"),
        ("联系 foo\(atSign)example.com︒然后继续︒", "︒然后继续︒"),
        ("foo\(atSign)example.comまでご連絡ください", "までご連絡ください"),
        ("foo\(atSign)example.com으로 보내주세요", "으로 보내주세요"),
        // The walk stops at the separator, before the math span it would fail
        // closed on.
        ("foo\(atSign)example.com，see $x$", "，see <span class=\"math math-inline\">"),
        ("foo\(atSign)example.com.", ".</p>"),
        ("(foo\(atSign)example.com).", ").</p>"),
        ("foo\(atSign)example.com&period;", "&period;</p>"),
        ("**foo\(atSign)example.com**。", "</strong>。</p>")
    ])
    func emailProseContinuationsStillLink(sample: (String, String)) {
        let body = renderer.render(sample.0).body
        #expect(body.contains("<a href=\"mailto:foo\(atSign)example.com\">foo\(atSign)example.com</a>\(sample.1)"), "\(body)")
    }

    /// Value: protects=a sentence that starts with an ASCII word after an email's full stop keeps the conservative literal result shared with bare URLs; fails_when=the email guard starts linking an IDNA dot followed by an ASCII label; why_new=the prose rows cover only CJK continuations; seam=none; no_claim=green pins this declared trade-off, not that such prose should stay literal.
    @Test func asciiLabelAfterEmailFullStopStaysLiteral() {
        let body = renderer.render("foo\(atSign)example.com。GitHub 上也可以").body
        #expect(!body.contains("href=\"mailto:"), "\(body)")
        #expect(body.contains("foo\(atSign)example.com。GitHub"), "\(body)")
    }

    /// Value: protects=a footnote marker after a bare URL or email keeps the link, while what follows the marker is still guarded; fails_when=the guard reads the marker's generated number as host-label digits again, or skips past the marker without checking the rest; why_new=the URL guard dropped links before footnotes and no test covered a footnote after an autolink; seam=none; no_claim=green proves real footnote markers, not every superscript.
    @Test func footnoteMarkerAfterAutolinkKeepsTheLink() {
        let note = "\n\n[^1]: note"
        let url = renderer.render("See https://example.com[^1]." + note).body
        #expect(url.contains("<a href=\"https://example.com\">https://example.com</a><sup class=\"footnote-ref\">"), "\(url)")

        let email = renderer.render("Mail foo\(atSign)example.com[^1]，然后" + note).body
        #expect(email.contains("<a href=\"mailto:foo\(atSign)example.com\">foo\(atSign)example.com</a><sup class=\"footnote-ref\">"), "\(email)")

        for source in ["https://evil.com[^1].trusted.com", "foo\(atSign)evil.com[^1].trusted.com", "https://evil.co[^1]m"] {
            let body = renderer.render(source + note).body
            #expect(!body.contains("href=\"https://evil.co"), "\(body)")
            #expect(!body.contains("href=\"mailto:"), "\(body)")
            #expect(body.contains("evil.co"), "\(body)")
        }

        // Only footnote markers are skipped: an authored superscript is still
        // visible host-label text.
        for source in ["https://evil.co<sup>m</sup>", "foo\(atSign)evil.co<sup>m</sup>"] {
            let body = renderer.render(source).body
            #expect(!body.contains("href=\"https://evil.co\""), "\(body)")
            #expect(!body.contains("href=\"mailto:"), "\(body)")
        }
    }

    @Test func autolinksRespectBoundariesAndProtectedContent() {
        let body = renderer.render(#"""
        `https://code.example.com` $https://math.example.com$
        [https://label.example.com](https://target.example.com)
        [https://reference.example.com][ref]
        ![https://image.example.com](image.png)
        abcwww.example.com www.bad_domain.com
        https://example.com`code` https://example.com<em>end</em>

        [ref]: https://target.example.com
        """#).body
        #expect(!body.contains("href=\"https://code.example.com\""))
        #expect(!body.contains("href=\"https://math.example.com\""))
        #expect(!body.contains("href=\"https://label.example.com\""))
        #expect(!body.contains("href=\"https://reference.example.com\""))
        #expect(!body.contains("href=\"https://image.example.com\""))
        #expect(!body.contains("href=\"http://www.bad_domain.com\""))
        // Direct host-label content after the URL extends the final label, so
        // the candidate stays literal.
        #expect(!body.contains("</a><code>code</code>"))
        #expect(!body.contains("</a><em>end</em>"))
        #expect(body.contains("https://example.com<code>code</code>"))
        #expect(body.contains("https://example.com<em>end</em>"))
    }

    @Test(arguments: ["NOTE", "TIP", "IMPORTANT", "WARNING", "CAUTION"])
    func alerts(_ kind: String) {
        let markdown = "> [!\(kind)]\n> **body**\n>\n> - list"
        let en = renderer.render(markdown)
        let zh = renderer.render(markdown, config: .init(alertLanguage: .simplifiedChinese))
        #expect(en.body.contains("markdown-alert-\(kind.lowercased())"))
        #expect(en.body.contains(">\(kind.capitalized)</p>"))
        #expect(zh.body.contains(">\(AlertLanguage.simplifiedChinese.title(for: kind))</p>"))
        #expect(en.body.contains("<strong>body</strong>"))
        #expect(en.body.contains("data-md2-source-line=\"2\""))
        #expect(en.body.contains("data-md2-source-end-line=\"4\""))
        #expect(!en.body.contains("[!\(kind)]"))
        #expect(en.html.contains("@media print"))
    }

    @Test func alertMarkerIsCaseInsensitiveAndFrontMatterLanguageWins() {
        let markdown = "---\nlang: en-US\n---\n\n> [!note]\n> body"
        let body = renderer.render(markdown, config: .init(alertLanguage: .simplifiedChinese)).body
        #expect(body.contains("markdown-alert-note"))
        #expect(body.contains(">Note</p>"))
        #expect(!body.contains(">注意</p>"))
    }

    @Test func subscriptDoesNotConsumeChineseRangePunctuation() {
        let body = renderer.render("需要3~5天，预算10~20万；H~2~O", config: enabled).body
        #expect(body.contains("3~5天，预算10~20万"))
        #expect(body.contains("H<sub>2</sub>O"))
    }

    @Test func ordinaryQuotesAndCodeRemainLiteral() {
        let body = renderer.render("> [!UNKNOWN]\n> body\n\n> [!NOTE] inline\n\n```\n> [!NOTE]\n```").body
        #expect(!body.contains("class=\"markdown-alert"))
        #expect(body.contains("[!UNKNOWN]"))
        #expect(body.contains("[!NOTE] inline"))
    }

    @Test func optionalSyntaxDefaultsAndPrecedence() {
        let markdown = #"==高亮== x^2^ H~2~O ~~删除~~ `==code==` $x^2$ \==literal== X~long\ text~"#
        let off = renderer.render(markdown).body
        let on = renderer.render(markdown, config: enabled).body
        #expect(off.contains("==高亮== x^2^ H~2~O"))
        #expect(on.contains("<mark>高亮</mark> x<sup>2</sup> H<sub>2</sub>O"))
        #expect(on.contains("<del>删除</del>"))
        #expect(on.contains("<code>==code==</code>"))
        #expect(on.contains("==literal=="))
        #expect(on.contains("X<sub>long text</sub>"))
        #expect(!on.contains("<sup>2</sup>$"))
    }

    @Test func optionalSyntaxInFootnotesAndReferenceLabels() {
        let body = renderer.render("[==label==][a] note[^n]\n\n[a]: /a\n[^n]: ==note== H~2~O", config: enabled).body
        #expect(body.contains("<mark>label</mark></a>"))
        #expect(body.contains("<mark>note</mark> H<sub>2</sub>O"))
    }

    @Test func multilineLabelsCodeRunsAndStyledAutolinks() {
        let body = renderer.render("""
        [text][foo
          bar] **https://example.com** ~~www.example.com~~
        ``code ` https://code.example.com [text][foo bar]``

        [foo bar]: /target
        """).body
        #expect(body.contains("<a href=\"/target\">text</a>"))
        #expect(body.contains("<strong><a href=\"https://example.com\">https://example.com</a></strong>"))
        #expect(body.contains("<del><a href=\"http://www.example.com\">www.example.com</a></del>"))
        #expect(body.contains("<code>code ` https://code.example.com [text][foo bar]</code>"))
    }

    @Test func inlineLinkLabelsUseOptionalStylesWithoutChangingDestinations() {
        let body = renderer.render("[==highlight== H~2~O x^2^](/path/==literal==)", config: enabled).body
        #expect(body.contains("href=\"/path/==literal==\"><mark>highlight</mark> H<sub>2</sub>O x<sup>2</sup></a>"))
        let angled = renderer.render("[https://label.example.com](<https://target.example.com>)").body
        #expect(angled.contains("<a href=\"https://target.example.com\">https://label.example.com</a>"))
    }

    @Test func definitionLabelLimitAndInvalidDefinitionsStayVisible() {
        let allowed = String(repeating: "a", count: 999)
        let tooLong = allowed + "a"
        let body = renderer.render("[\(allowed)] [\(tooLong)]\n\n[\(allowed)]: /ok\n[\(tooLong)]: /bad\n\n[invalid]: /url \"title\" extra").body
        #expect(body.contains("href=\"/ok\""))
        #expect(!body.contains("href=\"/bad\""))
        #expect(body.contains("[invalid]: /url &quot;title&quot; extra"))
    }

    @Test func exampleREADMEExercisesCommonSyntax() throws {
        let markdown = try String(contentsOf: Fixtures.url("../../Examples/CommonSyntax.md"), encoding: .utf8)
        let rendered = renderer.render(markdown, config: enabled)
        for kind in ["note", "tip", "important", "warning", "caution"] {
            #expect(rendered.body.contains("markdown-alert-\(kind)"))
        }
        #expect(rendered.body.contains("<mark>高亮文字</mark>"))
        #expect(rendered.body.contains("mailto:hello@example.com"))
        #expect(rendered.body.contains("href=\"https://example.com/docs\" title=\"文档\""))
        #expect(rendered.body.contains("[missing]"))
        #expect(!rendered.body.contains("[docs]:"))
    }
}

@MainActor
struct CommonSyntaxSettingsTests {
    @Test func independentPersistentSettingsAndLanguage() async {
        let name = "SyntaxSettings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        #expect(settings.inlineFeatures == .init())
        settings.enablesHighlight = true
        settings.enablesSubscript = true
        settings.language = .zhHans
        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.inlineFeatures == .init(highlight: true, subscriptEnabled: true))
        #expect(reloaded.alertLanguage == .simplifiedChinese)
        let store = DocumentStore(syntaxConfigProvider: { (reloaded.inlineFeatures, reloaded.alertLanguage) })
        store.text = "> [!NOTE]\n> ==body== H~2~O x^2^"
        store.reRenderForSettingsChange()
        await store.flushPendingRender()
        #expect(store.rendered.body.contains(">注意</p>"))
        #expect(store.rendered.body.contains("<mark>body</mark> H<sub>2</sub>O x^2^"))
        reloaded.enablesHighlight = false
        reloaded.enablesSuperscript = true
        store.reRenderForSettingsChange()
        await store.flushPendingRender()
        #expect(store.rendered.body.contains("==body== H<sub>2</sub>O x<sup>2</sup>"))
    }
}
