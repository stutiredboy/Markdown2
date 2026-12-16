import AppKit
import XCTest

final class ControlledPasteboardTests: XCTestCase {
    @MainActor
    func testConsumerResultMustMatchBeforeTheNextWrite() throws {
        let initial = example("seed")
        let first = example("first fixture")
        let second = example("second fixture")

        for matches in [false, true] {
            let board = MemoryClipboard(initial)
            var trace: [(ControlledPasteboard.Stage, ClipboardFault?)] = []
            let scope = try ControlledPasteboard(board: board, initial: board.recipe(initial), trace: {
                trace.append(($0, $1))
            })
            try scope.replace(with: board.recipe(first))
            var actions = 0
            func attempt() throws -> String {
                try scope.consume {
                    actions += 1
                    return matches ? "expected pasted source" : "unchanged source"
                } verify: { $0 == "expected pasted source" }
            }
            if matches {
                XCTAssertEqual(try attempt(), "expected pasted source")
                try scope.replace(with: board.recipe(second))
                _ = try attempt()
                try scope.finish()
                XCTAssertEqual(actions, 2)
                XCTAssertEqual(board.writes, 3)
                XCTAssertEqual(board.contents, initial)
            } else {
                expect(.consumer, try attempt())
                XCTAssertEqual(scope.firstFault, .consumer)
                XCTAssertTrue(trace.contains { $0.0 == .consumeAfter && $0.1 == .consumer })
                XCTAssertFalse(trace.contains { $0.0 == .consumeAfter && $0.1 == nil })
                expect(.stopped, try scope.replace(with: board.recipe(second)))
                expect(.stopped, try attempt())
                expect(.stopped, try scope.finish())
                scope.recordFailure()
                XCTAssertEqual(scope.cleanupFault, .cleanup)
                XCTAssertEqual(actions, 1)
                XCTAssertEqual(board.clears, 1)
                XCTAssertEqual(board.writes, 1)
                XCTAssertEqual(board.contents, first)
            }
        }
    }

    @MainActor
    func testOrderedRoundTripRejectsReorderedAliases() throws {
        let first = example("first")
        let second = ClipboardContents(types: Array(first.types.reversed()), items: first.items)
        let board = MemoryClipboard(first)
        let scope = try ControlledPasteboard(board: board, initial: board.recipe(first))
        board.contents = second
        expect(.typeOrder, try scope.replace(with: board.recipe(first)))
        XCTAssertEqual(board.clears, 0)
        var reordered = first.items
        reordered[0].reverse()
        XCTAssertNotEqual(first, ClipboardContents(types: first.types, items: reordered))
    }

    @MainActor
    func testUnreadableRepresentationStopsBeforeClear() throws {
        let board = MemoryClipboard(example("known"))
        for fault: ClipboardFault in [.unreadable, .unapproved, .changedDuringRead, .incomplete] {
            board.captureFault = fault
            expect(fault, try ControlledPasteboard(board: board, initial: board.recipe(board.contents)))
        }
        XCTAssertEqual(board.clears, 0)
        XCTAssertEqual(board.writes, 0)
    }

    @MainActor
    func testNamedBoardRejectsUnapprovedProviderBeforeRequestingData() throws {
        let fixture = try makeNamedFixture()
        let named = fixture.board
        defer { if fixture.ownedHere { named.releaseGlobally() } }
        let board = AppKitClipboardBoard(board: named)
        let provider = SyntheticProvider()
        let item = NSPasteboardItem()
        let type = NSPasteboard.PasteboardType("test.md2.lazy")
        XCTAssertTrue(item.setDataProvider(provider, forTypes: [type]))
        _ = named.clearContents()
        XCTAssertTrue(named.writeObjects([item]))
        expect(.unapproved, try board.capture(allowing: []))
        XCTAssertEqual(provider.requests, 0)

        let eager = NSPasteboard.PasteboardType("test.md2.eager")
        let partial = NSPasteboard.PasteboardType("test.md2.unreadable")
        _ = named.declareTypes([eager, partial], owner: nil)
        XCTAssertTrue(named.setData(Data([1]), forType: eager))
        expect(.unreadable, try board.capture(allowing: [eager, partial]))
    }

