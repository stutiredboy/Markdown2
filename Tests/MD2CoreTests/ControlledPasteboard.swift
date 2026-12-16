import AppKit
import XCTest

struct ClipboardContents: Equatable {
    struct Representation: Equatable {
        let type: NSPasteboard.PasteboardType
        let bytes: Data
    }

    let types: [NSPasteboard.PasteboardType]
    let items: [[Representation]]

    static let empty = Self(types: [], items: [])
    var knownTypes: Set<NSPasteboard.PasteboardType> {
        Set(types + items.flatMap { $0.map(\.type) })
    }
}

struct ClipboardSample: Equatable {
    let generation: Int
    let contents: ClipboardContents
}

enum ClipboardFault: String, Error {
    case stopped, reentry, expired, unreadable, unapproved, changedDuringRead
    case ownership, preparation, clear, write, context, dispatch, incomplete, consumer, cleanup, witness
    case typeOrder, typeSet, itemOrder, itemStructure, representationOrder, representationSet, representationBytes, mixed
}

func clipboardDifference(_ expected: ClipboardSample, _ observed: ClipboardSample) -> ClipboardFault? {
    guard expected != observed else { return nil }
    var causes: Set<ClipboardFault> = []
    if expected.generation != observed.generation { causes.insert(.ownership) }
    let before = expected.contents
    let after = observed.contents
    if before.types != after.types { causes.insert(Set(before.types) == Set(after.types) ? .typeOrder : .typeSet) }
    if before.items.count != after.items.count {
        causes.insert(.itemStructure)
    } else if before.items != after.items {
        var unmatched = after.items
        let reordered = before.items.allSatisfy { row in
            guard let index = unmatched.firstIndex(of: row) else { return false }
            unmatched.remove(at: index)
            return true
        }
        if reordered { causes.insert(.itemOrder) }
        else {
            for (left, right) in zip(before.items, after.items) where left != right {
                let leftTypes = left.map(\.type)
                let rightTypes = right.map(\.type)
                if leftTypes == rightTypes { causes.insert(.representationBytes) }
                else if Set(leftTypes) != Set(rightTypes) || leftTypes.count != rightTypes.count {
                    causes.insert(.representationSet)
                } else if left.allSatisfy(right.contains) { causes.insert(.representationOrder) }
                else { causes.formUnion([.representationOrder, .representationBytes]) }
            }
        }
    }
    return causes.count == 1 ? causes.first : .mixed
}

@MainActor
protocol ClipboardBoard {
    var generation: Int { get }
    func capture(allowing: Set<NSPasteboard.PasteboardType>) throws -> ClipboardSample
    func clear() -> Int
    func readString() -> String?
    func capturePreview(_ policy: PreviewCopyRepresentations, reference: ClipboardSample?,
                        check: () throws -> Void) throws -> ClipboardSample
    func captureHostedPreview(_ policy: PreviewCopyRepresentations, reference: ClipboardSample?,
                              expectedGeneration: Int, check: () throws -> Void) throws -> ClipboardSample
}

extension ClipboardBoard {
    func capturePreview(_ policy: PreviewCopyRepresentations, reference: ClipboardSample?,
                        check: () throws -> Void) throws -> ClipboardSample {
        throw ClipboardFault.preparation
    }

    func captureHostedPreview(_ policy: PreviewCopyRepresentations, reference: ClipboardSample?,
                              expectedGeneration: Int, check: () throws -> Void) throws -> ClipboardSample {
        throw ClipboardFault.preparation
    }
}

