import AppKit
import CryptoKit
import WebKit
import XCTest
@testable import MD2App

/// The five page instances establish a result only for the reviewed inputs.
/// A successful comparison does not observe WebKit's internal dispatch.
@MainActor
struct PreviewScrollTrackGroup {
    // The reviewed inventory includes the exact simplified Chinese image
    // fallback labels as well as the localized diagram bootstrap.
    static let reviewedPreviewLanguage: AppLanguage = .zhHans

    enum Role: String, CaseIterable {
        case hidden, sealed, witness, option, ordinary
    }

    enum Input: String {
        case normal, stopped, geometryChange, halfScreen, findRead, findSplit

        var markdown: String? {
            switch self {
            case .halfScreen:
                return "# Edited Document\n\n" + String(repeating: "A paragraph for scrolling.\n\n", count: 120)
            case .findRead, .findSplit:
                let filler = String(repeating: "Filler paragraph.\n\n", count: 65)
                return filler + "# Middle section\n\nNeedle in this section.\n\n" + filler
            default: return nil
            }
        }

        var fixtureSource: String? {
            switch self {
            case .normal: return ""
            case .stopped: return PreviewScrollTrackProbeTests.stoppedScript
            case .geometryChange: return PreviewScrollTrackProbeTests.geometryChangeScript
            default: return nil
            }
        }

        var findQuery: String? {
            self == .findRead || self == .findSplit ? "Needle" : nil
        }

        /// Inventory of the reviewed fixture and preview loaders. The native
        /// inventory includes the injection time and frame scope. The first
        /// product script executes in `.page`, the remaining nine in
        /// `.defaultClient`, as installed by MarkdownPreviewView/WebDocumentLoader.
        var reviewedInventory: (dom: String, native: String) {
            let empty = "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"
            switch self {
            case .normal: return ("9efd6099105de9e84bed8c8f6c8a3779a5db990e50e853ceb9086a787641f16a", empty)
            case .stopped: return ("58ce8c59848b094196ed539441d613fd518499f20a4544816d4f208f9dc61874", empty)
            case .geometryChange: return ("6451a7f347890942ba7b4689e247af3eedf7f82b47204cd3eeb1031200e73396", empty)
            case .halfScreen, .findRead, .findSplit:
                return ("b90a44d6778a65e4de1220d0dd668e5512796195caff1d4966d788b315dacbff",
                        "f3bde0b73ff163a5d2f240d78f9d393139c7d190177535c94d0a302b005154e7")
            }
        }
    }

    /// Window server numbers can be reused after a trial orders out its host.
    /// Preserve an object identity without keeping the closed window alive.
    final class WindowIdentities {
        final class Identity {
            fileprivate weak var window: AnyObject?

            fileprivate init(_ window: AnyObject) { self.window = window }
        }

        private var ids: [Identity] = []

        func identity(of window: AnyObject) -> Identity {
            if let existing = ids.first(where: { $0.window === window }) { return existing }
            let identity = Identity(window)
            ids.append(identity)
            return identity
        }
    }

    struct Trial {
        let role: Role
        let input: Input
        var windows = WindowIdentities()
        var loadedFixtureSource: String? = nil
        /// Only an explicit fault fixture may gather click evidence from input
        /// outside the allowlist. It must still fail the final input review.
        var observingFault = false
    }

    struct Sample {
        let token: UUID
        let window: WindowIdentities.Identity
        let windowNumber: Int
        let viewport: [Double]
        let hiddenViewportChange: String?
        let point: CGPoint
        let windowPoint: CGPoint
        let windowSize: CGSize
        let screen: NSNumber
        let layout: String
        let receiver: String
        let y: Double
        let evidence: PreviewScrollTrackProbe.Evidence

        func differences(from other: Self) -> [String] {
            [("screen", screen == other.screen), ("viewport", viewport == other.viewport),
             ("point", point == other.point), ("layout", layout == other.layout),
             ("receiver", receiver == other.receiver), ("windowSize", windowSize == other.windowSize),
             ("windowX", abs(windowPoint.x - other.windowPoint.x) <= 0.5),
             ("windowY", abs(windowPoint.y - other.windowPoint.y) <= 0.5)]
                .compactMap { $0.1 ? nil : $0.0 }
        }
    }