    @MainActor
    func testUnwrittenScopeDoesNotRestore() throws {
        let board = MemoryClipboard(.empty)
        let scope = try ControlledPasteboard(board: board, initial: .empty)
        try scope.finish()
        try scope.verifyTeardown()
        XCTAssertEqual(board.clears, 0)
        XCTAssertEqual(board.writes, 0)

        enum FocusFailure: Error { case didNotFocus }
        for drifted in [false, true] {
            let original = example("initial")
            let untouched = MemoryClipboard(original)
            let scope = try ControlledPasteboard(board: untouched, initial: untouched.recipe(original))
            XCTAssertThrowsError(try {
                if drifted { untouched.generation += 1 }
                do { throw FocusFailure.didNotFocus } catch {
                    XCTAssertEqual(scope.recordFailure(), !drifted)
                    throw error
                }
            }()) { XCTAssertEqual($0 as? FocusFailure, .didNotFocus) }
            XCTAssertEqual(scope.cleanupFault, drifted ? .ownership : nil)
            XCTAssertEqual(untouched.clears, 0)
            XCTAssertEqual(untouched.writes, 0)
            XCTAssertFalse(scope.didRestore)
        }
    }

    @MainActor
    func testChangedGenerationOrSameGenerationBytesStopRestore() throws {
        for changeOwner in [false, true] {
            let seed = example("seed")
            let board = MemoryClipboard(seed)
            let scope = try ControlledPasteboard(board: board, initial: board.recipe(seed))
            try scope.replace(with: board.recipe(example("fixture")))
            try scope.consume {}
            if changeOwner { board.generation += 1 } else { board.contents = example("different") }
            let change: ClipboardFault = changeOwner ? .ownership : .representationBytes
            expect(change, try scope.finish())
            scope.recordFailure()
            XCTAssertEqual(scope.firstFault, change)
            XCTAssertEqual(scope.cleanupFault, change)
            XCTAssertEqual(board.clears, 1)
            XCTAssertEqual(board.writes, 1)
        }
    }

    @MainActor
    func testLateCopyAndPartialWriteStopBeforeConsumption() throws {
        let board = MemoryClipboard(.empty)
        let copied = example("copy")
        let scope = try ControlledPasteboard(board: board, initial: .empty)
        try scope.beginCopy { true }
        try scope.dispatchCopy(context: { true }) { true }
        XCTAssertFalse(try scope.pollCopy(allowing: copied.knownTypes, validate: { _ in true }, expected: "copy"))
        board.contents = copied
        XCTAssertTrue(try scope.pollCopy(allowing: copied.knownTypes, validate: { $0 == copied }, expected: "copy"))
        let changed = ClipboardContents(types: copied.types, items: [
            [copied.items[0][0], .init(type: auxiliary, bytes: Data([9]))]
        ])
        board.contents = changed
        expect(.representationBytes, try scope.observeCopy { true })
        expect(.stopped, try scope.consumeCopy(expected: "copy"))
        XCTAssertEqual(board.clears, 1)

        let partialBoard = MemoryClipboard(.empty)
        let partial = try ControlledPasteboard(board: partialBoard, initial: .empty)
        try partial.beginCopy { true }
        try partial.dispatchCopy(context: { true }) { true }
        partialBoard.contents = ClipboardContents(types: [.string], items: [[copied.items[0][0]]])
        expect(.incomplete, try partial.pollCopy(allowing: copied.knownTypes, validate: { $0 == copied }, expected: "copy"))
        XCTAssertEqual(partialBoard.writes, 0)
    }

    @MainActor
    func testCopyObservedAndRoundTripsEmptyAndMultipleItems() throws {
        let copied = example("copy")
        for initial in [ClipboardContents.empty, example("seed", multipleItems: true)] {
            for changesGeneration in [false, true] {
                let board = MemoryClipboard(initial)
                let scope = try ControlledPasteboard(board: board, initial: board.recipe(initial))
                try scope.beginCopy { true }
                var sends = 0
                try scope.dispatchCopy(context: { true }) {
                    sends += 1
                    board.contents = copied
                    if changesGeneration { board.generation += 1 }
                    return true
                }
                XCTAssertTrue(try scope.pollCopy(allowing: copied.knownTypes, validate: { $0 == copied }, expected: "copy"))
                try scope.observeCopy { true }
                XCTAssertTrue(try scope.consumeCopy(expected: "copy"))
                try scope.finish()
                try scope.verifyTeardown()
                XCTAssertEqual(sends, 1)
                XCTAssertEqual(board.contents, initial)
                XCTAssertEqual(board.clears, 2)
            }
        }
    }

