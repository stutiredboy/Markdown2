import Darwin
import AppKit

/// Immutable preview policy. Only the approved template carries an RTF reference.
@MainActor
struct PreviewCopyRepresentations {
    typealias PasteType = NSPasteboard.PasteboardType
    private static let archive = PasteType("com.apple.webarchive")
    private static let archiveAlias = PasteType("Apple Web Archive pasteboard type")
    private static let custom = PasteType("com.apple.WebKit.custom-pasteboard-data")
    private static let utf16 = PasteType("public.utf16-external-plain-text")
    static let types = NativeTestClipboard.textTypes.union(NativeTestClipboard.htmlTypes)
        .union([archive, archiveAlias])
    static let row166: [PasteType] = [archive, .rtf, .html, .string, custom, utf16]
    static let board166: [PasteType] = [
        archive, archiveAlias, .rtf, PasteType("NeXT Rich Text Format v1.0 pasteboard type"),
        .html, PasteType("Apple HTML pasteboard type"), .string, PasteType("NSStringPboardType"),
        custom, utf16, PasteType("CorePasteboardFlavorType 0x75743136")
    ]

    static func matchesFrozenMetadata(_ board: [PasteType], rows: [[PasteType]]) -> Bool {
        board == board166 && rows == [row166]
    }
    static let visualProperties: Set<String> = [
        "background-color", "color", "font-family", "font-kerning", "font-optical-sizing", "font-size",
        "font-style", "font-variant-caps", "font-weight", "letter-spacing", "line-height",
        "overflow-wrap", "tab-size", "text-align", "text-decoration-color", "text-decoration-line",
        "text-decoration-style", "text-decoration-thickness", "text-indent", "text-transform",
        "vertical-align", "white-space", "word-break", "word-spacing", "word-wrap"
    ]

    let text: String
    let href: String?
    let page: URL
    let styles: [String: Set<String>]
    let rtf: Data?
    var dedicatedContent: DedicatedContentPlan? = nil
    var dedicatedRejection: ((DedicatedCaptureRejection) -> Void)? = nil
    var hosted: HostedContent? = nil
    var hostedRejection: ((HostedCaptureRejection) -> Void)? = nil
    var isDedicated: Bool { rtf != nil && hosted == nil }
    var requiresTiming: Bool { isDedicated || hosted != nil }

    struct HostedContent {
        let plan: DedicatedContentPlan
        let archives: Set<Data>
    }

    static func isPreviewPage(_ url: URL) -> Bool {
        guard let value = URLComponents(url: url, resolvingAgainstBaseURL: false),
              value.scheme == "md2-doc", value.host == "document", value.port == nil,
              value.user == nil, value.password == nil, value.query == nil, value.fragment == nil else { return false }
        let parts = value.percentEncodedPath.split(separator: "/")
        return parts.count == 2 && UUID(uuidString: String(parts[0])) != nil
            && parts[1] == "index.html" && value.percentEncodedPath == "/\(parts[0])/index.html"
    }

    func approves(board: [PasteType], rows: [[PasteType]]) -> Bool {
        if requiresTiming { return board == Self.board166 && rows == [Self.row166] }
        guard !board.isEmpty, let row = rows.first, rows.count == 1, row.contains(.string),
              Set(board).count == board.count, Set(row).count == row.count else { return false }
        return board.allSatisfy(Self.types.contains) && row.allSatisfy(Self.types.contains)
    }

    func matches(_ value: ClipboardContents.Representation) -> Bool {
        if isDedicated && dedicatedMarkup(value.type) { return dedicatedFailure(value) == nil }
        if let hosted { return hostedFailure(value, content: hosted) == nil }
        let bytes = value.bytes
        switch value.type {
        case Self.archive, Self.archiveAlias:
            return archiveMatches(bytes)
        case .rtf:
            return rtf == bytes
        case Self.utf16:
            return requiresTiming && bytes == utf16Bytes
        case Self.custom:
            return requiresTiming && Self.customVectors.contains(bytes)
        default:
            if NativeTestClipboard.textTypes.contains(value.type) { return bytes == Data(text.utf8) }
            return NativeTestClipboard.htmlTypes.contains(value.type) && htmlMatches(bytes, archive: false)
        }
    }

