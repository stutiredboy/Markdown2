import Foundation

/// The same policy factory is used by the live closure and the no-board tests.
@MainActor
enum PreviewPolicyFactory {
    static func makeHosted(
        sample: PreviewCopySample, text: String, href: String?, page: URL,
        check: @escaping () throws -> Void, context: @escaping () throws -> Bool,
        plan: @escaping () throws -> DedicatedContentPlan,
        reference: (DedicatedContentPlan, () throws -> Void) throws -> Data,
        install: () throws -> Bool
    ) throws -> PreviewCopyRepresentations {
        try check()
        guard try context(), PreviewCopyRepresentations.isPreviewPage(page) else { throw ClipboardFault.context }
        let content = try plan()
        guard content.sample == sample, content.evidenceMatches(text: text, href: href, page: page)
        else { throw ClipboardFault.preparation }
        let fixture = HostedRTFFixture(sample: sample, theme: content.theme)
        guard fixture.text == text, fixture.href == href else { throw ClipboardFault.preparation }

        // Exercise the read barriers on known bytes before calling the
        // platform importer. The actual finite reference gets the same check.
        let archives = try HostedPreviewArchive.references(for: content)
        let hosted = PreviewCopyRepresentations.HostedContent(plan: content, archives: archives)
        func policy(_ rtf: Data) -> PreviewCopyRepresentations {
            .init(text: text, href: href, page: page, styles: [:], rtf: rtf, hosted: hosted)
        }
        try exerciseHostedPolicy(policy(Data([0x41])), check: check)
        func validateBinding() throws {
            try check()
            guard try context(), try plan() == content else { throw ClipboardFault.context }
        }
        try validateBinding()
        let bytes = try reference(content, validateBinding)
        try validateBinding()
        guard (1...65_536).contains(bytes.count),
              PreviewRTFReference.matches(bytes, text: text, href: nil)
        else { throw ClipboardFault.preparation }
        let result = policy(bytes)
        try exerciseHostedPolicy(result, check: check)
        try validateBinding()
        guard try install() else { throw ClipboardFault.context }
        try check()
        return result
    }

    static func exerciseHostedPolicy(_ policy: PreviewCopyRepresentations, check: () throws -> Void) throws {
        typealias Type = PreviewCopyRepresentations.PasteType
        let row = PreviewCopyRepresentations.row166
        let top = PreviewCopyRepresentations.board166
        let completionGeneration = 14
        guard let hosted = policy.hosted, let rtf = policy.rtf,
              let archive = hosted.archives.min(by: { $0.lexicographicallyPrecedes($1) }),
              let alternate = hosted.archives.first(where: { $0 != archive }),
              let custom = PreviewCopyRepresentations.customVectors.first else { throw ClipboardFault.preparation }
        let original = [archive, rtf, hosted.plan.h, Data(policy.text.utf8), custom,
                        Data([0xff, 0xfe]) + Data(policy.text.utf16.flatMap {
                            [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)]
                        })]
        var reads: [Type] = []
        func capture(_ payloads: [Data], order: [Type] = row, generation: Int = 14,
                     reference: ClipboardSample? = nil) throws -> ClipboardSample {
            reads.removeAll()
            try check()
            return try policy.capture(reference: reference, generation: { generation },
                metadata: { (top, [order]) }, types: { $0 }, data: { _, type in
                    reads.append(type)
                    return row.firstIndex(of: type).map { payloads[$0] }
                }, check: check, expectedGeneration: completionGeneration, diagnose: false)
        }
        func rejecting(_ expected: ClipboardFault, reads expectedReads: [Type],
                       _ attempt: () throws -> ClipboardSample) throws {
            let outcome = Result(catching: attempt)
            guard case let .failure(error) = outcome else { throw ClipboardFault.preparation }
            guard error as? ClipboardFault == expected, reads == expectedReads else {
                throw error
            }
        }
        let frozen = try capture(original)
        guard reads == row, try capture(original, reference: frozen) == frozen, reads == row
        else { throw ClipboardFault.preparation }
        try rejecting(.unapproved, reads: []) { try capture(original, order: Array(row.reversed())) }
        try rejecting(.ownership, reads: []) { try capture(original, generation: 15) }
        for index in original.indices {
            var changed = original
            changed[index][changed[index].startIndex] ^= 1
            let prefix = Array(row.prefix(index + 1))
            try rejecting(.incomplete, reads: prefix) { try capture(changed) }
            try rejecting(.representationBytes, reads: prefix) { try capture(changed, reference: frozen) }
        }
        var equivalentArchive = original
        equivalentArchive[0] = alternate
        guard try capture(equivalentArchive).contents != frozen.contents else { throw ClipboardFault.preparation }
        try rejecting(.representationBytes, reads: [row[0]]) {
            try capture(equivalentArchive, reference: frozen)
        }
    }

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
