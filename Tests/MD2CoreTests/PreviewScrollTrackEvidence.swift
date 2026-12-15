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
                        "1a1a1ff84f80f18b63fdb5eea861e4efa0ccea21a991501f742671e95578b626")
            }
        }
    }

    struct Trial {
        let role: Role
        let input: Input
        var loadedFixtureSource: String? = nil
        /// Only an explicit fault fixture may gather click evidence from input
        /// outside the allowlist. It must still fail the final input review.
        var observingFault = false
    }

    struct Sample {
        let token: UUID
        let window: Int
        let viewport: [Double]
        let point: CGPoint
        let windowPoint: CGPoint
        let windowSize: CGSize
        let screen: NSNumber
        let layout: String
        let receiver: String
        let y: Double
        let evidence: PreviewScrollTrackProbe.Evidence

        func matches(_ other: Self) -> Bool {
            screen == other.screen && viewport == other.viewport && point == other.point
                && layout == other.layout && receiver == other.receiver && windowSize == other.windowSize
                && abs(windowPoint.x - other.windowPoint.x) <= 0.5
                && abs(windowPoint.y - other.windowPoint.y) <= 0.5
        }
    }

    static func verify(_ input: Input, load: (Trial) throws -> Sample) throws {
        var samples: [Role: Sample] = [:]
        for role in Role.allCases {
            let sample = try load(Trial(role: role, input: input))
            if let hidden = samples[.hidden] {
                guard sample.matches(hidden), !samples.values.contains(where: { $0.token == sample.token || $0.window == sample.window }) else {
                    throw rejection(.hitChanged, "\(role.rawValue) changed the host/layout or reused a sample")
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

    static func rejection(_ cause: PreviewScrollTrackProbe.Cause, _ details: String) -> PreviewScrollTrackProbe.Failure {
        .init(stage: .click, cause: cause, description: "native track click failed (\(cause.rawValue)): \(details)")
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func nativeRegistration(_ entries: [WKUserScript]) -> [[String]] {
        entries.enumerated().map { index, entry in
            // The existing review admits the two exact diagram label variants.
            let localizedViewer = index == 2 && entry.source == PreviewMermaidViewer.script(language: .english)
            let source = localizedViewer ? PreviewMermaidViewer.script(language: .zhHans) : entry.source
            return [String(index), String(entry.injectionTime.rawValue), entry.isForMainFrameOnly ? "main" : "all", source]
        }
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