@MainActor
struct AppKitClipboardBoard: ClipboardBoard {
    let board: NSPasteboard
    var generation: Int { board.changeCount }
    func clear() -> Int { board.clearContents() }
    func readString() -> String? { board.string(forType: .string) }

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
        try policy.capture(reference: reference, generation: { generation }, metadata: {
            () -> ([NSPasteboard.PasteboardType], [NSPasteboardItem])? in
            guard let types = board.types, let items = board.pasteboardItems else { return nil }
            return (types, items)
        }, types: { $0.types }, data: { $0.data(forType: $1) }, check: check,
                           expectedGeneration: expectedGeneration, diagnose: policy.hosted == nil,
                           hostedReject: policy.hostedRejection)
    }

    // The caller supplies the types of a known, eagerly materialized fixture.
    // AppKit provides no query that proves an arbitrary item has no provider.
    func capture(allowing allowed: Set<NSPasteboard.PasteboardType>) throws -> ClipboardSample {
        let before = generation
        guard let types = board.types, let items = board.pasteboardItems else { throw ClipboardFault.unreadable }
        guard types.allSatisfy(allowed.contains) else {
            print("MD2_CLIPBOARD_METADATA rejected=board topCount=\(types.count) rowCount=\(items.count)")
            throw ClipboardFault.unapproved
        }
        guard types.isEmpty == items.isEmpty else { throw ClipboardFault.incomplete }
        let rows = try items.map { item in
            let rowTypes = item.types
            guard !rowTypes.isEmpty else { throw ClipboardFault.incomplete }
            guard rowTypes.allSatisfy(allowed.contains) else {
                print("MD2_CLIPBOARD_METADATA rejected=row rowTypeCount=\(rowTypes.count) rowCount=\(items.count)")
                throw ClipboardFault.unapproved
            }
            return try rowTypes.map { type in
                guard generation == before else { throw ClipboardFault.changedDuringRead }
                guard let data = item.data(forType: type) else { throw ClipboardFault.unreadable }
                return ClipboardContents.Representation(type: type, bytes: data.withUnsafeBytes { Data($0) })
            }
        }
        guard generation == before else { throw ClipboardFault.changedDuringRead }
        return ClipboardSample(generation: before, contents: ClipboardContents(types: types, items: rows))
    }
}

@MainActor
struct ClipboardRecipe {
    let contents: ClipboardContents
    let write: () -> Bool

    static func appKit(_ live: AppKitClipboardBoard, allowing types: Set<NSPasteboard.PasteboardType>,
                       write: @escaping (NSPasteboard) -> Bool) throws -> Self {
        let named = NSPasteboard.withUniqueName()
        defer { named.releaseGlobally() }
        let scratch = AppKitClipboardBoard(board: named)
        let cleared = scratch.clear()
        guard try scratch.capture(allowing: []).contents == .empty, scratch.generation == cleared,
              write(named) else { throw ClipboardFault.preparation }
        let observed = try scratch.capture(allowing: types)
        guard observed.generation == cleared, observed.contents != .empty else { throw ClipboardFault.preparation }
        return Self(contents: observed.contents, write: { write(live.board) })
    }

    static let empty = Self(contents: .empty, write: { true })
}

@MainActor
final class ControlledPasteboard {
    enum Stage: String {
        case entry, writeBefore, cleared, writeAfter, dispatchBefore, dispatchAfter, firstResult
        case observation, consumeBefore, consumeAfter, restoreBefore, restoreCleared, restoreAfter, teardown
    }

    struct PreviewTiming {
        let arm: () throws -> Bool
        let awaitSignal: () throws -> Bool
        let valid: () throws -> Bool
    }

    private enum State { case untouched, pending, written, awaitingPreviewSignal, dispatched, observed, consumed, restored }
    private struct HostedCompletion {
        let operation: Int
        let clear: Int
        let generation: Int
    }

    private var previewTiming: PreviewTiming?
    private var previewClearGeneration: Int?
    private var hostedDispatchAccepted = false
    private var hostedCompletion: HostedCompletion?
    private let board: any ClipboardBoard
    private let initial: ClipboardRecipe
    private let clock: () -> UInt64
    private let checkWitness: () throws -> Void
    private let trace: (Stage, ClipboardFault?) -> Void
    private var state = State.untouched
    private var owned: ClipboardSample
    private var deadline: UInt64?
    private var preview: PreviewCopyRepresentations?
    private(set) var firstFault: ClipboardFault?
    private(set) var cleanupFault: ClipboardFault?
    private(set) var stage = Stage.entry
    private(set) var operation = 0
    var sample: ClipboardSample { owned }
    var didRestore: Bool { state == .restored }