    @MainActor
    func testCopyNeedsPostDispatchContextAndRejectsStaleCallback() throws {
        let copied = example("copy")
        for expires in [false, true] {
            let board = MemoryClipboard(.empty)
            var now: UInt64 = 0
            let scope = try ControlledPasteboard(board: board, initial: .empty, clock: { now })
            try scope.beginCopy { true }
            try scope.dispatchCopy(context: { true }) { board.contents = copied; return true }
            XCTAssertTrue(try scope.pollCopy(allowing: copied.knownTypes, validate: { $0 == copied }, expected: "copy"))
            if expires {
                expect(.expired, try scope.observeCopy {
                    now = 5_000_000_000
                    return true
                })
            } else {
                expect(.context, try scope.observeCopy { false })
            }
            expect(.stopped, try scope.consumeCopy(expected: "copy"))
            XCTAssertEqual(board.clears, 1)
        }
    }

    @MainActor
    func testCopyCannotUseMatchingSamplesWithoutObservationOrDispatchTwice() throws {
        let copied = example("copy")
        for dispatchTwice in [false, true] {
            let board = MemoryClipboard(.empty)
            let scope = try ControlledPasteboard(board: board, initial: .empty)
            try scope.beginCopy { true }
            var dispatches = 0
            try scope.dispatchCopy(context: { true }) { dispatches += 1; return true }
            if dispatchTwice {
                expect(.reentry, try scope.dispatchCopy(context: { true }) { dispatches += 1; return true })
            } else {
                board.contents = copied
                XCTAssertTrue(try scope.pollCopy(allowing: copied.knownTypes, validate: { $0 == copied }, expected: "copy"))
                expect(.reentry, try scope.consumeCopy(expected: "copy"))
            }
            XCTAssertEqual(dispatches, 1)
            XCTAssertEqual(board.clears, 1)
        }
    }

    @MainActor
    func testCopyReadCrossesGenerationAndDoesNotRestore() throws {
        let board = MemoryClipboard(.empty)
        let copied = example("copy")
        let scope = try ControlledPasteboard(board: board, initial: .empty)
        try scope.beginCopy { true }
        try scope.dispatchCopy(context: { true }) { board.contents = copied; return true }
        XCTAssertTrue(try scope.pollCopy(allowing: copied.knownTypes, validate: { $0 == copied }, expected: "copy"))
        try scope.observeCopy { true }
        board.onStringRead = { board.generation += 1 }
        expect(.ownership, try scope.consumeCopy(expected: "copy"))
        expect(.stopped, try scope.finish())
        XCTAssertEqual(board.clears, 1)
    }

    @MainActor
    func testPartialWriteAndRestoreFailureNeverRetryOrCoverPrimaryError() throws {
        for restore in [false, true] {
            let seed = example("seed")
            let board = MemoryClipboard(seed)
            let scope = try ControlledPasteboard(board: board, initial: board.recipe(seed))
            if restore {
                try scope.replace(with: board.recipe(example("fixture")))
                try scope.consume {}
                board.failWrite = true
                expect(.write, try scope.finish())
            } else {
                board.failWrite = true
                expect(.write, try scope.replace(with: board.recipe(example("fixture"))))
            }
            scope.recordFailure()
            XCTAssertEqual(scope.firstFault, .write)
            XCTAssertEqual(scope.cleanupFault, .cleanup)
            expect(.stopped, try scope.finish())
            XCTAssertEqual(board.clears, restore ? 2 : 1)
            XCTAssertEqual(board.writes, restore ? 2 : 1)
        }
    }

    @MainActor
    func testConsumerFailureDoesNotRestore() throws {
        struct BusinessError: Error, Equatable { let code: Int }
        let initial = example("initial")
        let fixture = example("fixture")
        let board = MemoryClipboard(initial)
        var trace: [(ControlledPasteboard.Stage, ClipboardFault)] = []
        let scope = try ControlledPasteboard(board: board, initial: board.recipe(initial), trace: { stage, fault in
            if let fault { trace.append((stage, fault)) }
        })
        try scope.replace(with: board.recipe(fixture))
        var actions = 0
        let primary = BusinessError(code: 3)
        XCTAssertThrowsError(try scope.consume {
            actions += 1
            throw primary
        }) { XCTAssertEqual($0 as? BusinessError, primary) }
        let readsBeforeCleanup = board.captures
        XCTAssertFalse(scope.recordFailure())
        XCTAssertEqual(scope.firstFault, .consumer)
        XCTAssertEqual(scope.cleanupFault, .cleanup)
        XCTAssertEqual(trace.map { $0.0 }, [.consumeAfter, .teardown])
        XCTAssertEqual(trace.map { $0.1 }, [.consumer, .cleanup])
        expect(.stopped, try scope.finish())
        expect(.stopped, try scope.verifyTeardown())
        expect(.stopped, try scope.replace(with: board.recipe(initial)))
        XCTAssertEqual(board.captures, readsBeforeCleanup)
        XCTAssertEqual(board.clears, 1)
        XCTAssertEqual(board.writes, 1)
        XCTAssertEqual(actions, 1)
        XCTAssertEqual(board.contents, fixture)
    }

