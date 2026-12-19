import AppKit
import Testing
@testable import MD2App

@MainActor
struct ModeShortcutRecorderTests {
    @Test func sameButtonCancelsAndAnotherButtonSwitchesModes() {
        var recorder = ModeShortcutRecorder.invalid(.malformed)
        recorder.toggle(.write)
        #expect(recorder == .recording(.write))
        recorder.toggle(.read)
        #expect(recorder == .recording(.read))
        recorder.toggle(.read)
        #expect(recorder == .cancelled)
        #expect(!recorder.isError)
    }

    @Test func escapeCancelsWithoutSubmittingOrKeepingAnEarlierError() throws {
        let (window, view) = makeWindow()
        defer { window.close() }
        var recorder = ModeShortcutRecorder.invalid(.appCommand(.formatBold))
        var cancellations = 0
        view.onShortcut = { _ in Issue.record("Escape must not reach validation") }
        view.onCancel = {
            cancellations += 1
            recorder.cancel()
        }

        recorder.toggle(.write)
        view.setActive(true)
        view.keyDown(with: try escape())
        #expect(recorder == .cancelled)
        #expect(!view.isActive)
        #expect(window.firstResponder !== view)

        recorder.toggle(.read)
        view.setActive(true)
        let withCapsLock = try escape(flags: [.capsLock, .function])
        #expect(view.performKeyEquivalent(with: withCapsLock))
        #expect(recorder == .cancelled)
        #expect(cancellations == 2)
    }

    @Test func modifiedEscapeStillGoesThroughValidationExactlyOnce() throws {
        let (window, view) = makeWindow()
        defer { window.close() }
        var submitted: [ModeKeyboardShortcut] = []
        view.onShortcut = { submitted.append($0) }
        view.onCancel = { Issue.record("A completed capture must not also cancel") }
        view.setActive(true)
        let event = try escape(flags: [.command, .option])
        #expect(view.performKeyEquivalent(with: event))
        #expect(!view.performKeyEquivalent(with: event))
        try #require(submitted == [.init(key: "escape", modifiers: [.command, .option])])
        #expect(ModeShortcutValidator.validate(submitted[0], for: .read, in: .default) == .systemReserved(.systemForceQuit))
    }

    @Test func losingFirstResponderCancelsAndRedrawsLeaveTextInputAlone() throws {
        let (window, view) = makeWindow()
        defer { window.close() }
        let input = NSTextView(frame: NSRect(x: 0, y: 0, width: 180, height: 24))
        window.contentView?.addSubview(input)
        var cancellations = 0
        view.onCancel = { cancellations += 1 }
        view.onShortcut = { _ in Issue.record("An inactive recorder must ignore events") }

        #expect(!view.acceptsFirstResponder)
        view.setActive(true)
        #expect(window.firstResponder === view)
        view.setActive(true)
        #expect(window.captureRequests == 1)

        #expect(window.makeFirstResponder(input))
        #expect(cancellations == 1)
        #expect(!view.isActive)
        view.setActive(false)
        view.setActive(false)
        #expect(window.firstResponder === input)
        #expect(window.captureRequests == 1)
        #expect(!view.performKeyEquivalent(with: try escape()))
        #expect(cancellations == 1)
    }

    @Test func onlyTheRecordingWindowResigningKeyCancels() {
        let (window, view) = makeWindow()
        let (other, _) = makeWindow()
        defer { window.close(); other.close() }
        var cancellations = 0
        view.onCancel = { cancellations += 1 }
        view.setActive(true)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: other)
        #expect(view.isActive)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        #expect(!view.isActive)
        #expect(window.firstResponder !== view)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        #expect(cancellations == 1)
    }

    private func makeWindow() -> (CaptureWindow, ShortcutCaptureNSView) {
        _ = NSApplication.shared
        let window = CaptureWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 140),
                                   styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = ShortcutCaptureNSView()
        window.contentView?.addSubview(view)
        return (window, view)
    }

    private func escape(flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                      timestamp: 0, windowNumber: 0, context: nil, characters: "\u{1B}",
                                      charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
    }
}

private final class CaptureWindow: NSWindow {
    var captureRequests = 0

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if responder is ShortcutCaptureNSView { captureRequests += 1 }
        return super.makeFirstResponder(responder)
    }
}