    init(board: any ClipboardBoard, initial: ClipboardRecipe, previous: ClipboardSample? = nil,
         clock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         checkWitness: @escaping () throws -> Void = {},
         trace: @escaping (Stage, ClipboardFault?) -> Void = { _, _ in }) throws {
        self.board = board
        self.initial = initial
        self.clock = clock
        self.checkWitness = checkWitness
        self.trace = trace
        do { owned = try board.capture(allowing: initial.contents.knownTypes) }
        catch {
            trace(.entry, error as? ClipboardFault ?? .consumer)
            throw error
        }
        guard owned.contents == initial.contents, previous == nil || previous == owned else {
            trace(.entry, .ownership)
            throw ClipboardFault.ownership
        }
        trace(.entry, nil)
    }

    private func at<T>(_ stage: Stage, _ work: () throws -> T) throws -> T {
        self.stage = stage
        do {
            try check()
            let value = try work()
            try check()
            trace(stage, nil)
            return value
        } catch {
            let fault = error as? ClipboardFault ?? .consumer
            if firstFault == nil { firstFault = fault }
            trace(stage, fault)
            throw error
        }
    }

    private func check() throws {
        guard firstFault == nil else { throw ClipboardFault.stopped }
        if let deadline, clock() >= deadline { throw ClipboardFault.expired }
        try checkWitness()
    }

    func setPreviewPolicy(_ policy: PreviewCopyRepresentations) {
        precondition(state == .untouched && preview == nil)
        preview = policy
    }

    private func verify(_ expected: ClipboardSample) throws {
        let found: ClipboardSample
        if let preview, state == .written || state == .observed || state == .consumed {
            found = try capturePreview(preview, reference: expected)
        } else {
            found = try board.capture(allowing: expected.contents.knownTypes)
        }
        if let difference = clipboardDifference(expected, found) { throw difference }
        try check()
    }

    private func clear(at checkpoint: Stage) throws {
        try at(checkpoint) {
            try verify(owned)
            let before = owned.generation
            if preview?.hosted != nil, board.generation != before { throw ClipboardFault.ownership }
            state = .pending
            let generation = board.clear()
            if preview?.hosted != nil {
                let (next, overflow) = before.addingReportingOverflow(1)
                guard !overflow, generation == next else { throw ClipboardFault.ownership }
            }
            try check()
            let empty = try board.capture(allowing: [])
            guard empty.generation == generation, empty.contents == .empty else { throw ClipboardFault.clear }
            owned = empty
        }
    }

    func replace(with recipe: ClipboardRecipe) throws {
        operation += 1
        try at(.writeBefore) {
            guard state == .untouched || state == .consumed else { throw ClipboardFault.reentry }
            try verify(owned)
        }
        try clear(at: .cleared)
        try at(.writeAfter) {
            try verify(owned)
            guard recipe.write() else { throw ClipboardFault.write }
            try check()
            let found = try board.capture(allowing: recipe.contents.knownTypes)
            guard found.contents == recipe.contents, found.generation == owned.generation else { throw ClipboardFault.write }
            owned = found
            state = .written
        }
    }

    func consume<T>(_ action: () throws -> T) throws -> T {
        try at(.consumeBefore) {
            guard state == .written || state == .observed || state == .consumed else { throw ClipboardFault.reentry }
            try verify(owned)
        }
        return try at(.consumeAfter) {
            let value = try action()
            try check()
            try verify(owned)
            state = .consumed
            return value
        }
    }

    func consume<T>(_ action: () throws -> T, verify: (T) throws -> Bool) throws -> T {
        try consume {
            let result = try action()
            guard try verify(result) else { throw ClipboardFault.consumer }
            return result
        }
    }