    @MainActor
    func testNamedBoardWritesConsumesAndRestoresStrictly() throws {
        let fixture = try makeNamedFixture()
        let named = fixture.board
        defer { if fixture.ownedHere { named.releaseGlobally() } }
        let board = AppKitClipboardBoard(board: named)
        _ = board.clear()
        let seed = try ClipboardRecipe.appKit(board, allowing: NativeTestClipboard.textTypes) {
            $0.setString("synthetic seed", forType: .string)
        }
        XCTAssertTrue(seed.write())
        let scope = try ControlledPasteboard(board: board, initial: seed)
        let second = try ClipboardRecipe.appKit(board, allowing: NativeTestClipboard.textTypes) {
            $0.setString("synthetic change", forType: .string)
        }
        try scope.replace(with: second)
        try scope.consume { XCTAssertEqual(board.readString(), "synthetic change") }
        try scope.finish()
        try scope.verifyTeardown()
        XCTAssertEqual(try board.capture(allowing: seed.contents.knownTypes).contents, seed.contents)
    }

    @MainActor
    func testNamedFileURLAndPNGKeepNativeRepresentation() throws {
        let fixture = try makeNamedFixture()
        let named = fixture.board
        defer { if fixture.ownedHere { named.releaseGlobally() } }
        let board = AppKitClipboardBoard(board: named)
        _ = board.clear()
        let scope = try ControlledPasteboard(board: board, initial: .empty)
        let url = FileManager.default.temporaryDirectory.appending(path: "md2-synthetic.png")
        let file = try ClipboardRecipe.appKit(board, allowing: NativeTestClipboard.fileTypes) {
            NativeTestClipboard.writeFileURL(url, to: $0)
        }
        try scope.replace(with: file)
        try scope.consume {
            XCTAssertEqual(named.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])?.first as? URL, url)
        }
        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jVwAAAABJRU5ErkJggg=="))
        let image = try ClipboardRecipe.appKit(board, allowing: NativeTestClipboard.pngTypes) {
            $0.setData(png, forType: .png)
        }
        try scope.replace(with: image)
        try scope.consume { XCTAssertEqual(named.data(forType: .png), png) }
        try scope.finish()
        XCTAssertEqual(try board.capture(allowing: []).contents, .empty)
    }

    @MainActor
    func testReportDistinguishesItemAndRepresentationChanges() throws {
        let a = example("seed")
        let b = example("other")
        let initial = ClipboardContents(types: a.types, items: [a.items[0], b.items[0]])
        let expected = ClipboardSample(generation: 7, contents: initial)
        for (replacement, fault): (ClipboardContents, ClipboardFault) in [
            (.init(types: initial.types, items: initial.items.reversed()), .itemOrder),
            (.init(types: initial.types, items: [a.items[0]]), .itemStructure),
            (.init(types: initial.types, items: [a.items[0].reversed(), b.items[0]]), .representationOrder),
            (.init(types: initial.types, items: [[a.items[0][0]], b.items[0]]), .representationSet),
        ] {
            XCTAssertEqual(clipboardDifference(expected, .init(generation: 7, contents: replacement)), fault)
            XCTAssertEqual(clipboardDifference(expected, .init(generation: 8, contents: replacement)), .mixed)
        }
    }

    @MainActor
    func testPostRestoreAndBeforeNextOperationRejectLateChange() throws {
        let board = MemoryClipboard(.empty)
        let scope = try ControlledPasteboard(board: board, initial: .empty)
        try scope.replace(with: board.recipe(example("fixture")))
        try scope.consume {}
        try scope.finish()
        let restored = scope.sample
        board.generation += 1
        expect(.ownership, try scope.verifyTeardown())
        expect(.ownership, try ControlledPasteboard(board: board, initial: .empty, previous: restored))
        XCTAssertEqual(board.clears, 2)
        XCTAssertEqual(board.writes, 1)
    }

    @MainActor
    func testCopyRepresentationApprovalAcceptsSyntheticLocalMarkupAndRejectsDrift() throws {
        let archive = NSPasteboard.PasteboardType("com.apple.webarchive")
        let text = "synthetic"
        let page = URL(string: "md2-doc://document/BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB/index.html")!
        let policy = PreviewCopyRepresentations(text: text, href: nil, page: page, styles: [:], rtf: nil)
        func snapshot(_ type: NSPasteboard.PasteboardType, _ bytes: Data) -> ClipboardContents.Representation {
            .init(type: type, bytes: bytes)
        }
        let valid = "<span>synthetic</span>"
        XCTAssertTrue(policy.matches(snapshot(.html, Data(valid.utf8))))
        XCTAssertFalse(policy.matches(snapshot(.rtf, Data(valid.utf8))))
        XCTAssertFalse(policy.matches(snapshot(.html, Data("<img src=x>synthetic".utf8))))
        let main: [String: Any] = [
            "WebResourceData": Data(valid.utf8), "WebResourceMIMEType": "text/html",
            "WebResourceURL": page.absoluteString, "WebResourceTextEncodingName": "UTF-8"
        ]
        for subresources in [[], [main]] {
            let bytes = try PropertyListSerialization.data(fromPropertyList: [
                "WebMainResource": main, "WebSubresources": subresources
            ], format: .binary, options: 0)
            XCTAssertEqual(policy.matches(snapshot(archive, bytes)), subresources.isEmpty)
        }
    }

    private var auxiliary: NSPasteboard.PasteboardType { .init("test.md2.eager") }

    private func example(_ string: String, multipleItems: Bool = false) -> ClipboardContents {
        let row: [ClipboardContents.Representation] = [
            .init(type: .string, bytes: Data(string.utf8)), .init(type: auxiliary, bytes: Data([1]))
        ]
        return .init(types: [.string, auxiliary], items: multipleItems ? [row, Array(row.reversed())] : [row])
    }

    private func expect<T>(_ error: ClipboardFault, _ call: @autoclosure () throws -> T,
                           file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try call(), file: file, line: line) {
            XCTAssertEqual($0 as? ClipboardFault, error, file: file, line: line)
        }
    }
}