    private var utf16Bytes: Data {
        Data([0xff, 0xfe]) + Data(text.utf16.flatMap {
            [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)]
        })
    }

    private func hostedFailure(_ value: ClipboardContents.Representation,
                               content: HostedContent) -> HostedCaptureRejection.Reason? {
        let bytes = value.bytes
        let plan = content.plan
        let link = plan.sample == .link && plan.href == plan.text && plan.text == DedicatedContentPlan.link
        let code = plan.sample == .code && plan.href == nil && plan.text == DedicatedContentPlan.hash
        let fixed = (link || code) && plan.evidenceMatches(text: text, href: href, page: page) && Self.isPreviewPage(page)
        switch value.type {
        case Self.archive, Self.archiveAlias:
            guard value.type == Self.archive, fixed || content.archives.contains(bytes),
                  let main = try? dedicatedArchive(bytes) else { return .archiveEnvelope }
            return main == plan.wMain || (fixed && hostedMarkup(main, archive: true, plan: plan)) ? nil : .archiveMain
        case .rtf:
            if bytes == rtf { return nil }
            if fixed, PreviewRTFReference.acceptsStructure(bytes, text: plan.text, href: nil) { return nil }
            return fixed && link && PreviewRTFReference.acceptsStructure(bytes, text: plan.text, href: plan.href)
                ? nil : .rtfStructure
        case .html:
            if bytes == plan.h || (fixed && hostedMarkup(bytes, archive: false, plan: plan)) { return nil }
            return plan.sample == .link ? .linkMarkup : .html
        case Self.custom:
            return Self.customVectors.contains(bytes) ? nil : .custom
        case Self.utf16:
            return bytes == utf16Bytes ? nil : .utf16
        default:
            return NativeTestClipboard.textTypes.contains(value.type) && bytes == Data(text.utf8) ? nil : .text
        }
    }

    static let customVectors: [Data] = [true, false].map { narrow in
        let ascii = Array("md2-doc://document".utf8)
        let units = narrow ? ascii : ascii.flatMap { [$0, 0] }
        var bytes: [UInt8] = [1, 0, 0, 0, 0x12, 0, 0, 0, narrow ? 1 : 0]
        bytes.append(contentsOf: units)
        bytes.append(contentsOf: repeatElement(0, count: 16))
        return Data(bytes)
    }

    func capture<Item>(reference: ClipboardSample?, generation: () -> Int,
                       metadata: () -> ([PasteType], [Item])?, types: (Item) -> [PasteType],
                       data: (Item, PasteType) -> Data?, check: () throws -> Void,
                       expectedGeneration: Int? = nil, diagnose: Bool = true,
                       hostedReject: ((HostedCaptureRejection) -> Void)? = nil) throws -> ClipboardSample {
        let before: Int
        func reject(_ cause: DedicatedContentFailure, index: Int? = nil, requested: Int? = nil,
                    boardShape: Bool? = nil, rowShape: Bool? = nil) {
            guard isDedicated, let dedicatedRejection else { return }
            let fields = DedicatedCaptureRejection.Field.allCases
            dedicatedRejection(.init(cause: cause, field: index.map { fields[$0] }, boardShape: boardShape,
                                     rowShape: rowShape, notReached: Array(fields.dropFirst(requested ?? index.map { $0 + 1 } ?? 0))))
        }
        do { try check() } catch {
            reject(.stopped)
            throw error
        }
        before = generation()
        if hosted != nil, before != expectedGeneration { throw ClipboardFault.ownership }
        if let reference, reference.generation != before {
            reject(.ownership)
            throw ClipboardFault.ownership
        }
        guard let (top, items) = metadata() else {
            reject(.metadata)
            throw ClipboardFault.unreadable
        }
        let rows = items.map(types)
        func checkGeneration(_ index: Int? = nil, didRead: Bool = false) throws {
            do { try check() } catch {
                reject(.stopped, index: index, requested: index.map { $0 + (didRead ? 1 : 0) },
                       boardShape: index == nil ? nil : true, rowShape: index == nil ? nil : true)
                throw error
            }
            guard generation() == before else {
                reject(.generation, index: index, requested: index.map { $0 + (didRead ? 1 : 0) },
                       boardShape: index == nil ? nil : true, rowShape: index == nil ? nil : true)
                throw ClipboardFault.changedDuringRead
            }
        }
        try checkGeneration()
        if top.isEmpty && rows.isEmpty {
            if hosted != nil { throw ClipboardFault.ownership }
            guard reference == nil else {
                reject(.layout, boardShape: false, rowShape: false)
                throw ClipboardFault.itemStructure
            }
            return ClipboardSample(generation: before, contents: .empty)
        }
        guard approves(board: top, rows: rows), let item = items.first, let row = rows.first else {
            let topMatches = requiresTiming ? top == Self.board166 : top.allSatisfy(Self.types.contains)
            let rowMatches = requiresTiming ? rows == [Self.row166] : rows.count == 1
                && rows[0].contains(.string) && rows[0].allSatisfy(Self.types.contains)
            reject(.layout, boardShape: topMatches, rowShape: rowMatches)
            let row = rows.first ?? []
            // The metadata is already present and its generation was checked.
            // Comparing it with a frozen fixture conveys no permission to read.
            let ordinaryShape = isDedicated ? ""
                : " frozenMetadataMatch=\(Self.matchesFrozenMetadata(top, rows: rows))"
            if diagnose { print("MD2_PREVIEW_CHECK shape=refused board=\(topMatches) rows=\(rowMatches) "
                  + "read=\(reference == nil ? "first" : "recheck") dedicated=\(isDedicated) "
                  + "boardCount=\(top.count) rowCount=\(rows.count) firstRowCount=\(row.count) "
                  + "boardUnique=\(Set(top).count == top.count) firstRowUnique=\(Set(row).count == row.count) "
                  + "firstRowHasString=\(row.contains(.string))" + ordinaryShape) }
            throw ClipboardFault.unapproved
        }
        let previous = reference?.contents.items.first
        if let reference {
            guard top == reference.contents.types else {
                reject(.order, boardShape: true, rowShape: true)
                throw ClipboardFault.typeOrder
            }
            guard previous?.map(\.type) == row else {
                reject(.order, boardShape: true, rowShape: true)
                throw ClipboardFault.representationOrder
            }
        }
        var captured: [ClipboardContents.Representation] = []
        func rejectHosted(_ reason: HostedCaptureRejection.Reason, index: Int) {
            guard let hosted, let hostedReject else { return }
            hostedReject(.init(sample: hosted.plan.sample, stage: reference == nil ? .first : .recheck,
                               field: DedicatedCaptureRejection.Field.allCases[index], reason: reason))
        }
        for (index, type) in row.enumerated() {
            try checkGeneration(index)
            let result = data(item, type)
            if hosted != nil { try checkGeneration(index, didRead: true) }
            guard let bytes = result else {
                rejectHosted(.absent, index: index)
                reject(.missingData, index: index, boardShape: true, rowShape: true)
                throw ClipboardFault.unreadable
            }
            if hosted == nil { try checkGeneration(index, didRead: true) }
            let value = ClipboardContents.Representation(type: type, bytes: bytes.withUnsafeBytes { Data($0) })
            if let previous, previous[index] != value {
                rejectHosted(.drift, index: index)
                reject(.representationDrift, index: index, boardShape: true, rowShape: true)
                throw ClipboardFault.representationBytes
            }
            if let hosted {
                if let failure = hostedFailure(value, content: hosted) {
                    rejectHosted(failure, index: index)
                    throw ClipboardFault.incomplete
                }
                captured.append(value)
                continue
            }
            let checkedMarkup = isDedicated && dedicatedMarkup(type)
            let failure = checkedMarkup ? dedicatedFailure(value) : nil
            guard checkedMarkup ? failure == nil : matches(value) else {
                reject(bytes.isEmpty ? .emptyRepresentation : (failure ?? .representationContent),
                       index: index, boardShape: true, rowShape: true)
                let kind: String
                switch type {
                case Self.archive, Self.archiveAlias: kind = "archive"
                case .rtf: kind = "rtf"
                case Self.utf16: kind = "utf16"
                case Self.custom: kind = "custom"
                default: kind = NativeTestClipboard.textTypes.contains(type) ? "text" : "html"
                }
                if diagnose { print("MD2_PREVIEW_CHECK representation=\(kind) accepted=false") }
                throw ClipboardFault.incomplete
            }
            captured.append(value)
        }
        return ClipboardSample(generation: before, contents: ClipboardContents(types: top, items: [captured]))
    }

    private func dedicatedMarkup(_ type: PasteType) -> Bool {
        type == Self.archive || type == Self.archiveAlias || NativeTestClipboard.htmlTypes.contains(type)
    }

    func dedicatedFailure(_ value: ClipboardContents.Representation) -> DedicatedContentFailure? {
        do {
            guard let plan = dedicatedContent else { throw DedicatedContentFailure.unprovenProfile }
            let isArchive = value.type == Self.archive
            guard isArchive || value.type == .html else { throw DedicatedContentFailure.dictionaryType }
            let bytes = isArchive ? try dedicatedArchive(value.bytes) : value.bytes
            guard (1...131_072).contains(bytes.count) else { throw DedicatedContentFailure.data }
            guard plan.evidenceMatches(text: text, href: href, page: page)
            else { throw DedicatedContentFailure.unprovenProfile }
            guard bytes == (isArchive ? plan.wMain : plan.h)
            else { throw isArchive ? DedicatedContentFailure.archiveMain : DedicatedContentFailure.htmlBytes }
            return nil
        } catch let error as DedicatedContentFailure {
            return error
        } catch {
            return .decode
        }
    }

    private func dedicatedArchive(_ bytes: Data) throws -> Data {
        var graph = try DedicatedArchive(bytes)
        try graph.validate()
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let root = (try? PropertyListSerialization.propertyList(from: bytes, format: &format)) as? [String: Any],
              format == .binary else { throw DedicatedContentFailure.decode }
        let permitted = DedicatedArchive.attachments.union([DedicatedArchive.main])
        guard Set(root.keys).isSubset(of: permitted), let main = root[DedicatedArchive.main] as? [String: Any],
              Set(main.keys) == DedicatedArchive.strings.union([DedicatedArchive.payload])
        else { throw DedicatedContentFailure.dictionaryType }
        guard DedicatedArchive.attachments.allSatisfy({ key in
            root[key] == nil || (root[key] as? [Any])?.isEmpty == true
        }) else { throw DedicatedContentFailure.attachments }
        guard main["WebResourceURL"] as? String == page.absoluteString, Self.isPreviewPage(page)
        else { throw DedicatedContentFailure.url }
        guard main["WebResourceMIMEType"] as? String == "text/html" else { throw DedicatedContentFailure.mime }
        guard main["WebResourceTextEncodingName"] as? String == "UTF-8" else { throw DedicatedContentFailure.encoding }
        guard main["WebResourceFrameName"] as? String == "" else { throw DedicatedContentFailure.frame }
        guard let bytes = main[DedicatedArchive.payload] as? Data, (1...131_072).contains(bytes.count)
        else { throw DedicatedContentFailure.data }
        return bytes
    }

    private func archiveMatches(_ data: Data) -> Bool {
        guard data.count <= 256 * 1024, data.starts(with: Data("bplist00".utf8)),
              let root = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              Set(root.keys).isSubset(of: ["WebMainResource", "WebSubresources", "WebSubframeArchives"]),
              ["WebSubresources", "WebSubframeArchives"].allSatisfy({
                  root[$0] == nil || (root[$0] as? [Any])?.isEmpty == true
              }),
              let main = root["WebMainResource"] as? [String: Any],
              Set(main.keys).isSubset(of: ["WebResourceData", "WebResourceMIMEType", "WebResourceURL",
                                          "WebResourceTextEncodingName", "WebResourceFrameName"]),
              main["WebResourceMIMEType"] as? String == "text/html",
              main["WebResourceURL"] as? String == page.absoluteString,
              (main["WebResourceTextEncodingName"] as? String)?.lowercased() == "utf-8",
              main["WebResourceFrameName"] == nil || main["WebResourceFrameName"] as? String == "",
              let fragment = main["WebResourceData"] as? Data else { return false }
        return htmlMatches(fragment, archive: true)
    }

    private func htmlMatches(_ data: Data, archive: Bool) -> Bool {
        guard data.count <= 128 * 1024 else { return false }
        var fragment = Fragment(bytes: Array(data), policy: self)
        return fragment.matches(archive: archive)
    }

    private func hostedMarkup(_ data: Data, archive: Bool, plan: DedicatedContentPlan) -> Bool {
        guard (1...131_072).contains(data.count),
              data.allSatisfy({ (32...126).contains($0) || [9, 10, 13].contains($0) }) else { return false }
        var fragment = Fragment(bytes: Array(data), policy: self, hostedPlan: plan)
        return fragment.matches(archive: archive)
    }

    /// The selected text is ASCII. Process known wrappers in order without importing their HTML.
    @MainActor
    private struct Fragment {
        let bytes: [UInt8]
        let policy: PreviewCopyRepresentations
        var hostedPlan: DedicatedContentPlan? = nil
        var position = 0
        var stack: [String] = []
        var text: [UInt8] = []
        var anchor = false
        var meta = false
        var html = false
        var head = false
        var body = false
        var hostedArchive = false
        var selectionRoot = false
        var textStarts: [Int] = []

        mutating func matches(archive: Bool) -> Bool {
            if hostedPlan != nil {
                hostedArchive = archive
                if archive {
                    guard next("<!DOCTYPE html>") else { return false }
                    spaces()
                }
            } else if archive, next("<!DOCTYPE html>") { _ = next("\n") }
            while position < bytes.count {
                if next("<") {
                    guard tag() else { return false }
                } else {
                    guard bodyPosition, policy.href == nil || stack.contains("a") else { return false }
                    if hostedPlan != nil {
                        guard text.count < policy.text.utf8.count,
                              !selectionRoot || stack.contains(where: { $0 != "body" && $0 != "html" }) else { return false }
                    }
                    text.append(bytes[position])
                    position += 1
                }
            }
            return stack.isEmpty && (!html || body) && anchor == (policy.href != nil)
                && text == Array(policy.text.utf8)
        }

        mutating func tag() -> Bool {
            let closing = next("/")
            guard let spelling = word() else { return false }
            let name = spelling.lowercased()
            if closing {
                spaces()
                guard next(">"), stack.last == name else { return false }
                if hostedPlan != nil, textStarts.removeLast() == text.count { return false }
                stack.removeLast()
                return true
            }
            var attrs: [String: String] = [:]
            while true {
                let start = position
                spaces()
                if next(">") || (name == "meta" && next("/>")) { break }
                guard position > start, let spelling = word() else { return false }
                let key = spelling.lowercased()
                spaces()
                guard attrs[key] == nil, next("=") else { return false }
                spaces()
                guard let value = quoted() else { return false }
                attrs[key] = value
            }
            return open(name, attrs)
        }

        mutating func open(_ name: String, _ attrs: [String: String]) -> Bool {
            if let hostedPlan { return openHosted(name, attrs, plan: hostedPlan) }
            if name == "meta" {
                let permitted = (attrs.count == 1 && attrs["charset"]?.lowercased() == "utf-8")
                    || (attrs.count == 2 && attrs["http-equiv"]?.lowercased() == "content-type"
                        && attrs["content"]?.lowercased() == "text/html; charset=utf-8")
                guard permitted, !meta, text.isEmpty, stack.isEmpty || stack == ["html", "head"]
                else { return false }
                meta = true
                return true
            }
            guard stack.count < 12 else { return false }
            switch name {
            case "html":
                guard !html, stack.isEmpty, text.isEmpty, attrs.isEmpty else { return false }
                html = true
            case "head":
                guard !head, !body, stack == ["html"], attrs.isEmpty else { return false }
                head = true
            case "body":
                guard !body, stack == ["html"], attrs.keys.allSatisfy({ $0 == "dir" || $0 == "style" })
                else { return false }
                body = true
            case "a":
                guard !anchor, text.isEmpty, let href = policy.href, attrs["href"] == href, bodyPosition
                else { return false }
                anchor = true
            case "p", "span", "code", "div":
                guard bodyPosition else { return false }
            default:
                return false
            }
            for (key, value) in attrs {
                switch key {
                case "href": guard name == "a" else { return false }
                case "dir": guard value == "ltr" else { return false }
                case "class": guard name == "span", value == "Apple-style-span" else { return false }
                case "style": guard styleMatches(value) else { return false }
                default: return false
                }
            }
            stack.append(name)
            return true
        }

        mutating func openHosted(_ name: String, _ attrs: [String: String], plan: DedicatedContentPlan) -> Bool {
            guard stack.count < 12 else { return false }
            let outer = stack.allSatisfy { $0 == "html" || $0 == "body" }
            switch name {
            case "html":
                guard hostedArchive, !html, !body, !selectionRoot, stack.isEmpty, text.isEmpty, attrs.isEmpty else { return false }
                html = true
            case "body":
                guard hostedArchive, !body, !selectionRoot, outer, text.isEmpty else { return false }
                body = true
            case "a":
                guard bodyPosition, !anchor, text.isEmpty, let href = plan.href, attrs["href"] == href else { return false }
                anchor = true
            case "code":
                guard bodyPosition, plan.sample == .code else { return false }
            case "span":
                guard bodyPosition else { return false }
            case "p", "div":
                guard bodyPosition, outer else { return false }
            default: return false
            }
            if name != "body", name != "html", outer {
                guard !selectionRoot, text.isEmpty else { return false }
                selectionRoot = true
            }
            for (key, value) in attrs {
                switch key {
                case "href": guard name == "a" else { return false }
                case "dir": guard value == "ltr" else { return false }
                case "class": guard name == "span", value == "Apple-style-span" else { return false }
                case "style": guard styleMatches(value) else { return false }
                default: return false
                }
            }
            textStarts.append(text.count)
            stack.append(name)
            return true
        }

        var bodyPosition: Bool {
            !stack.contains("head") && (!(html || (hostedPlan != nil && body)) || stack.contains("body"))
        }

        func styleMatches(_ css: String) -> Bool {
            var seen: Set<String> = []
            let style = hostedPlan == nil ? css
                : css.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            var declarations = style.split(separator: ";", omittingEmptySubsequences: false)
            if declarations.last?.trimmingCharacters(in: .whitespacesAndNewlines) == "" { declarations.removeLast() }
            guard !declarations.isEmpty else { return false }
            for declaration in declarations {
                let parts = declaration.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { return false }
                let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard seen.insert(key).inserted else { return false }
                if let hostedPlan {
                    guard Self.hostedStyleMatches(key, value, plan: hostedPlan) else { return false }
                } else {
                    guard PreviewCopyRepresentations.visualProperties.contains(key),
                          policy.styles[key]?.contains(value) == true else { return false }
                }
            }
            return true
        }

        private static func hostedStyleMatches(_ key: String, _ value: String, plan: DedicatedContentPlan) -> Bool {
            guard PreviewCopyRepresentations.visualProperties.contains(key) || DedicatedContentPlan.fontKeys.contains(key)
                || ["color", "caret-color", "-webkit-text-fill-color", "-webkit-text-stroke-color",
                    "display", "text-decoration", "float"].contains(key) else { return false }
            switch key {
            case "color", "caret-color", "-webkit-text-fill-color", "-webkit-text-stroke-color",
                 "text-decoration-color", "background-color":
                let colors = key == "background-color"
                    ? [plan.theme.paper, plan.theme.codePaper, "transparent", "rgba(0, 0, 0, 0)"]
                    : [plan.theme.ink, plan.theme.accent, "var(--accent)", "currentcolor"]
                return colors.contains { value == $0 || value == $0.replacingOccurrences(of: ", ", with: ",") }
            case "font-family":
                let names = value.split(separator: ",", omittingEmptySubsequences: false).map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                let generics = ["-apple-system", "BlinkMacSystemFont", "sans-serif", "monospace", "system-ui"]
                let families = ["SF Mono", "Menlo", "Consolas", "Helvetica", "Helvetica Neue"]
                return (1...5).contains(names.count) && names.allSatisfy { name in
                    generics.contains(name) || families.contains {
                        name == $0 || name == "\"\($0)\"" || name == "'\($0)'"
                    }
                }
            case "font-size": return length(value, unit: "px", within: 10...28)
            case "line-height":
                return value == "normal" || length(value, unit: "px", within: 14...48)
                    || length(value, unit: "", within: 1...3)
            case "display": return ["inline", "inline !important"].contains(value)
            case "font-weight": return ["normal", "bold", "400", "500", "600", "700"].contains(value)
            case "text-decoration", "text-decoration-line": return ["none", "underline"].contains(value)
            case "white-space": return ["normal", "pre-wrap", "nowrap", "break-spaces"].contains(value)
            case "overflow-wrap", "word-wrap": return ["normal", "anywhere", "break-word"].contains(value)
            case "word-break": return ["normal", "break-all", "break-word"].contains(value)
            case "text-align": return ["start", "left", "right", "center"].contains(value)
            case "font-style": return ["normal", "italic"].contains(value)
            case "font-kerning": return ["auto", "normal", "none"].contains(value)
            case "font-optical-sizing": return ["auto", "none"].contains(value)
            case "orphans", "widows": return ["auto", "2"].contains(value)
            case "text-decoration-style": return value == "solid"
            case "text-decoration-thickness": return value == "auto"
            case "vertical-align": return value == "baseline"
            case "tab-size": return value == "8"
            case "text-transform", "float": return value == "none"
            case "font-variant-caps": return value == "normal"
            case "letter-spacing", "word-spacing": return ["normal", "0px"].contains(value)
            case "text-indent", "-webkit-text-stroke-width": return value == "0px" || value == "0"
            default: return false
            }
        }

        private static func length(_ value: String, unit: String, within bounds: ClosedRange<Double>) -> Bool {
            guard unit.isEmpty || value.hasSuffix(unit) else { return false }
            let number = value.dropLast(unit.count)
            return (1...8).contains(number.utf8.count)
                && number.utf8.allSatisfy { (48...57).contains($0) || $0 == 46 }
                && (Double(number).map(bounds.contains) ?? false)
        }

        mutating func spaces() {
            while position < bytes.count, [9, 10, 13, 32].contains(bytes[position]) { position += 1 }
        }

        mutating func next(_ value: String) -> Bool {
            guard bytes[position...].starts(with: value.utf8) else { return false }
            position += value.utf8.count
            return true
        }

        mutating func word() -> String? {
            let start = position
            while position < bytes.count {
                let part = bytes[position]
                guard (65...90).contains(part) || (97...122).contains(part) || part == 45 else { break }
                position += 1
            }
            return start == position ? nil : String(decoding: bytes[start..<position], as: UTF8.self)
        }

        mutating func quoted() -> String? {
            guard position < bytes.count, bytes[position] == 34 || bytes[position] == 39 else { return nil }
            let quote = bytes[position]
            position += 1
            let start = position
            while position < bytes.count, bytes[position] != quote {
                guard ![0, 60, 62].contains(bytes[position]) else { return nil }
                position += 1
            }
            guard position < bytes.count, let value = String(bytes: bytes[start..<position], encoding: .utf8) else { return nil }
            position += 1
            if hostedPlan != nil { return value }
            return value.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
        }
    }
}