    // These four operations are driven by the original single native Copy.
    // The clock begins before clear and is never restarted by async work.
    func beginCopy(context: () throws -> Bool, timing: PreviewTiming? = nil) throws {
        operation += 1
        if deadline == nil { deadline = clock() + 5_000_000_000 }
        try at(.writeBefore) {
            guard state == .untouched else { throw ClipboardFault.reentry }
            if preview?.requiresTiming == true {
                guard preview?.dedicatedContent != nil || preview?.hosted != nil else { throw ClipboardFault.preparation }
                guard let timing else { throw ClipboardFault.context }
                previewTiming = timing
            }
            guard try context() else { throw ClipboardFault.context }
            try verify(owned)
        }
        try clear(at: .cleared)
        if preview?.hosted != nil { previewClearGeneration = owned.generation }
    }

    func dispatchCopy(context: () throws -> Bool, send: () -> Bool) throws {
        try at(.dispatchBefore) {
            guard state == .pending else { throw ClipboardFault.reentry }
            guard try context() else { throw ClipboardFault.context }
            if let previewTiming, try !previewTiming.arm() { throw ClipboardFault.context }
            try verify(owned)
            state = previewTiming == nil ? .dispatched : .awaitingPreviewSignal
        }
        try at(.dispatchAfter) {
            if preview?.hosted != nil, board.generation != owned.generation { throw ClipboardFault.ownership }
            guard send() else { throw ClipboardFault.dispatch }
            if let previewTiming {
                let original = operation
                hostedDispatchAccepted = preview?.hosted != nil
                try check()
                guard try previewTiming.awaitSignal() else { throw ClipboardFault.context }
                try check()
                guard state == .awaitingPreviewSignal, operation == original, try context() else {
                    throw ClipboardFault.context
                }
                try check()
                if hostedDispatchAccepted, hostedCompletion?.operation != original { throw ClipboardFault.context }
                hostedDispatchAccepted = false
                state = .dispatched
            }
        }
    }

    // Called only from the verified native completion callback, before the
    // wait returns. The pasteboard count itself does not identify a writer.
    func bindHostedCompletion(operation: Int) throws {
        do {
            try check()
            guard preview?.hosted != nil, stage == .dispatchAfter, state == .awaitingPreviewSignal,
                  hostedDispatchAccepted, operation == self.operation, let clear = previewClearGeneration,
                  owned.generation == clear, owned.contents == .empty else { throw ClipboardFault.context }
            guard hostedCompletion == nil else { throw ClipboardFault.reentry }
            let generation = board.generation
            guard generation > clear else { throw ClipboardFault.ownership }
            hostedCompletion = HostedCompletion(operation: operation, clear: clear, generation: generation)
        } catch {
            if firstFault == nil { firstFault = error as? ClipboardFault ?? .context }
            throw error
        }
    }

    func pollCopy(allowing types: Set<NSPasteboard.PasteboardType>,
                  validate: (ClipboardContents) -> Bool, expected: String) throws -> Bool {
        try at(.firstResult) {
            guard state == .dispatched else { throw ClipboardFault.reentry }
            let next = try board.capture(allowing: types)
            try check()
            if next == owned { return false }
            guard next.contents != .empty, validate(next.contents) else { throw ClipboardFault.incomplete }
            owned = next
            state = .written
            try verify(owned)
            guard board.readString() == expected else { throw ClipboardFault.incomplete }
            try verify(owned)
            return true
        }
    }

    func pollPreviewCopy() throws -> Bool {
        try at(.firstResult) {
            guard state == .dispatched, let preview else { throw ClipboardFault.reentry }
            try requirePreviewTiming()
            let next = try capturePreview(preview, reference: nil)
            if next == owned { return false }
            guard next.contents != .empty else { throw ClipboardFault.ownership }
            owned = next
            state = .written
            try verify(owned)
            let native = try readPreviewString()
            guard native == preview.text else {
                rejectHostedString(native, stage: .nativeFirst)
                throw ClipboardFault.incomplete
            }
            try verify(owned)
            return true
        }
    }