private final class SyntheticProvider: NSObject, NSPasteboardItemDataProvider {
    var requests = 0
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        requests += 1
        item.setString("synthetic", forType: type)
    }
}

@MainActor
private final class MemoryClipboard: ClipboardBoard {
    var contents: ClipboardContents
    var generation = 10
    var clears = 0
    var writes = 0
    var captures = 0
    var captureFault: ClipboardFault?
    var failWrite = false
    var onStringRead: (() -> Void)?

    init(_ contents: ClipboardContents) { self.contents = contents }

    func capture(allowing allowed: Set<NSPasteboard.PasteboardType>) throws -> ClipboardSample {
        captures += 1
        if let captureFault { throw captureFault }
        guard contents.knownTypes.isSubset(of: allowed) else { throw ClipboardFault.unapproved }
        return ClipboardSample(generation: generation, contents: contents)
    }

    func clear() -> Int {
        clears += 1
        generation += 1
        contents = .empty
        return generation
    }

    func readString() -> String? {
        onStringRead?()
        return contents.items.first?.first(where: { $0.type == .string })
            .flatMap { String(data: $0.bytes, encoding: .utf8) }
    }

    func recipe(_ value: ClipboardContents) -> ClipboardRecipe {
        ClipboardRecipe(contents: value) {
            self.writes += 1
            self.contents = self.failWrite ? .init(types: value.types, items: []) : value
            return !self.failWrite
        }
    }
}


@MainActor
private func makeNamedFixture() throws -> (board: NSPasteboard, ownedHere: Bool) {
    guard ProcessInfo.processInfo.environment["MD2_SUPERVISED_NAMED_FIXTURE"] == "1" else {
        return (.withUniqueName(), true)
    }
    // The private fixture owner passes a newly generated name over stdin only.
    // Never fall back to another pasteboard if that handoff is absent or invalid.
    let name = try XCTUnwrap(readLine())
    let id = NSPasteboard.Name(name)
    guard !name.isEmpty, name.count < 256, id != .general, id != .find, id != .drag, id != .font, id != .ruler
    else { throw ClipboardFault.preparation }
    let board = NSPasteboard(name: id)
    guard board.name == id, board.types == [], board.pasteboardItems == [] else { throw ClipboardFault.ownership }
    return (board, false)
}
