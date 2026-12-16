import AppKit
import XCTest

@MainActor
private final class ArchiveMemoryBoard: ClipboardBoard {
    var generation = 7
    var current = false
    var bytes: [Data?]
    var boardTypes = PreviewCopyRepresentations.board166
    var itemTypes = PreviewCopyRepresentations.row166
    var metadataPresent = true
    var nativeText: String
    var dataReads: [Int] = []
    var stringReads = 0
    var clears = 0
    var candidateCaptures = 0
    var genericCaptures = 0
    var writes = 0
    var onMetadata: (() -> Void)?
    var onRead: (() -> Void)?

    init(_ sample: FixedPreviewVectors.Sample) {
        self.bytes = sample.row.map(Optional.some)
        self.nativeText = sample.text
    }

    func publish() {
        writes += 1
        generation += 1
        current = true
    }

    func clear() -> Int {
        clears += 1
        generation += 1
        current = false
        return generation
    }

    func capture(allowing: Set<NSPasteboard.PasteboardType>) throws -> ClipboardSample {
        genericCaptures += 1
        XCTAssertFalse(current)
        return ClipboardSample(generation: generation, contents: .empty)
    }

    func readString() -> String? {
        stringReads += 1
        return nativeText
    }

    func capturePreview(_ policy: PreviewCopyRepresentations, reference: ClipboardSample?,
                        check: () throws -> Void) throws -> ClipboardSample {
        try capturePreview(policy, reference: reference, expectedGeneration: nil, check: check)
    }

    func captureHostedPreview(_ policy: PreviewCopyRepresentations, reference: ClipboardSample?,
                              expectedGeneration: Int, check: () throws -> Void) throws -> ClipboardSample {
        try capturePreview(policy, reference: reference, expectedGeneration: expectedGeneration, check: check)
    }

    private func capturePreview(_ policy: PreviewCopyRepresentations, reference: ClipboardSample?,
                                expectedGeneration: Int?, check: () throws -> Void) throws -> ClipboardSample {
        candidateCaptures += 1
        return try policy.capture(reference: reference, generation: { generation }, metadata: {
            self.onMetadata?()
            if !self.metadataPresent { return nil }
            return self.current ? (self.boardTypes, [self.itemTypes]) : ([], [])
        }, types: { $0 }, data: { _, key in
            let field = PreviewCopyRepresentations.row166.firstIndex(of: key)!
            self.dataReads.append(field)
            self.onRead?()
            return self.bytes[field]
        }, check: check, expectedGeneration: expectedGeneration, diagnose: policy.hosted == nil,
           hostedReject: policy.hostedRejection)
    }
}

@MainActor
final class PreviewFixedTransactionTests: XCTestCase {
    private let valid = ControlledPasteboard.PreviewTiming(arm: { true }, awaitSignal: { true }, valid: { true })