    func observeCopy(context: () throws -> Bool) throws {
        try at(.observation) {
            guard state == .written else { throw ClipboardFault.reentry }
            try requirePreviewTiming()
            guard try context() else { throw ClipboardFault.context }
            try verify(owned)
            state = .observed
        }
    }

    func consumeCopy(expected: String) throws -> Bool {
        try at(.consumeBefore) {
            guard state == .observed else { throw ClipboardFault.reentry }
            try requirePreviewTiming()
        }
        return try consume {
            let native = try readPreviewString()
            guard native == expected else {
                rejectHostedString(native, stage: .nativeConsume)
                throw ClipboardFault.consumer
            }
            try requirePreviewTiming()
            return true
        }
    }

    private func capturePreview(_ policy: PreviewCopyRepresentations, reference: ClipboardSample?) throws -> ClipboardSample {
        guard policy.hosted != nil else { return try board.capturePreview(policy, reference: reference, check: check) }
        guard let hostedCompletion, hostedCompletion.operation == operation,
              hostedCompletion.clear == previewClearGeneration else { throw ClipboardFault.context }
        return try board.captureHostedPreview(policy, reference: reference, expectedGeneration: hostedCompletion.generation,
            check: requirePreviewTiming)
    }

    private func readPreviewString() throws -> String? {
        guard preview?.hosted != nil else { return board.readString() }
        try requirePreviewTiming()
        guard board.generation == owned.generation else { throw ClipboardFault.ownership }
        let result = board.readString()
        try requirePreviewTiming()
        guard board.generation == owned.generation else { throw ClipboardFault.ownership }
        return result
    }

    private func rejectHostedString(_ native: String?, stage: HostedCaptureRejection.Stage) {
        guard let preview, let hosted = preview.hosted else { return }
        preview.hostedRejection?(.init(sample: hosted.plan.sample, stage: stage, field: .text,
                                      reason: native == nil ? .nativeNil : .nativeMismatch))
    }

    private func requirePreviewTiming() throws {
        if let previewTiming {
            guard try previewTiming.valid() else { throw ClipboardFault.context }
            try check()
        }
    }

    func ensureCurrentOperation() throws { try check() }

    func finish() throws {
        if state == .untouched {
            try at(.teardown) { try verify(owned) }
            return
        }
        try at(.restoreBefore) {
            guard state == .consumed else { throw ClipboardFault.cleanup }
            try requirePreviewTiming()
            try verify(owned)
        }
        try clear(at: .restoreCleared)
        try at(.restoreAfter) {
            if initial.contents != .empty {
                try verify(owned)
                guard initial.write() else { throw ClipboardFault.write }
                try check()
            }
            let back = try board.capture(allowing: initial.contents.knownTypes)
            try requirePreviewTiming()
            guard back.generation == owned.generation, back.contents == initial.contents else { throw ClipboardFault.cleanup }
            owned = back
            state = .restored
        }
        deadline = nil
    }

    func verifyTeardown() throws { try at(.teardown) { try verify(owned) } }

    @discardableResult
    func recordFailure() -> Bool {
        let verifiesWithoutMutation = firstFault == nil && state == .untouched
        if firstFault == nil {
            firstFault = .consumer
            if !verifiesWithoutMutation { trace(stage, .consumer) }
        }
        // Cleanup is observation only after a primary error. A state awaiting
        // confirmation is not ours to clear or restore.
        do {
            guard state == .untouched || state == .consumed || state == .restored else { throw ClipboardFault.cleanup }
            let found = try board.capture(allowing: owned.contents.knownTypes)
            if let difference = clipboardDifference(owned, found) { throw difference }
        } catch {
            cleanupFault = error as? ClipboardFault ?? .cleanup
            trace(.teardown, cleanupFault)
        }
        return verifiesWithoutMutation && cleanupFault == nil
    }
}