enum PreviewCopySample: String, Codable, CaseIterable {
    case bare, link, code

    var method: String {
        switch self {
        case .bare, .link: "testBareHashAndAutomaticLinkWrapAndCopyWithoutPageOverflow"
        case .code: "testLongInlineHashWrapsAndCopiesExactlyWhileWideBlocksScrollLocally"
        }
    }
    var selector: String {
        switch self {
        case .bare: "main p"
        case .link: "main p a"
        case .code: "main p code"
        }
    }
}

/// The path convention decides intent. Approval additionally needs the private plan and live peer.
struct PreviewCopyAdmission {
    static let phaseKey = "MD2_PREVIEW_COPY_PHASE"

    struct Pin: Decodable {
        let phase: String
        let bundle: String
        let previewSamples: [PreviewCopySample]
        let witnessPID: pid_t
        let witnessUID: uid_t
    }

    enum Intent: Equatable { case ordinary, supervised(URL) }
    let pin: Pin?
    let root: URL?
    var supervised: Bool { pin != nil }

    // Foundation may report an XCTest bundle under /tmp even when the launcher and
    // source use /private/tmp. Accept that system alias, then enforce POSIX identity.
    static func physicalSpelling(_ path: String) -> String {
        path.hasPrefix("/tmp/") ? "/private" + path : path
    }