    private func expect(_ fault: ClipboardFault, _ operation: @autoclosure () throws -> Any,
                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            XCTAssertEqual($0 as? ClipboardFault, fault, file: file, line: line)
        }
    }

    private func start(_ scope: ControlledPasteboard, _ board: ArchiveMemoryBoard,
                       timing: ControlledPasteboard.PreviewTiming? = nil, publish: Bool = true) throws {
        try scope.beginCopy(context: { true }, timing: timing ?? valid)
        try scope.dispatchCopy(context: { true }) {
            if publish { board.publish() }
            return true
        }
    }

    func testAllRepresentationsFailClosed() throws {
        let vectors = try FixedPreviewVectors()
        let fields = DedicatedCaptureRejection.Field.allCases
        let invalid: [(Data?, ClipboardFault)] = [(nil, .unreadable), (Data(), .incomplete), (Data([1]), .incomplete)]
        var evaluated = 0
        for (name, sample) in vectors.samples.sorted(by: { $0.key < $1.key }) {
            for index in fields.indices {
                for (value, expected) in invalid {
                    let board = ArchiveMemoryBoard(sample)
                    board.bytes[index] = value
                    var policy = try vectors.policy(name)
                    var reports: [DedicatedCaptureRejection] = []
                    policy.dedicatedRejection = { reports.append($0) }
                    let scope = try ControlledPasteboard(board: board, initial: .empty)
                    scope.setPreviewPolicy(policy)
                    try start(scope, board)
                    expect(expected, try scope.pollPreviewCopy())
                    expect(.stopped, try scope.pollPreviewCopy())
                    expect(.stopped, try scope.finish())
                    XCTAssertEqual(scope.firstFault, expected)
                    XCTAssertEqual(reports.count, 1)
                    XCTAssertEqual(reports.first?.field, fields[index])
                    XCTAssertEqual(reports.first?.boardShape, true)
                    XCTAssertEqual(reports.first?.rowShape, true)
                    XCTAssertEqual(reports.first?.notReached, Array(fields.dropFirst(index + 1)))
                    if value == nil { XCTAssertEqual(reports.first?.cause, .missingData) }
                    if value == Data() { XCTAssertEqual(reports.first?.cause, .emptyRepresentation) }
                    XCTAssertEqual(board.dataReads, Array(0...index))
                    XCTAssertEqual(board.stringReads, 0)
                    XCTAssertEqual(board.clears, 1)
                    XCTAssertFalse(scope.didRestore)
                    evaluated += 1
                }
            }
            for layer in 0..<3 {
                let board = ArchiveMemoryBoard(sample)
                if layer == 0 { board.boardTypes.swapAt(0, 1) }
                if layer == 1 { board.itemTypes.swapAt(0, 1) }
                if layer == 2 { board.metadataPresent = false }
                var policy = try vectors.policy(name)
                var reports: [DedicatedCaptureRejection] = []
                policy.dedicatedRejection = { reports.append($0) }
                let scope = try ControlledPasteboard(board: board, initial: .empty)
                scope.setPreviewPolicy(policy)
                try start(scope, board)
                expect(layer == 2 ? .unreadable : .unapproved, try scope.pollPreviewCopy())
                XCTAssertTrue(board.dataReads.isEmpty)
                XCTAssertEqual(reports.count, 1)
                XCTAssertEqual(reports.first?.boardShape, layer == 2 ? nil : layer == 1)
                XCTAssertEqual(reports.first?.rowShape, layer == 2 ? nil : layer == 0)
                XCTAssertEqual(reports.first?.notReached, fields)
            }
        }
        XCTAssertEqual(evaluated, 54)
        print("MD2_ARCHIVE_FIELD_MATRIX cases=\(evaluated) layoutOrMetadata=9 noReadAfterStop=true")
    }

    func testFullOperationAllSamplesAndRawBytesOnEveryRead() throws {
        let vectors = try FixedPreviewVectors()
        for (name, sample) in vectors.samples.sorted(by: { $0.key < $1.key }) {
            let board = ArchiveMemoryBoard(sample)
            let policy = try vectors.policy(name)
            let scope = try ControlledPasteboard(board: board, initial: .empty)
            scope.setPreviewPolicy(policy)
            try start(scope, board, timing: .init(arm: { true }, awaitSignal: {
                XCTAssertEqual(board.candidateCaptures, 0)
                return true
            }, valid: { true }), publish: false)
            XCTAssertFalse(try scope.pollPreviewCopy())
            XCTAssertTrue(board.dataReads.isEmpty)
            board.publish()
            XCTAssertTrue(try scope.pollPreviewCopy())
            try scope.observeCopy(context: { true })
            XCTAssertTrue(try scope.consumeCopy(expected: sample.text))
            try scope.finish()
            try scope.verifyTeardown()
            XCTAssertTrue(scope.didRestore)
            XCTAssertEqual(board.clears, 2)
            XCTAssertEqual(board.writes, 1)
            XCTAssertEqual(board.stringReads, 2)
            XCTAssertEqual(board.dataReads, Array(repeating: Array(0..<6), count: 8).flatMap { $0 })
            for mutation in 0..<8 {
                let changed = ArchiveMemoryBoard(sample)
                var reports: [DedicatedCaptureRejection] = []
                var guarded = policy
                guarded.dedicatedRejection = { reports.append($0) }
                let other = try ControlledPasteboard(board: changed, initial: .empty)
                other.setPreviewPolicy(guarded)
                try start(other, changed)
                if mutation == 6 { changed.nativeText += "!" }
                if mutation == 7 { changed.onRead = { changed.generation += 1 } }
                if mutation == 6 { expect(.incomplete, try other.pollPreviewCopy()); continue }
                if mutation == 7 {
                    expect(.changedDuringRead, try other.pollPreviewCopy())
                    XCTAssertEqual(reports.first?.cause, .generation)
                    XCTAssertEqual(changed.dataReads, [0])
                    continue
                }
                XCTAssertTrue(try other.pollPreviewCopy())
                if mutation == 0 {
                    changed.bytes[0] = sample.alternateArchive
                } else if mutation == 4 {
                    changed.bytes[4] = sample.alternateCustom
                } else {
                    changed.bytes[mutation]?.append(0)
                }
                expect(.representationBytes, try other.observeCopy(context: { true }))
                XCTAssertEqual(reports.count, 1)
                XCTAssertEqual(reports.first?.cause, .representationDrift)
                XCTAssertEqual(Array(changed.dataReads.suffix(mutation + 1)), Array(0...mutation))
                XCTAssertFalse(other.didRestore)
            }
        }
        print("MD2_ARCHIVE_TRANSACTIONS samples=3 driftOrNativeText=24 complete=true")
    }

    func testHostedMutationStopsWithoutFurtherReadsOrRecovery() throws {
        let vectors = try FixedPreviewVectors()
        let known = try XCTUnwrap(vectors.samples["bare"])
        let dedicated = try vectors.policy("bare")
        let plan = try XCTUnwrap(dedicated.dedicatedContent)
        let archives = try HostedPreviewArchive.references(for: plan)
        let archive = try XCTUnwrap(archives.first)
        let policy = PreviewCopyRepresentations(text: plan.text, href: plan.href, page: plan.page, styles: [:],
            rtf: known.row[1], hosted: .init(plan: plan, archives: archives))
        func prepare(clock: @escaping () -> UInt64 = { 0 }) throws -> (ControlledPasteboard, ArchiveMemoryBoard) {
            let board = ArchiveMemoryBoard(known)
            board.bytes[0] = archive
            let scope = try ControlledPasteboard(board: board, initial: .empty, clock: clock)
            scope.setPreviewPolicy(policy)
            return (scope, board)
        }
        func transaction() throws -> (ControlledPasteboard, ArchiveMemoryBoard) {
            let (scope, board) = try prepare()
            let operation = scope.operation + 1
            let timing = ControlledPasteboard.PreviewTiming(arm: { true }, awaitSignal: { [weak scope] in
                guard let scope else { throw ClipboardFault.context }
                try scope.bindHostedCompletion(operation: operation)
                return true
            }, valid: { true })
            try scope.beginCopy(context: { true }, timing: timing)
            try scope.dispatchCopy(context: { true }) {
                board.publish()
                return true
            }
            return (scope, board)
        }
        func assertStopped(_ scope: ControlledPasteboard, _ board: ArchiveMemoryBoard, reads: [Int], writes: Int = 1) {
            let stringReads = board.stringReads
            expect(.stopped, try scope.pollPreviewCopy())
            expect(.stopped, try scope.finish())
            expect(.stopped, try scope.verifyTeardown())
            XCTAssertEqual(board.dataReads, reads)
            XCTAssertEqual(board.writes, writes)
            XCTAssertEqual(board.clears, 1)
            XCTAssertEqual(board.stringReads, stringReads)
            if reads.isEmpty { XCTAssertEqual(stringReads, 0) }
            XCTAssertFalse(scope.didRestore)
        }
        let prematureCompletions: [(String, ClipboardFault)] = [
            ("declarationOnly", .context), ("expired", .expired), ("duplicate", .reentry),
            ("unchanged", .ownership), ("empty", .ownership)
        ]
        for (caseName, fault) in prematureCompletions {
            var now: UInt64 = 0
            let (scope, board) = try prepare(clock: { now })
            let operation = scope.operation + 1
            let timing = ControlledPasteboard.PreviewTiming(arm: { true }, awaitSignal: { [weak scope] in
                guard let scope else { throw ClipboardFault.context }
                if caseName == "declarationOnly" { return true }
                if caseName == "expired" { now = 5_000_000_000 }
                try scope.bindHostedCompletion(operation: operation)
                if caseName == "duplicate" { try scope.bindHostedCompletion(operation: operation) }
                return true
            }, valid: { true })
            try scope.beginCopy(context: { true }, timing: timing)
            let dispatch = Result {
                try scope.dispatchCopy(context: { true }) {
                    if caseName != "unchanged" { board.publish() }
                    if caseName == "empty" { board.current = false }
                    return true
                }
            }
            if caseName == "empty" {
                try dispatch.get()
                expect(fault, try scope.pollPreviewCopy())
            } else {
                expect(fault, try dispatch.get())
                XCTAssertEqual(board.candidateCaptures, 0)
            }
            expect(.stopped, try scope.bindHostedCompletion(operation: operation))
            assertStopped(scope, board, reads: [], writes: caseName == "unchanged" ? 0 : 1)
        }
        for index in PreviewCopyRepresentations.row166.indices {
            let prefix = Array(0...index)
            for afterFirst in [false, true] {
                let (scope, board) = try transaction()
                if afterFirst { XCTAssertTrue(try scope.pollPreviewCopy()) }
                let priorReads = board.dataReads
                var mutated = try XCTUnwrap(board.bytes[index])
                mutated[mutated.startIndex] ^= 1
                board.bytes[index] = mutated
                if afterFirst { expect(.representationBytes, try scope.observeCopy(context: { true })) }
                else { expect(.incomplete, try scope.pollPreviewCopy()) }
                assertStopped(scope, board, reads: priorReads + prefix)
            }
        }
        let (wrongGeneration, changed) = try transaction()
        changed.publish()
        expect(.ownership, try wrongGeneration.pollPreviewCopy())
        assertStopped(wrongGeneration, changed, reads: [], writes: 2)
        let (duringMetadata, metadataBoard) = try transaction()
        metadataBoard.onMetadata = { [weak metadataBoard] in metadataBoard?.publish() }
        expect(.changedDuringRead, try duringMetadata.pollPreviewCopy())
        assertStopped(duringMetadata, metadataBoard, reads: [], writes: 2)
        let (validScope, validBoard) = try transaction()
        XCTAssertTrue(try validScope.pollPreviewCopy())
        try validScope.observeCopy(context: { true })
        XCTAssertTrue(try validScope.consumeCopy(expected: plan.text))
        try validScope.finish()
        try validScope.verifyTeardown()
        XCTAssertTrue(validScope.didRestore)
        XCTAssertEqual(validBoard.clears, 2)
        XCTAssertEqual(validBoard.writes, 1)
    }

    func testHostedLinkEquivalenceDoesNotReleaseAFaultedBoard() throws {
        let vectors = try FixedPreviewVectors()
        let info = try XCTUnwrap(vectors.samples["link"])
        let plan = info.plan
        let service = AutolinkRTFFixture.service(plan.text)
        let native = try XCTUnwrap(PreviewRTFReference.nativeAutolink(from: service, link: plan.text))
        var reports: [HostedCaptureRejection] = []
        var policy = try PreviewPolicyFactory.makeHosted(sample: .link, text: plan.text, href: plan.href, page: plan.page,
            check: {}, context: { true }, plan: { plan }, reference: { _, bound in
                try bound()
                return native
            },
            install: { true })
        policy.hostedRejection = { reports.append($0) }
        let archive = try XCTUnwrap(policy.hosted?.archives.first)
        let styled = Data(String(decoding: plan.h, as: UTF8.self)
            .replacingOccurrences(of: "var(--accent)", with: plan.theme.accent).utf8)
        func wrapArchive(_ markup: String, wrongPage: Bool = false, attachments: Bool = false) throws -> Data {
            var root = try XCTUnwrap(PropertyListSerialization.propertyList(from: archive, format: nil) as? [String: Any])
            var resource = try XCTUnwrap(root["WebMainResource"] as? [String: Any])
            resource["WebResourceData"] = Data(("<!DOCTYPE html><body dir='ltr'>" + markup + "</body>").utf8)
            if wrongPage { resource["WebResourceURL"] = "md2-doc://document/BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB/index.html" }
            root["WebMainResource"] = resource
            if attachments { root["WebSubresources"] = ["synthetic-sentinel"] }
            return try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        }
        let wrapped = "<span><a href='\(plan.text)'><span>\(plan.text)</span></a></span>"
        let equivalentArchive = try wrapArchive(wrapped)
        func transaction(_ setup: (ArchiveMemoryBoard) -> Void = { _ in }) throws
            -> (ControlledPasteboard, ArchiveMemoryBoard) {
            let board = ArchiveMemoryBoard(info)
            board.bytes[0] = equivalentArchive
            board.bytes[1] = service
            board.bytes[2] = styled
            setup(board)
            let scope = try ControlledPasteboard(board: board, initial: .empty, clock: { 0 })
            scope.setPreviewPolicy(policy)
            let operation = scope.operation + 1
            let timing = ControlledPasteboard.PreviewTiming(arm: { true }, awaitSignal: { [weak scope] in
                guard let scope else { throw ClipboardFault.context }
                try scope.bindHostedCompletion(operation: operation)
                return true
            }, valid: { true })
            try scope.beginCopy(context: { true }, timing: timing)
            try scope.dispatchCopy(context: { true }) {
                board.publish()
                return true
            }
            return (scope, board)
        }
        func counters(_ board: ArchiveMemoryBoard) -> [Int] {
            [board.dataReads.count, board.stringReads, board.clears, board.writes, board.candidateCaptures,
             board.genericCaptures, board.generation]
        }
        func assertStopped(_ scope: ControlledPasteboard, _ board: ArchiveMemoryBoard) {
            let counts = counters(board)
            expect(.stopped, try scope.pollPreviewCopy())
            expect(.stopped, try scope.finish())
            expect(.stopped, try scope.verifyTeardown())
            XCTAssertEqual(counters(board), counts)
            XCTAssertFalse(scope.didRestore)
        }
        let (drift, oldBoard) = try transaction()
        XCTAssertTrue(try drift.pollPreviewCopy())
        oldBoard.bytes[2] = plan.h
        expect(.representationBytes, try drift.observeCopy(context: { true }))
        XCTAssertEqual(reports, [.init(sample: .link, stage: .recheck, field: .html, reason: .drift)])
        assertStopped(drift, oldBoard)
        let oldCounts = counters(oldBoard)
        let (archiveDrift, archiveBoard) = try transaction()
        reports.removeAll()
        XCTAssertTrue(try archiveDrift.pollPreviewCopy())
        archiveBoard.bytes[0] = archive
        expect(.representationBytes, try archiveDrift.observeCopy(context: { true }))
        XCTAssertEqual(reports, [.init(sample: .link, stage: .recheck, field: .archive, reason: .drift)])
        assertStopped(archiveDrift, archiveBoard)

        for bad in [
            try wrapArchive(wrapped, wrongPage: true), try wrapArchive(wrapped, attachments: true),
            try wrapArchive("<a style='color: var(--accent)'>\(plan.text)</a>"),
            try wrapArchive("<a href='\(plan.text)' hidden>\(plan.text)</a>"),
            try wrapArchive("<a href='\(plan.text)'>\(plan.text)x</a>")
        ] {
            let (wrongArchive, badBoard) = try transaction { $0.bytes[0] = bad }
            expect(.incomplete, try wrongArchive.pollPreviewCopy())
            XCTAssertEqual(badBoard.dataReads, [0])
            XCTAssertEqual(badBoard.stringReads, 0)
            assertStopped(wrongArchive, badBoard)
        }
        let (wrongHTML, htmlBoard) = try transaction { $0.bytes[2] = Data("<span>\(plan.text)</span>".utf8) }
        expect(.incomplete, try wrongHTML.pollPreviewCopy())
        XCTAssertEqual(htmlBoard.dataReads, [0, 1, 2])
        XCTAssertEqual(htmlBoard.stringReads, 0)
        assertStopped(wrongHTML, htmlBoard)

        let sentinel = "https://wrong.test/synthetic-sentinel"
        let (wrong, wrongBoard) = try transaction {
            let wrongTarget = String(decoding: service, as: UTF8.self).replacingOccurrences(
                of: "HYPERLINK \"\(plan.text)\"", with: "HYPERLINK \"\(sentinel)\"")
            $0.bytes[1] = Data(wrongTarget.utf8)
        }
        reports.removeAll()
        expect(.incomplete, try wrong.pollPreviewCopy())
        XCTAssertEqual(wrongBoard.dataReads, [0, 1])
        XCTAssertEqual(wrongBoard.stringReads, 0)
        XCTAssertEqual(reports.map(\.observation),
                       ["MD2_PREVIEW_HOSTED_REJECT sample=link stage=first field=rtf reason=rtfStructure"])
        assertStopped(wrong, wrongBoard)

        let (wrongText, textBoard) = try transaction { $0.nativeText = sentinel }
        reports.removeAll()
        expect(.incomplete, try wrongText.pollPreviewCopy())
        XCTAssertEqual(textBoard.stringReads, 1)
        XCTAssertEqual(reports, [.init(sample: .link, stage: .nativeFirst, field: .text, reason: .nativeMismatch)])
        assertStopped(wrongText, textBoard)

        let (wrongLayout, layoutBoard) = try transaction { $0.itemTypes.reverse() }
        expect(.unapproved, try wrongLayout.pollPreviewCopy())
        XCTAssertTrue(layoutBoard.dataReads.isEmpty)
        assertStopped(wrongLayout, layoutBoard)

        let (newGeneration, generationBoard) = try transaction()
        generationBoard.publish()
        expect(.ownership, try newGeneration.pollPreviewCopy())
        XCTAssertTrue(generationBoard.dataReads.isEmpty)
        assertStopped(newGeneration, generationBoard)

        let (valid, newBoard) = try transaction()
        XCTAssertTrue(try valid.pollPreviewCopy())
        try valid.observeCopy(context: { true })
        XCTAssertTrue(try valid.consumeCopy(expected: plan.text))
        try valid.finish()
        try valid.verifyTeardown()
        XCTAssertTrue(valid.didRestore)
        XCTAssertEqual(newBoard.clears, 2)
        XCTAssertEqual(newBoard.stringReads, 2)
        XCTAssertEqual(counters(oldBoard), oldCounts)
    }

    func testMissingProofTimingProtectionAndCleanupNeverReadOrWrite() throws {
        let vectors = try FixedPreviewVectors()
        let info = try XCTUnwrap(vectors.samples["bare"])
        let base = try vectors.policy("bare")
        for mode in ["proof", "timing", "early", "expired", "disconnected", "reentry", "late", "restore"] {
            let board = ArchiveMemoryBoard(info)
            var now: UInt64 = 0
            var connected = true
            var current = true
            let scope = try ControlledPasteboard(board: board, initial: .empty, clock: { now }, checkWitness: {
                if !connected { throw ClipboardFault.witness }
            })
            var policy = base
            if mode == "proof" { policy.dedicatedContent = nil }
            scope.setPreviewPolicy(policy)
            if mode == "proof" || mode == "timing" {
                expect(mode == "proof" ? .preparation : .context, try scope.beginCopy(context: { true }))
                XCTAssertEqual(board.clears, 0)
                XCTAssertEqual(board.writes, 0)
                continue
            }
            let timing = ControlledPasteboard.PreviewTiming(arm: { mode != "early" }, awaitSignal: {
                XCTAssertEqual(board.candidateCaptures, 0)
                if mode == "expired" { now = 5_000_000_000 }
                if mode == "disconnected" { connected = false }
                if mode == "reentry" { _ = try scope.pollPreviewCopy() }
                return true
            }, valid: { current })
            try scope.beginCopy(context: { true }, timing: timing)
            let command = { try scope.dispatchCopy(context: { true }) { board.publish(); return true } }
            let fault: ClipboardFault
            switch mode {
            case "early": fault = .context
            case "expired": fault = .expired
            case "disconnected": fault = .witness
            case "reentry": fault = .reentry
            case "late", "restore":
                try command()
                XCTAssertTrue(try scope.pollPreviewCopy())
                if mode == "restore" {
                    try scope.observeCopy(context: { true })
                    XCTAssertTrue(try scope.consumeCopy(expected: info.text))
                    current = false
                    expect(.context, try scope.finish())
                } else {
                    current = false
                    expect(.context, try scope.observeCopy(context: { true }))
                }
                fault = .context
            default: throw ClipboardFault.context
            }
            if mode != "late", mode != "restore" {
                expect(fault, try command())
                XCTAssertEqual(board.candidateCaptures, 0)
                XCTAssertEqual(board.writes, mode == "early" ? 0 : 1)
            }
            let count = board.candidateCaptures
            expect(.stopped, try scope.verifyTeardown())
            XCTAssertEqual(scope.firstFault, fault)
            XCTAssertEqual(board.candidateCaptures, count)
            XCTAssertEqual(board.clears, 1)
            XCTAssertFalse(scope.didRestore)
        }
        print("MD2_ARCHIVE_TIMING cases=8 primaryErrorStable=true noRecoveryMutation=true")
    }
}