/// The launcher must establish an exclusive synthetic desktop before invoking
/// a native clipboard test. The ordinary empty-board setup needs no token.
@MainActor
enum NativeTestClipboard {
    private static var last: ClipboardSample?
    private static var active = false
    private static var stopped = false

    static let textTypes: Set<NSPasteboard.PasteboardType> = [.string, .init("NSStringPboardType")]
    static let htmlTypes: Set<NSPasteboard.PasteboardType> = [.html, .init("Apple HTML pasteboard type")]
    static let pngTypes: Set<NSPasteboard.PasteboardType> = [
        .png, .init("Apple PNG pasteboard type"), .tiff, .init("NeXT TIFF v4.0 pasteboard type")
    ]
    // AppKit also advertises aliases for the single eager file URL item.
    static let fileTypes: Set<NSPasteboard.PasteboardType> = [
        .fileURL, .URL, .init("NSFilenamesPboardType"), .init("Apple URL pasteboard type"),
        .init("CorePasteboardFlavorType 0x6675726C"),
        .init("dyn.ah62d4rv4gu8y6y4grf0gn5xbrzw1gydcr7u1e3cytf2gn"),
        .init("dyn.ah62d4rv4gu8yc6durvwwaznwmuuha2pxsvw0e55bsmwca7d3sbwu")
    ]

    static func writeFileURL(_ url: URL, to board: NSPasteboard) -> Bool {
        let value = url as NSURL
        guard value.writableTypes(for: board).allSatisfy({
            !value.writingOptions(forType: $0, pasteboard: board).contains(.promised)
        }) else { return false }
        return board.writeObjects([value])
    }

    static func preparePreview<T>(_ method: String, _ prepare: () throws -> T) throws -> T {
        do {
            try requireAvailable()
            return try prepare()
        } catch {
            if !stopped {
                stopped = true
                print("MD2_CLIPBOARD method=\(method) phase=stop result=\((error as? ClipboardFault)?.rawValue ?? "preparation")")
            }
            throw error
        }
    }