    static func verify(_ input: Input, load: (Trial) throws -> Sample) throws {
        var samples: [Role: Sample] = [:]
        let windows = WindowIdentities()
        for role in Role.allCases {
            let sample = try load(Trial(role: role, input: input, windows: windows))
            if let hidden = samples[.hidden] {
                let geometry = sample.differences(from: hidden)
                let repeatedPage = samples.values.contains { $0.token == sample.token }
                let repeatedWindow = samples.values.contains { $0.window === sample.window }
                let repeatedNumber = samples.values.contains { $0.windowNumber == sample.windowNumber }
                guard geometry.isEmpty, !repeatedPage, !repeatedWindow else {
                    throw rejection(.hitChanged, "\(input.rawValue) \(role.rawValue) "
                                    + "differences=\(geometry) repeatedPage=\(repeatedPage) "
                                    + "repeatedWindow=\(repeatedWindow) repeatedWindowNumber=\(repeatedNumber) "
                                    + "viewportDelta=\(viewportDifference(sample.viewport, hidden.viewport)) "
                                    + "layoutFields=\(layoutDifferences(sample.layout, hidden.layout)) "
                                    + "hideTrackDelta=\(hidden.hiddenViewportChange ?? "unavailable")")
                }
                if repeatedNumber {
                    print("MD2_TRACK_WINDOW input=\(input.rawValue) role=\(role.rawValue) recycledNumber=true distinctHost=true")
                }
            }
            samples[role] = sample
            let evidence = sample.evidence
            print("Scroll track \(input.rawValue) \(role.rawValue): \(sample.viewport) at \(sample.point) → \(sample.y)"
                + " clock=\(evidence.clock.rawValue) hover rAF=\(evidence.hoverWebFrames) display=\(evidence.hoverDisplayTicks)"
                + " starts=\(evidence.hoverStarts) stable=\(evidence.stableComparisons)"
                + " scroll=\(evidence.scrollsBefore)→\(evidence.scrollsAfter) down/up=1/1")
        }
        guard let hidden = samples[.hidden], let ordinary = samples[.ordinary], let option = samples[.option],
              let sealed = samples[.sealed], let witness = samples[.witness],
              abs(ordinary.y - sealed.y) <= 1, abs(ordinary.y - witness.y) <= 1 else {
            throw rejection(.trackUnproven, "\(input.rawValue) lacks matching sealed and write-observed controls")
        }
        let start = hidden.viewport[0], height = hidden.viewport[1], viewport = hidden.viewport[2]
        let smaller = min(ordinary.y, option.y)
        func centered(_ y: Double) -> Bool {
            abs((y + viewport / 2) / height * viewport - ordinary.point.y) <= 1
        }
        guard hidden.y == start, smaller > start, smaller - start <= viewport,
              abs(option.y - ordinary.y) > viewport, centered(option.y) != centered(ordinary.y) else {
            throw rejection(.trackUnproven, "\(input.rawValue) lacks distinct page and centered-jump responses")
        }
        print("Scroll track verified \(input.rawValue): H=\(hidden.y) S=\(sealed.y) W=\(witness.y) O=\(option.y) A=\(ordinary.y)")
    }

    static func viewportDifference(_ current: [Double], _ previous: [Double]) -> String {
        let fields = ["scrollY", "scrollHeight", "clientHeight", "innerWidth", "clientWidth", "innerHeight"]
        guard current.count == fields.count, previous.count == fields.count else { return "unavailable" }
        let changes = fields.indices.compactMap { i in
            current[i] == previous[i] ? nil : "\(fields[i]):\(current[i] - previous[i])"
        }
        return changes.isEmpty ? "none" : changes.joined(separator: ",")
    }

    static func layoutDifferences(_ current: String, _ previous: String) -> [String] {
        let fields = ["visibleText", "bodyBox", "mainBox", "pixelRatio", "scale"]
        func values(_ layout: String) -> [Any]? {
            (try? JSONSerialization.jsonObject(with: Data(layout.utf8))) as? [Any]
        }
        guard let a = values(current), let b = values(previous),
              a.count == fields.count, b.count == fields.count else { return ["unavailable"] }
        return fields.indices.compactMap { i in (a[i] as? NSObject)?.isEqual(b[i]) == true ? nil : fields[i] }
    }

    static func rejection(_ cause: PreviewScrollTrackProbe.Cause, _ details: String) -> PreviewScrollTrackProbe.Failure {
        .init(stage: .click, cause: cause, description: "native track click failed (\(cause.rawValue)): \(details)")
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static var nativeOverlayWidth: CGFloat {
        NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay)
    }

    static func overlayWidthClause(_ width: CGFloat) -> String {
        "x >= width - \(width) &&"
    }

    static func nativeRegistration(_ entries: [WKUserScript]) -> [[String]] {
        entries.enumerated().map { index, entry in
            // The existing review admits the two exact diagram label variants.
            let localizedViewer = index == 2 &&
                entry.source.utf8.elementsEqual(PreviewMermaidViewer.script(language: .english).utf8)
            let source = localizedViewer ? PreviewMermaidViewer.script(language: .zhHans) : entry.source
            return [String(index), String(entry.injectionTime.rawValue), entry.isForMainFrameOnly ? "main" : "all", source]
        }
    }

