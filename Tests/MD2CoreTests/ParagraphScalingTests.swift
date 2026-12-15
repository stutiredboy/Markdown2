import AppKit
import MD2Core
import XCTest
@testable import MD2App

final class ParagraphScalingTests: XCTestCase {
    @MainActor
    func testBatchPlanningAndNativeEdit() async throws {
        let benchmarking = ProcessInfo.processInfo.environment["MD2_PARAGRAPH_BENCH"] == "1"
        let sizes = benchmarking ? [1_000, 5_000, 20_000] : [3]
        for count in sizes {
            let text = String(repeating: "- 任务 sample 🙂\r\n", count: count)
            let selection = NSRange(location: 0, length: text.utf16.count)
            for style in [MarkdownEditing.ParagraphStyle.taskList, .orderedList] {
                let action = MarkdownEditing.Action.paragraph(style)
                _ = try XCTUnwrap(MarkdownEditing.edit(text, selection: selection, action: action))
                var plans: [Double] = [], native: [Double] = [], total: [Double] = []
                var expected = ""
                for row in 1...count {
                    expected += (style == .taskList ? "- [ ] " : "\(row). ") + "任务 sample 🙂\r\n"
                }
                let samples = benchmarking ? 3 : 1
                for _ in 1...samples {
                    let planningStarted = ContinuousClock.now
                    let maybeEdit = MarkdownEditing.edit(text, selection: selection, action: action)
                    plans.append(milliseconds(since: planningStarted))
                    let edit = try XCTUnwrap(maybeEdit)
                    let session = MarkdownEditorSession()
                    session.undoManager.groupsByEvent = false
                    let editor = try XCTUnwrap(session.loadTextView(text: text) as? MarkdownSourceTextView)
                    editor.setSelectedRange(selection)
                    session.undoManager.beginUndoGrouping()
                    let nativeStarted = ContinuousClock.now
                    editor.insertText(edit.replacement, replacementRange: edit.range)
                    editor.setSelectedRange(edit.selection)
                    native.append(milliseconds(since: nativeStarted))
                    session.undoManager.endUndoGrouping()
                    XCTAssertEqual(editor.string, expected)
                    session.undoManager.undo()
                    XCTAssertEqual(editor.string, text)
                    XCTAssertFalse(session.undoManager.canUndo)

                    editor.setSelectedRange(selection)
                    session.undoManager.beginUndoGrouping()
                    let commandStarted = ContinuousClock.now
                    let handled = editor.performMarkdownAction(action)
                    session.undoManager.endUndoGrouping()
                    await withCheckedContinuation { continuation in
                        DispatchQueue.main.async { continuation.resume() }
                    }
                    total.append(milliseconds(since: commandStarted))
                    XCTAssertTrue(handled)
                    XCTAssertEqual(editor.string, expected)
                    XCTAssertEqual(editor.selectedRange(), edit.selection)
                    XCTAssertNotNil(Range(editor.selectedRange(), in: editor.string))
                    session.undoManager.undo()
                    XCTAssertEqual(editor.string, text)
                    XCTAssertFalse(session.undoManager.canUndo)
                }
                if benchmarking {
                    print("Paragraph scaling \(count) lines \(text.utf8.count) bytes \(style) planning=\(plans) native=\(native) total=\(total) median=\([plans, native, total].map { $0.sorted()[$0.count / 2] }) ms")
                }
            }
        }
    }

    private func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now).components
        return Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
    }
}