    static func canonical(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    static func intent(source: String, bundle: String, phase: String?, endpoint: String?, seed: String?) throws -> Intent {
        func root(_ path: String) throws -> URL? {
            let parts = (physicalSpelling(path) as NSString).pathComponents
            guard parts.contains(where: { $0.hasPrefix("md2-p166-") }) else { return nil }
            guard parts.count > 4, Array(parts.prefix(3)) == ["/", "private", "tmp"],
                  parts[3].hasPrefix("md2-p166-"), parts[3].count > "md2-p166-".count,
                  !parts.contains(".."), !parts.contains(".") else { throw ClipboardFault.preparation }
            return URL(fileURLWithPath: "/private/tmp/" + parts[3], isDirectory: true)
        }
        let sourceRoot = try root(source)
        let bundleRoot = try root(bundle)
        if sourceRoot == nil, bundleRoot == nil, phase == nil, endpoint == nil { return .ordinary }
        guard let sourceRoot, sourceRoot == bundleRoot, let phase, !phase.isEmpty,
              let endpoint, endpoint == sourceRoot.appendingPathComponent("w/w").path,
              seed == nil else { throw ClipboardFault.witness }
        return .supervised(sourceRoot)
    }

    static func prepare(source: String, bundle: URL, sample: PreviewCopySample, method: String,
                        environment: [String: String]) throws -> Self {
        guard method == sample.method + "()" else { throw ClipboardFault.context }
        let phase = environment[phaseKey]
        let endpoint = environment[ClipboardWitnessChannel.environmentKey]
        let choice = try intent(source: source, bundle: bundle.path, phase: phase, endpoint: endpoint,
                                seed: environment["MD2_SYNTHETIC_PASTEBOARD_SEED"])
        let resolvedSource = canonical(source)
        let resolvedBundle = canonical(bundle.path)
        let resolvedChoice = try intent(source: resolvedSource ?? source, bundle: resolvedBundle ?? bundle.path,
                                        phase: phase, endpoint: endpoint,
                                        seed: environment["MD2_SYNTHETIC_PASTEBOARD_SEED"])
        guard resolvedChoice == choice else { throw ClipboardFault.witness }
        guard case let .supervised(root) = choice else { return Self(pin: nil, root: nil) }
        let mailbox = root.appendingPathComponent("w", isDirectory: true)
        let file = mailbox.appendingPathComponent("stage.json")
        let bundlePath = physicalSpelling(bundle.path)
        guard resolvedSource == physicalSpelling(source), resolvedBundle == bundlePath,
              try isPrivate(root, kind: .typeDirectory), try isPrivate(mailbox, kind: .typeDirectory),
              try isPrivate(file, kind: .typeRegular),
              try isPrivate(mailbox.appendingPathComponent("w"), kind: .typeSocket),
              let pin = try? JSONDecoder().decode(Pin.self, from: Data(contentsOf: file)),
              pin.phase == phase, pin.bundle == bundlePath,
              pin.previewSamples == PreviewCopySample.allCases,
              pin.witnessPID > 1, pin.witnessUID == getuid()
        else { throw ClipboardFault.witness }
        return Self(pin: pin, root: root)
    }

    private static func isPrivate(_ file: URL, kind: FileAttributeType) throws -> Bool {
        guard canonical(file.path) == physicalSpelling(file.path) else { return false }
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        return attrs[.type] as? FileAttributeType == kind
            && (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid()
            && ((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o077 == 0
    }

    func checkPeer(_ witness: ClipboardWitnessChannel?) throws {
        guard let pin else {
            if witness != nil { throw ClipboardFault.witness }
            return
        }
        guard let witness, let root else { throw ClipboardFault.witness }
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout.size(ofValue: pid))
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getsockopt(witness.descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0,
              pid == pin.witnessPID, getpeereid(witness.descriptor, &uid, &gid) == 0, uid == pin.witnessUID
        else { throw ClipboardFault.witness }
        var executable = [CChar](repeating: 0, count: 4096)
        let size = executable.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        let expected = root.appendingPathComponent("tools/clipboard-witness").path
        let reported = String(decoding: executable.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard size > 0, Self.physicalSpelling(reported) == expected, Self.canonical(reported) == expected
        else { throw ClipboardFault.witness }
        try witness.ensureLive()
    }
}

/// The job supplies a short-lived launch record from the shell that owns
/// the synthetic console. Process identity is checked independently of it.
struct PreviewHostedLaunch {
    private let record: URL
    private let fingerprint: Fingerprint
    private let chain: [PreviewProcessLink]
    private let runner: PreviewProcessLink

    private struct Fingerprint: Equatable {
        let inode: UInt64
        let device: UInt64
        let changed: Date

        init?(_ attributes: [FileAttributeKey: Any], type: FileAttributeType, mode: Int) {
            guard attributes[.type] as? FileAttributeType == type,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  (attributes[.posixPermissions] as? NSNumber)?.intValue == mode,
                  let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value,
                  let changed = attributes[.modificationDate] as? Date else { return nil }
            self.inode = inode
            self.device = device
            self.changed = changed
        }
    }

    static func requested(_ environment: [String: String]) -> Bool {
        if environment["MD2_HOSTED_COPY_REQUIRED"] != nil || environment["MD2_HOSTED_COPY_LAUNCH"] != nil { return true }
        return environment["GITHUB_ACTIONS"] == "true" && environment["GITHUB_EVENT_NAME"] == "pull_request"
            && environment["GITHUB_REPOSITORY"] == "stutiredboy/Markdown2"
            && environment["GITHUB_REF"] == "refs/pull/109/merge"
    }

    static func acceptsSelection(sample: PreviewCopySample, environment: [String: String], supervised: Bool,
                                 command: String, samples: String) -> Bool {
        let part = sample == .code ? "gui-copy-code" : "gui-copy-link"
        let filter = "^MD2CoreTests[.]NarrowPreviewGUITests/\(sample.method)$"
        return environment["GITHUB_ACTIONS"] == "true" && environment["MD2_HOSTED_COPY_REQUIRED"] == "1"
            && environment["MD2_HOSTED_COPY_LAUNCH"] != nil
            && environment["MD2_RUNNER_ENVIRONMENT"] == "github-hosted"
            && environment["GITHUB_EVENT_NAME"] == "pull_request"
            && environment["GITHUB_REPOSITORY"] == "stutiredboy/Markdown2"
            && environment["GITHUB_REF"] == "refs/pull/109/merge"
            && environment["MD2_RUN_GUI_TESTS"] == "1" && environment["MD2_EXPECT_PANDOC"] == "1"
            && !supervised && environment[PreviewCopyAdmission.phaseKey] == nil
            && environment[ClipboardWitnessChannel.environmentKey] == nil
            && environment["MD2_SYNTHETIC_PASTEBOARD_SEED"] == nil
            && environment["MD2_GUI_PART"] == part
            && command == "swift test --disable-swift-testing --filter \(filter)"
            && samples == (sample == .code ? "code" : "bare,link")
    }

    static func open(admission: PreviewCopyAdmission, sample: PreviewCopySample, source: String, bundle: URL,
                     environment: [String: String]) throws -> Self? {
        guard requested(environment) else { return nil }
        #if arch(arm64)
        let arm64 = true
        #else
        let arm64 = false
        #endif
        let files = FileManager.default
        guard arm64, ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26,
              let temp = environment["RUNNER_TEMP"].flatMap(PreviewCopyAdmission.canonical),
              let work = environment["GITHUB_WORKSPACE"].flatMap(PreviewCopyAdmission.canonical),
              let actualSource = PreviewCopyAdmission.canonical(source),
              actualSource == work + "/Tests/MD2CoreTests/NarrowPreviewGUITests.swift",
              let actualBundle = PreviewCopyAdmission.canonical(bundle.path),
              actualBundle.hasPrefix(work + "/.build/"), actualBundle.hasSuffix(".xctest"),
              let location = environment["MD2_HOSTED_COPY_LAUNCH"],
              location == temp + "/md2-preview-copy-\(getuid()).lock/launch",
              PreviewCopyAdmission.canonical(location) == location
        else { throw ClipboardFault.preparation }
        let record = URL(fileURLWithPath: location)
        let attributes = try files.attributesOfItem(atPath: location)
        let directory = try files.attributesOfItem(atPath: record.deletingLastPathComponent().path)
        guard Fingerprint(directory, type: .typeDirectory, mode: 0o700) != nil,
              let fingerprint = Fingerprint(attributes, type: .typeRegular, mode: 0o600),
              let size = (attributes[.size] as? NSNumber)?.intValue, (1...4096).contains(size),
              let data = try? String(contentsOf: record, encoding: .utf8)
        else { throw ClipboardFault.preparation }
        let fields = data.split(separator: "\n").map(String.init)
        guard fields.count == 11, fields[0] == environment["GITHUB_RUN_ID"],
              fields[1] == environment["GITHUB_RUN_ATTEMPT"], fields[2] == environment["GITHUB_SHA"],
              fields[3] == work, let stepPID = pid_t(fields[4]), let runnerPID = pid_t(fields[5]),
              acceptsSelection(sample: sample, environment: environment, supervised: admission.supervised,
                               command: fields[9], samples: fields[10]),
              let step = PreviewProcesses.link(stepPID), step.parent == runnerPID,
              step.stamp.executable == "/bin/bash", step.stamp.uid == getuid(),
              let runner = PreviewProcesses.link(runnerPID), runner.stamp.uid == step.stamp.uid,
              URL(fileURLWithPath: runner.stamp.executable).lastPathComponent == "Runner.Worker",
              runner.stamp.start <= step.stamp.start,
              Double(step.stamp.seconds) <= fingerprint.changed.timeIntervalSince1970,
              let swift = PreviewCopyAdmission.canonical(fields[7]),
              let xctest = PreviewCopyAdmission.canonical(fields[8]),
              let developer = PreviewCopyAdmission.canonical(fields[6]),
              swift.hasPrefix(developer + "/"), xctest.hasPrefix(developer + "/"),
              let leaf = PreviewProcesses.link(getpid()), leaf.stamp.executable == xctest
        else { throw ClipboardFault.preparation }
        let swiftBin = URL(fileURLWithPath: swift).deletingLastPathComponent().path
        let launchers = Set(["/usr/bin/swift", swift, swiftBin + "/swift-package", swiftBin + "/swift-test"]
            .compactMap(PreviewCopyAdmission.canonical))
        var chain = [leaf]
        while let tail = chain.last, tail.parent != stepPID {
            guard chain.count < 12, tail.parent > 1,
                  let parent = PreviewProcesses.link(tail.parent),
                  launchers.contains(parent.stamp.executable),
                  parent.stamp.start <= tail.stamp.start,
                  !chain.contains(where: { $0.stamp.pid == tail.parent }) else { throw ClipboardFault.preparation }
            chain.append(parent)
        }
        guard chain.count >= 2, chain.allSatisfy({ $0.stamp.uid == step.stamp.uid && $0.stamp.start >= step.stamp.start })
        else { throw ClipboardFault.preparation }
        let launch = Self(record: record, fingerprint: fingerprint, chain: chain + [step], runner: runner)
        try launch.check()
        return launch
    }

    func check() throws {
        guard Self.ownsConsole(),
              PreviewCopyAdmission.canonical(record.path) == record.path,
              let attributes = try? FileManager.default.attributesOfItem(atPath: record.path),
              Fingerprint(attributes, type: .typeRegular, mode: 0o600) == fingerprint,
              PreviewProcesses.link(runner.stamp.pid) == runner,
              chain.reversed().allSatisfy({ PreviewProcesses.link($0.stamp.pid) == $0 }),
              PreviewProcesses.link(runner.stamp.pid) == runner else { throw ClipboardFault.context }
    }

    private static func ownsConsole() -> Bool {
        var console = stat()
        return stat("/dev/console", &console) == 0 && console.st_uid == getuid()
    }
}

enum DedicatedContentFailure: String, Error {
    case unprovenProfile, envelope, decode, rawKeys, dictionaryType, attachments
    case url, mime, encoding, frame, data, archiveMain, htmlBytes, order, stopped
    case metadata, layout, ownership, generation, missingData, emptyRepresentation, representationDrift, representationContent
}

struct HostedCaptureRejection: Equatable {
    enum Stage: String { case first, recheck, nativeFirst, nativeConsume }
    enum Reason: String {
        case archiveEnvelope, archiveMain, linkMarkup, rtfStructure, html, text, custom, utf16
        case absent, drift, nativeNil, nativeMismatch
    }

    let sample: PreviewCopySample
    let stage: Stage
    let field: DedicatedCaptureRejection.Field
    let reason: Reason

    var observation: String {
        "MD2_PREVIEW_HOSTED_REJECT sample=\(sample.rawValue) stage=\(stage.rawValue) "
            + "field=\(field.rawValue) reason=\(reason.rawValue)"
    }
}

struct DedicatedCaptureRejection: Equatable {
    enum Field: String, CaseIterable {
        case archive, rtf, html, text, custom, utf16
    }

    let cause: DedicatedContentFailure
    let field: Field?
    let boardShape: Bool?
    let rowShape: Bool?
    let notReached: [Field]
}

/// Only the bounded object graph used by the independently configured 166 oracle.
/// Validate it before converting a dictionary, which would lose duplicate keys.
struct DedicatedArchive {
    private let bytes: [UInt8]
    private let ranges: [Range<Int>]
    private let root: Int
    private let referenceWidth: Int
    private var seen: Set<Int> = []

    static let main = "WebMainResource"
    static let attachments: Set<String> = ["WebSubresources", "WebSubframeArchives"]
    static let strings: Set<String> = ["WebResourceURL", "WebResourceMIMEType", "WebResourceTextEncodingName", "WebResourceFrameName"]
    static let payload = "WebResourceData"

    init(_ data: Data) throws {
        guard (41...262_144).contains(data.count) else { throw DedicatedContentFailure.envelope }
        let bytes = Array(data)
        let trailer = bytes.count - 32
        guard bytes.starts(with: "bplist00".utf8), bytes[trailer..<trailer + 6].allSatisfy({ $0 == 0 })
        else { throw DedicatedContentFailure.envelope }
        let offsetWidth = Int(bytes[trailer + 6]), referenceWidth = Int(bytes[trailer + 7])
        guard (1...8).contains(offsetWidth), (1...8).contains(referenceWidth),
              let count = Self.integer(bytes, at: trailer + 8, width: 8, end: bytes.count), (1...24).contains(count),
              let root = Self.integer(bytes, at: trailer + 16, width: 8, end: bytes.count), root < count,
              let table = Self.integer(bytes, at: trailer + 24, width: 8, end: bytes.count), table > 8,
              table <= trailer, trailer - table == count * offsetWidth,
              Self.fits(count, width: referenceWidth), Self.fits(table, width: offsetWidth)
        else { throw DedicatedContentFailure.envelope }

        var offsets: [Int] = []
        for index in 0..<count {
            guard let offset = Self.integer(bytes, at: table + index * offsetWidth, width: offsetWidth, end: trailer),
                  (8..<table).contains(offset) else { throw DedicatedContentFailure.envelope }
            offsets.append(offset)
        }
        let ordered = offsets.indices.sorted { offsets[$0] < offsets[$1] }
        guard let first = ordered.first, offsets[first] == 8, Set(offsets).count == count
        else { throw DedicatedContentFailure.envelope }
        var ranges = Array(repeating: 0..<0, count: count)
        for (position, index) in ordered.enumerated() {
            let end = position + 1 < count ? offsets[ordered[position + 1]] : table
            ranges[index] = offsets[index]..<end
        }
        self.bytes = bytes
        self.ranges = ranges
        self.root = root
        self.referenceWidth = referenceWidth
    }

    mutating func validate() throws {
        let top = try dictionary(root, required: [Self.main], allowed: Self.attachments.union([Self.main]))
        let mainID = top[Self.main]!
        guard mainID != root else { throw DedicatedContentFailure.envelope }
        for key in Self.attachments.sorted() {
            if let id = top[key] {
                let array = try object(id, kind: 0xA0, mismatch: .attachments)
                guard array.count == 0, array.body.isEmpty else { throw DedicatedContentFailure.attachments }
            }
        }
        let mainKeys = Self.strings.union([Self.payload])
        let main = try dictionary(mainID, required: mainKeys, allowed: mainKeys)
        for key in Self.strings.sorted() {
            _ = try ascii(main[key]!, mismatch: .dictionaryType)
        }
        let data = try object(main[Self.payload]!, kind: 0x40, mismatch: .dictionaryType)
        guard data.count == data.body.count else { throw DedicatedContentFailure.envelope }
        guard (1...131_072).contains(data.count) else { throw DedicatedContentFailure.data }
        guard seen.count == ranges.count else { throw DedicatedContentFailure.envelope }
    }

    private mutating func dictionary(_ id: Int, required: Set<String>, allowed: Set<String>) throws -> [String: Int] {
        let dict = try object(id, kind: 0xD0, mismatch: .dictionaryType)
        guard dict.count <= allowed.count else { throw DedicatedContentFailure.rawKeys }
        let refSpan = dict.count * referenceWidth
        guard dict.body.count == refSpan * 2 else { throw DedicatedContentFailure.envelope }
        var entries: [String: Int] = [:]
        for index in 0..<dict.count {
            let lower = dict.body.lowerBound + index * referenceWidth
            let key = try reference(lower, end: dict.body.upperBound)
            let value = try reference(lower + refSpan, end: dict.body.upperBound)
            let name = try ascii(key, mismatch: .rawKeys)
            guard allowed.contains(name), entries.updateValue(value, forKey: name) == nil
            else { throw DedicatedContentFailure.rawKeys }
        }
        guard required.isSubset(of: entries.keys) else { throw DedicatedContentFailure.rawKeys }
        return entries
    }

    private mutating func ascii(_ id: Int, mismatch: DedicatedContentFailure) throws -> String {
        let string = try object(id, kind: 0x50, mismatch: mismatch)
        guard string.count == string.body.count else { throw DedicatedContentFailure.envelope }
        guard string.count <= 256, bytes[string.body].allSatisfy({ (32...126).contains($0) }) else { throw mismatch }
        return String(decoding: bytes[string.body], as: UTF8.self)
    }

    private mutating func object(_ id: Int, kind: UInt8, mismatch: DedicatedContentFailure)
        throws -> (count: Int, body: Range<Int>) {
        guard ranges.indices.contains(id) else { throw DedicatedContentFailure.envelope }
        let range = ranges[id]
        let marker = bytes[range.lowerBound]
        guard marker & 0xf0 == kind else { throw mismatch }
        seen.insert(id)
        var position = range.lowerBound + 1
        var count = Int(marker & 0x0f)
        if count == 15 {
            guard position < range.upperBound, (0x10...0x13).contains(bytes[position])
            else { throw DedicatedContentFailure.envelope }
            let width = 1 << (bytes[position] & 0x0f)
            position += 1
            guard let value = Self.integer(bytes, at: position, width: width, end: range.upperBound), value >= 15
            else { throw DedicatedContentFailure.envelope }
            count = value
            position += width
        }
        return (count, position..<range.upperBound)
    }

    private func reference(_ position: Int, end: Int) throws -> Int {
        guard let id = Self.integer(bytes, at: position, width: referenceWidth, end: end), ranges.indices.contains(id)
        else { throw DedicatedContentFailure.envelope }
        return id
    }

    private static func fits(_ value: Int, width: Int) -> Bool {
        width == 8 || UInt64(value) < (UInt64(1) << (width * 8))
    }

    private static func integer(_ bytes: [UInt8], at start: Int, width: Int, end: Int) -> Int? {
        guard (1...8).contains(width), start >= 0, end <= bytes.count, start <= end, width <= end - start else { return nil }
        let value = bytes[start..<start + width].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return Int(exactly: value)
    }
}