    /// Encode the original reviewed JSON bytes without depending on a
    /// Foundation build's choice of escapes for the same strings.
    static func nativeInventoryBytes(_ entries: [[String]]) -> Data {
        var bytes = Data()
        let hex = Array("0123456789abcdef".utf8)
        func append(_ text: String) { bytes.append(contentsOf: text.utf8) }
        func appendString(_ text: String) {
            bytes.append(0x22)
            for byte in text.utf8 {
                switch byte {
                case 0x22, 0x2f, 0x5c: bytes.append(contentsOf: [0x5c, byte])
                case 0x08: append(#"\b"#)
                case 0x09: append(#"\t"#)
                case 0x0a: append(#"\n"#)
                case 0x0c: append(#"\f"#)
                case 0x0d: append(#"\r"#)
                case 0...0x1f:
                    append(#"\u00"#)
                    bytes.append(hex[Int(byte >> 4)])
                    bytes.append(hex[Int(byte & 0xf)])
                default: bytes.append(byte)
                }
            }
            bytes.append(0x22)
        }
        bytes.append(0x5b)
        for (index, row) in entries.enumerated() {
            if index > 0 { bytes.append(0x2c) }
            bytes.append(0x5b)
            for (column, value) in row.enumerated() {
                if column > 0 { bytes.append(0x2c) }
                appendString(value)
            }
            bytes.append(0x5d)
        }
        bytes.append(0x5d)
        return bytes
    }

    // Diagnostic pins from the ordered source whose full original encoding
    // already matches the reviewed inventory. They never grant admission.
    private static let reviewedNativeSlots: [(injection: String, source: String)] = [
        ("1", "06a0184e16405fe719ab14fd81fc95a134e92d572e9e4a1f5660a3223f1a36b8"),
        ("0", "62320fe814bd971af9eef59fbb121d7c715c9857dad7a97e58a83ed923d6d89b"),
        ("1", "70c2ee2aaafd31c8a9c67965ac7cad06b76be05d8d57f7025815d64b2f3685e4"),
        ("1", "b2c266b0105c146173c24b42c1165b92ea64d408b6dc07baba7116f58c8ebf29"),
        ("1", "e929a17479102c204775e584d0c84d87d78a97c3ff087e9986ff324c4b791a30"),
        ("1", "bc2a1674961d8890dda24d3689bfa54ec9495522f23e99ab65b148e753541f1e"),
        ("1", "fb9df0244283fb8c79105589dd23bd3b3896c48b6368a85ebbe1499ad25a46ca"),
        ("1", "9c641b5076ef24bca4175054c1621a9bf44366ce49938048a30ad5da803a3a2b"),
        ("1", "30f956a509c886db7809d85c7ae7f9c827a5c2cfd4a936ec642b30a1144b3dcd"),
        ("0", "afcd572ab4d03b339a5926f098ab19a79433aaa8f548dc03c327cb35cc721358"),
    ]

    static func reviewedNativeSlotMatches(_ rows: [[String]]) -> (metadata: [Int], source: [Int]) {
        var metadata: [Int] = []
        var source: [Int] = []
        for (index, pair) in zip(rows, reviewedNativeSlots).enumerated() {
            let (row, expected) = pair
            guard row.count == 4 else { continue }
            if row[0] == String(index), row[1] == expected.injection, row[2] == "main" { metadata.append(index) }
            if digest(Data(row[3].utf8)) == expected.source { source.append(index) }
        }
        return (metadata, source)
    }

    // Only the witness page gets forwarding proxies. Install before any fixture
    // author code, so a cached/bound function is still observed.
    static let writeObserver = """
        (() => {
          if (Object.hasOwn(window, '__md2TrackWrites')) return true;
          const writes = Object.create(null), intact = [];
          function observe(owner, name, slot = 'value') {
            while (owner && !Object.hasOwn(owner, name)) owner = Object.getPrototypeOf(owner);
            if (!owner) throw Error('Missing scroll writer: ' + name);
            const descriptor = Object.getOwnPropertyDescriptor(owner, name);
            const proxy = new Proxy(descriptor[slot], { apply(fn, receiver, args) {
              writes[name] = (writes[name] || 0) + 1;
              return Reflect.apply(fn, receiver, args);
            }});
            Object.defineProperty(owner, name, {...descriptor, [slot]: proxy});
            intact.push(() => Object.getOwnPropertyDescriptor(owner, name)?.[slot] === proxy);
          }
          for (const owner of [window, Element.prototype]) {
            for (const name of ['scroll', 'scrollTo', 'scrollBy']) observe(owner, name);
          }
          observe(Element.prototype, 'scrollIntoView');
          observe(Element.prototype, 'scrollTop', 'set');
          observe(HTMLElement.prototype, 'focus');
          Object.defineProperty(window, '__md2TrackWrites', {value: () => intact.every(check => check()) ? {...writes} : null});
          return true;
        })()
        """
}