@MainActor
private struct FixedPreviewVectors {
    struct Sample {
        let plan: DedicatedContentPlan
        let row: [Data]
        let alternateArchive: Data
        let alternateCustom: Data
        var text: String { plan.text }
    }

    let samples: [String: Sample]

    init(theme: DedicatedContentPlan.Theme = .light) throws {
        let page = URL(string: "md2-doc://document/AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA/index.html")!
        let pairs = try PreviewCopySample.allCases.map { role -> (String, Sample) in
            let plan = DedicatedContentPlan(sample: role, page: page, theme: theme)
            let h = PreviewFactoryTests.independentHTML(role, theme)
            let w = Data(("<!DOCTYPE html><body dir=\"ltr\">" + h + "</body>").utf8)
            let resource: [String: Any] = ["WebResourceData": w, "WebResourceMIMEType": "text/html",
                "WebResourceURL": page.absoluteString, "WebResourceTextEncodingName": "UTF-8", "WebResourceFrameName": ""]
            let archive = try PropertyListSerialization.data(fromPropertyList: ["WebMainResource": resource],
                                                              format: .binary, options: 0)
            let alternative = try PropertyListSerialization.data(fromPropertyList:
                ["WebMainResource": resource, "WebSubresources": [], "WebSubframeArchives": []],
                format: .binary, options: 0)
            let rtf = Data("{\\rtf1 synthetic}".utf8)
            let vectors = PreviewCopyRepresentations.customVectors
            return (role.rawValue, .init(plan: plan, row: [
                archive, rtf, Data(h.utf8), Data(plan.text.utf8), vectors[0],
                Data([0xff, 0xfe]) + plan.text.data(using: .utf16LittleEndian)!
            ], alternateArchive: alternative, alternateCustom: vectors[1]))
        }
        samples = Dictionary(uniqueKeysWithValues: pairs)
    }

