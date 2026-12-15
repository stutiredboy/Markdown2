import Foundation

/// The same policy factory is used by the live closure and the no-board tests.
@MainActor
enum PreviewPolicyFactory {
    static func make(
        supervised: Bool, sample: PreviewCopySample, text: String, href: String?, page: URL,
        styles: () throws -> [String: Set<String>],
        peer: () throws -> Void, version: () -> (String?, String?), context: () throws -> Bool,
        plan: () throws -> DedicatedContentPlan, reference: () throws -> Data, install: () throws -> Bool,
        reject: @escaping (DedicatedCaptureRejection) -> Void
    ) throws -> PreviewCopyRepresentations {
        try peer()
        if supervised {
            let (release, build) = version()
            guard release == "22625", build == "22625.2.8.11.9" else { throw ClipboardFault.preparation }
        }
        guard try context() else { throw ClipboardFault.context }
        let local = try styles()
        guard supervised else {
            return .init(text: text, href: href, page: page, styles: local, rtf: nil)
        }
        let pinned = try plan()
        guard pinned.sample == sample, pinned.evidenceMatches(text: text, href: href, page: page),
              PreviewCopyRepresentations.isPreviewPage(page)
        else { throw ClipboardFault.preparation }
        let service = try reference()
        guard !service.isEmpty, service.count <= 65_536 else { throw ClipboardFault.preparation }
        let rtf: Data
        if sample == .link {
            guard text == DedicatedContentPlan.link, href == text,
                  let native = PreviewRTFReference.nativeAutolink(from: service, link: text)
            else { throw ClipboardFault.preparation }
            rtf = native
        } else {
            rtf = service
        }
        guard try context(), try plan() == pinned, try install(), try context(), try plan() == pinned
        else { throw ClipboardFault.context }
        return .init(text: text, href: href, page: page, styles: local, rtf: rtf,
                     dedicatedContent: pinned, dedicatedRejection: reject)
    }
}