    static func run<T>(_ method: String,
                       preview: ((ClipboardWitnessChannel?) throws -> PreviewCopyRepresentations)? = nil,
                       previewEvent: ((String) -> Void)? = nil,
                       previewCancellation: (() throws -> Void)? = nil,
                       previewRevalidation: (() throws -> Void)? = nil,
                       _ body: (ControlledPasteboard, AppKitClipboardBoard) throws -> T) throws -> T {
        try requireAvailable()
        active = true
        defer { active = false }
        do {
            try previewCancellation?()
            let witness: ClipboardWitnessChannel?
            do {
                witness = try ClipboardWitnessChannel.openIfRequested()
                try witness?.ensureLive()
            }
            catch { throw ClipboardFault.witness }
            return try enterPreview(prepare: { try preview?(witness) }, hasWitness: witness != nil) { previewPolicy in
                try previewCancellation?()
                let initial: ClipboardRecipe
                try previewRevalidation?()
                let live = AppKitClipboardBoard(board: .general)
                // Optional externally generated one-run synthetic string. It is
                // expected, never fetched from the system board to infer origin.
                if previewPolicy?.requiresTiming != true,
                   let seed = ProcessInfo.processInfo.environment["MD2_SYNTHETIC_PASTEBOARD_SEED"], !seed.isEmpty {
                    initial = try ClipboardRecipe.appKit(live, allowing: textTypes) { $0.setString(seed, forType: .string) }
                } else {
                    initial = .empty
                }
                try previewCancellation?()
                let scope = try ControlledPasteboard(board: live, initial: initial, previous: last, checkWitness: {
                    try previewCancellation?()
                    do { try witness?.ensureLive() }
                    catch { throw ClipboardFault.witness }
                }, trace: { stage, fault in
                    print("MD2_CLIPBOARD method=\(method) phase=\(stage.rawValue) result=\(fault?.rawValue ?? "equal")")
                    if let fault { previewEvent?("checkpoint-\(stage.rawValue)-\(fault.rawValue)") }
                })
                do {
                    try previewCancellation?()
                    do { try witness?.request(.acquire) }
                    catch { throw ClipboardFault.witness }
                    try previewCancellation?()
                    if let previewPolicy {
                        scope.setPreviewPolicy(previewPolicy)
                        previewEvent?(previewPolicy.hosted != nil ? "acquiredHosted" :
                            (previewPolicy.isDedicated ? "acquired166" : "ordinary"))
                    }
                    let value = try body(scope, live)
                    try scope.finish()
                    try previewCancellation?()
                    do { try witness?.request(scope.didRestore ? .restored : .untouched) }
                    catch { throw ClipboardFault.witness }
                    try scope.verifyTeardown()
                    try previewCancellation?()
                    do { try witness?.request(.verified) }
                    catch { throw ClipboardFault.witness }
                    last = scope.sample
                    previewEvent?("verified")
                    return value
                } catch {
                    if previewPolicy == nil, witness == nil, scope.recordFailure() {
                        last = scope.sample
                        print("MD2_CLIPBOARD method=\(method) phase=untouchedFailure result=equal")
                        throw UnmodifiedFixtureFailure(original: error)
                    }
                    if let cleanup = scope.cleanupFault { XCTFail("clipboard cleanup: \(cleanup.rawValue)") }
                    throw error
                }
            }
        } catch let safe as UnmodifiedFixtureFailure {
            throw safe.original
        } catch {
            stopped = true
            previewEvent?("stop-\((error as? ClipboardFault)?.rawValue ?? "consumer")")
            print("MD2_CLIPBOARD method=\(method) phase=stop result=\((error as? ClipboardFault)?.rawValue ?? "consumer")")
            throw error
        }
    }

    static func enterPreview<T>(prepare: () throws -> PreviewCopyRepresentations?, hasWitness: Bool,
                                enter: (PreviewCopyRepresentations?) throws -> T) throws -> T {
        let policy = try prepare()
        if let policy, let hosted = policy.hosted {
            guard !hasWitness, policy.dedicatedContent == nil, policy.dedicatedRejection == nil,
                  policy.rtf?.isEmpty == false, !hosted.archives.isEmpty,
                  hosted.plan.evidenceMatches(text: policy.text, href: policy.href, page: policy.page)
            else { throw ClipboardFault.preparation }
        } else if let policy, policy.isDedicated {
            guard hasWitness else { throw ClipboardFault.witness }
            guard let plan = policy.dedicatedContent, policy.dedicatedRejection != nil,
                  plan.evidenceMatches(text: policy.text, href: policy.href, page: policy.page)
            else { throw ClipboardFault.preparation }
        } else if policy?.dedicatedContent != nil || policy?.dedicatedRejection != nil {
            throw ClipboardFault.preparation
        }
        return try enter(policy)
    }

    static func requireAvailable() throws {
        guard !stopped else { throw ClipboardFault.stopped }
        guard !active else { throw ClipboardFault.reentry }
    }

    @discardableResult
    static func verifyLast(_ method: String, authorize: (() throws -> Void)? = nil) -> Bool {
        guard !stopped, let last else { return false }
        do {
            try authorize?()
            guard try AppKitClipboardBoard(board: .general).capture(allowing: last.contents.knownTypes) == last else {
                throw ClipboardFault.ownership
            }
            try authorize?()
            print("MD2_CLIPBOARD method=\(method) phase=hostClose result=equal")
            return true
        } catch {
            stopped = true
            print("MD2_CLIPBOARD method=\(method) phase=hostClose result=\((error as? ClipboardFault)?.rawValue ?? "cleanup")")
            XCTFail("clipboard host-close verification failed")
            return false
        }
    }
}

private struct UnmodifiedFixtureFailure: Error {
    let original: any Error
}