    func policy(_ name: String) throws -> PreviewCopyRepresentations {
        let sample = try XCTUnwrap(samples[name])
        return .init(text: sample.plan.text, href: sample.plan.href, page: sample.plan.page,
                     styles: [:], rtf: sample.row[1], dedicatedContent: sample.plan)
    }
}

extension PreviewFixedTransactionTests {
    func testAutolinkFactoryTransactionRequiresNativeRTFAndBothLinkRepresentations() throws {
        for theme in DedicatedContentPlan.Theme.allCases {
            let vectors = try FixedPreviewVectors(theme: theme)
            let info = try XCTUnwrap(vectors.samples["link"])
            let plan = info.plan
            let service = AutolinkRTFFixture.service(plan.text)
            let native = AutolinkRTFFixture.native(plan.text)
            var reports: [DedicatedCaptureRejection] = []
            let policy = try PreviewPolicyFactory.make(supervised: true, sample: .link, text: plan.text, href: plan.href,
                page: plan.page, styles: { [:] }, peer: {}, version: { ("22625", "22625.2.8.11.9") },
                context: { true }, plan: { plan }, reference: { service }, install: { true }, reject: { reports.append($0) })
            XCTAssertEqual(policy.rtf, native)
            let h = PreviewFactoryTests.independentHTML(.link, theme)
            let attribute = " href=\"\(plan.text)\""
            let badLinks = [h.replacingOccurrences(of: attribute, with: ""),
                            h.replacingOccurrences(of: attribute, with: " href=\"https://wrong.test/\"")]
            var rejects: [(Int, Data?, ClipboardFault, DedicatedContentFailure)] = [
                (1, nil, .unreadable, .missingData), (1, Data(), .incomplete, .emptyRepresentation),
                (1, service, .incomplete, .representationContent),
                (1, Data(plan.text.utf8), .incomplete, .representationContent),
                (1, native + Data([10]), .incomplete, .representationContent)
            ]
            for bad in badLinks {
                var plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: info.row[0], format: nil) as? [String: Any])
                var resource = try XCTUnwrap(plist["WebMainResource"] as? [String: Any])
                resource["WebResourceData"] = Data(("<!DOCTYPE html><body dir=\"ltr\">" + bad + "</body>").utf8)
                plist["WebMainResource"] = resource
                rejects.append((0, try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0),
                                .incomplete, .archiveMain))
                rejects.append((2, Data(bad.utf8), .incomplete, .htmlBytes))
            }
            func prepare(_ selected: PreviewCopyRepresentations,
                         _ mutate: (ArchiveMemoryBoard) -> Void = { _ in },
                         clock: @escaping () -> UInt64 = { 0 }) throws -> (ControlledPasteboard, ArchiveMemoryBoard) {
                reports.removeAll()
                let board = ArchiveMemoryBoard(info)
                board.bytes[1] = native
                mutate(board)
                let scope = try ControlledPasteboard(board: board, initial: .empty, clock: clock)
                scope.setPreviewPolicy(selected)
                try start(scope, board)
                return (scope, board)
            }
            func assertLocked(_ scope: ControlledPasteboard, _ board: ArchiveMemoryBoard, prefix: [Int]) {
                func counts() -> [Int] {
                    [board.candidateCaptures, board.genericCaptures, board.stringReads,
                     board.clears, board.writes, board.dataReads.count]
                }
                let before = counts()
                expect(.stopped, try scope.pollPreviewCopy())
                expect(.stopped, try scope.observeCopy(context: { true }))
                expect(.stopped, try scope.consumeCopy(expected: info.text))
                expect(.stopped, try scope.finish())
                expect(.stopped, try scope.verifyTeardown())
                XCTAssertEqual(counts(), before)
                XCTAssertEqual(Array(board.dataReads.suffix(prefix.count)), prefix)
                XCTAssertEqual(board.clears, 1)
                XCTAssertEqual(board.writes, 1)
                XCTAssertFalse(scope.didRestore)
            }
            for (index, value, fault, cause) in rejects {
                let (scope, board) = try prepare(policy, { $0.bytes[index] = value })
                expect(fault, try scope.pollPreviewCopy())
                XCTAssertEqual(reports.map(\.cause), [cause])
                XCTAssertEqual(board.dataReads, Array(0...index))
                XCTAssertEqual(board.stringReads, 0)
                assertLocked(scope, board, prefix: Array(0...index))
            }
            var now: UInt64 = 0
            let (expired, lateBoard) = try prepare(policy, { board in
                board.onRead = { [weak board] in if board?.dataReads == [0, 1] { now = 5_000_000_000 } }
            }, clock: { now })
            expect(.expired, try expired.pollPreviewCopy())
            XCTAssertEqual(lateBoard.dataReads, [0, 1])
            assertLocked(expired, lateBoard, prefix: [0, 1])
            let (changed, changedBoard) = try prepare(policy, { board in
                board.onRead = { [weak board] in
                    if let board, board.dataReads == [0, 1] { board.generation += 1 }
                }
            })
            expect(.changedDuringRead, try changed.pollPreviewCopy())
            XCTAssertEqual(changedBoard.dataReads, [0, 1])
            assertLocked(changed, changedBoard, prefix: [0, 1])
            let old = PreviewCopyRepresentations(text: plan.text, href: plan.href, page: plan.page, styles: [:],
                rtf: service, dedicatedContent: plan)
            let (oldScope, oldBoard) = try prepare(old)
            expect(.incomplete, try oldScope.pollPreviewCopy())
            XCTAssertEqual(oldBoard.dataReads, [0, 1])
            assertLocked(oldScope, oldBoard, prefix: [0, 1])
            for (selected, first, replacement) in [(policy, native, service), (old, service, native)] {
                let (scope, board) = try prepare(selected, { $0.bytes[1] = first })
                XCTAssertTrue(try scope.pollPreviewCopy())
                let before = board.dataReads.count
                board.bytes[1] = replacement
                expect(.representationBytes, try scope.observeCopy(context: { true }))
                XCTAssertEqual(Array(board.dataReads.dropFirst(before)), [0, 1])
                assertLocked(scope, board, prefix: [0, 1])
            }
            let (scope, board) = try prepare(policy)
            XCTAssertTrue(try scope.pollPreviewCopy())
            try scope.observeCopy(context: { true })
            XCTAssertTrue(try scope.consumeCopy(expected: info.text))
            try scope.finish()
            try scope.verifyTeardown()
            XCTAssertTrue(scope.didRestore)
            XCTAssertEqual(board.clears, 2)
            XCTAssertEqual(board.writes, 1)
            XCTAssertEqual(board.stringReads, 2)
            XCTAssertEqual(board.dataReads, Array(repeating: Array(0..<6), count: 8).flatMap { $0 })
        }
    }

    func testStyleOrderDriftClosesTheRealFactoryAndScope() throws {
        let activationPolicy = NSApplication.shared.activationPolicy()
        defer { XCTAssertEqual(NSApplication.shared.activationPolicy(), activationPolicy) }
        let vectors = try FixedPreviewVectors()
        let bytes = try XCTUnwrap(vectors.samples["bare"])
        let sourcePolicy = try vectors.policy("bare")
        let pinned = try XCTUnwrap(sourcePolicy.dedicatedContent)
        var blocked = 0
        for mode in ["betweenR", "afterDispatch", "beforeRestore"] {
            let fixture = try StyleOrderSyntheticPage(.bare, pinned.theme, order: "gj", page: sourcePolicy.page)
            var bound = false
            var pins = 0
            var references = 0
            var installs = 0
            var injected = false
            var postInjectionRejections = 0
            func check() throws -> Bool {
                guard bound else { return true }
                let accepted = try fixture.proof("check") != nil
                if injected && !accepted { postInjectionRejections += 1 }
                return accepted
            }
            func injectOrderDrift() throws {
                XCTAssertEqual(pins, 1)
                XCTAssertFalse(injected)
                XCTAssertEqual(try fixture.proof("check")?["order"], "gj")
                try fixture.swapBlocks()
                XCTAssertEqual(try fixture.proof("audit")?["order"], "jg")
                injected = true
            }
            func makePolicy() throws -> PreviewCopyRepresentations {
                try PreviewPolicyFactory.make(supervised: true, sample: .bare, text: pinned.text,
                    href: pinned.href, page: pinned.page, styles: { [:] }, peer: {},
                    version: { ("22625", "22625.2.8.11.9") }, context: check,
                    plan: {
                        let plan = try fixture.readProof(bound ? "check" : "pin", transactionStage: mode)
                        if !bound { pins += 1 }
                        bound = true
                        return plan
                    }, reference: {
                        guard try check() else { throw ClipboardFault.context }
                        // Two modeled references share the original snapshot.
                        // Neither this test nor its synthetic WebKit page opens a board.
                        let firstReference = bytes.row[1]
                        references += 1
                        guard try check() else { throw ClipboardFault.context }
                        if mode == "betweenR" { try injectOrderDrift() }
                        guard try check() else { throw ClipboardFault.context }
                        let secondReference = bytes.row[1]
                        references += 1
                        guard firstReference == secondReference, try check() else { throw ClipboardFault.context }
                        return firstReference
                    }, install: { installs += 1; return true }, reject: { _ in XCTFail() })
            }
            if mode == "betweenR" {
                var acquisitions = 0
                expect(.context, try NativeTestClipboard.enterPreview(prepare: makePolicy, hasWitness: true) { _ in
                    acquisitions += 1
                })
                XCTAssertEqual(pins, 1)
                XCTAssertTrue(injected)
                XCTAssertEqual(references, 1)
                XCTAssertEqual(postInjectionRejections, 1)
                XCTAssertEqual(installs, 0)
                XCTAssertEqual(acquisitions, 0)
                print("MD2_621_FACTORY stage=betweenR pins=\(pins) references=\(references) rejected=\(postInjectionRejections) acquisitions=\(acquisitions)")
                blocked += 1
                continue
            }
            let memory = ArchiveMemoryBoard(bytes)
            let scope = try ControlledPasteboard(board: memory, initial: .empty)
            scope.setPreviewPolicy(try makePolicy())
            XCTAssertEqual(pins, 1)
            XCTAssertEqual(references, 2)
            XCTAssertEqual(installs, 1)
            let controlledTiming = ControlledPasteboard.PreviewTiming(arm: { true }, awaitSignal: {
                if mode == "afterDispatch" {
                    XCTAssertTrue(memory.current)
                    XCTAssertEqual(memory.writes, 1)
                    try injectOrderDrift()
                }
                return true
            }, valid: check)
            try scope.beginCopy(context: check, timing: controlledTiming)
            func dispatch() throws {
                try scope.dispatchCopy(context: check) { memory.publish(); return true }
            }
            if mode == "afterDispatch" {
                expect(.context, try dispatch())
                XCTAssertEqual(scope.stage, .dispatchAfter)
                XCTAssertEqual(memory.candidateCaptures, 0)
                XCTAssertEqual(memory.stringReads, 0)
                XCTAssertTrue(memory.dataReads.isEmpty)
            } else {
                try dispatch()
                XCTAssertTrue(try scope.pollPreviewCopy())
                try scope.observeCopy(context: check)
                XCTAssertTrue(try scope.consumeCopy(expected: bytes.text))
                let captureCount = memory.candidateCaptures
                let stringCount = memory.stringReads
                let dataCount = memory.dataReads.count
                XCTAssertGreaterThan(captureCount, 0)
                XCTAssertEqual(stringCount, 2)
                XCTAssertEqual(scope.stage, .consumeAfter)
                try injectOrderDrift()
                expect(.context, try scope.finish())
                XCTAssertEqual(scope.stage, .restoreBefore)
                XCTAssertEqual(memory.candidateCaptures, captureCount)
                XCTAssertEqual(memory.stringReads, stringCount)
                XCTAssertEqual(memory.dataReads.count, dataCount)
            }
            XCTAssertTrue(injected)
            XCTAssertEqual(postInjectionRejections, 1)
            XCTAssertEqual(scope.firstFault, .context)
            XCTAssertEqual(memory.clears, 1)
            XCTAssertEqual(memory.writes, 1)
            XCTAssertFalse(scope.didRestore)
            print("MD2_621_FACTORY stage=\(mode) pins=\(pins) rejectedAt=\(scope.stage.rawValue) "
                + "captures=\(memory.candidateCaptures) strings=\(memory.stringReads) clears=\(memory.clears) "
                + "writes=\(memory.writes) restored=\(scope.didRestore)")
            blocked += 1
        }
        XCTAssertEqual(blocked, 3)
        print("MD2_621_FACTORY fixedFactoryOrScopeStagesStopped=\(blocked)")
    }
}
