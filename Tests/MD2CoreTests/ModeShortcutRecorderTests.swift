import AppKit
import Testing
@testable import MD2App

@MainActor
struct ModeShortcutRecorderTests {
    @Test(arguments: [
        "\u{F700}", "\u{F701}", "\u{F702}", "\u{F703}", "\u{F704}", "\u{F70F}", "\u{F728}",
        "\u{E000}", "\u{F8FF}", "\u{F0000}", "\u{0}", "\u{8}", "\u{1F}", "\u{85}",
        "\u{A0}", "\u{200B}", "\u{2028}", "\u{2029}", "\u{0301}", "\u{0378}", "a\u{200D}", "a\u{FE0F}"
    ])
    func rejectsFunctionKeysAndNonprintingCharacters(_ key: String) throws {
        let event = try keyDown(key, flags: .command)
        #expect(ModeKeyboardShortcut(event: event) == nil)
        #expect(ModeShortcutValidator.validate(.command(key), for: .write, in: .default) == .malformed)
    }

    @Test func preservesPrintableKeysAndNamedKeyMappings() throws {
        let printable = (0x21...0x7E).map { String(Unicode.Scalar($0)!) }
        for key in printable + ["中", "é", "e\u{301}", "🙂"] {
            let event = try keyDown(key, flags: .command)
            #expect(ModeKeyboardShortcut(event: event)?.key == key.lowercased())
        }
        for (key, name) in [(" ", "space"), ("\t", "tab"), ("\u{1B}", "escape"),
                            ("\r", "return"), ("\n", "return"), ("\u{7F}", "delete")] {
            let event = try keyDown(key, flags: .command)
            #expect(ModeKeyboardShortcut(event: event) == .command(name))
            #expect(ModeKeyboardShortcut.command(name).isWellFormed)
        }
    }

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

    @Test func removingTheViewStopsCaptureAndAllowsRecordingInAnotherWindow() {
        let (window, view) = makeWindow()
        let (other, _) = makeWindow()
        defer { window.close(); other.close() }
        var cancellations = 0
        view.onCancel = { cancellations += 1 }
        view.onShortcut = { _ in Issue.record("Detaching must not submit a shortcut") }
        view.setActive(true)
        #expect(view.isActive)
        #expect(view.hasClickMonitor)
        view.removeFromSuperview()
        #expect(!view.isActive)
        #expect(!view.hasClickMonitor)
        #expect(window.firstResponder !== view)
        #expect(cancellations == 1)

        other.contentView?.addSubview(view)
        view.setActive(true)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        #expect(view.isActive)
        view.removeFromSuperview()
        #expect(cancellations == 2)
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
        try keyDown("\u{1B}", flags: flags, keyCode: 53)
    }

    private func keyDown(_ key: String, flags: NSEvent.ModifierFlags, keyCode: UInt16 = 0) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                      timestamp: 0, windowNumber: 0, context: nil, characters: key,
                                      charactersIgnoringModifiers: key, isARepeat: false, keyCode: keyCode))
    }
}

private final class CaptureWindow: NSWindow {
    var captureRequests = 0

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if responder is ShortcutCaptureNSView { captureRequests += 1 }
        return super.makeFirstResponder(responder)
    }
}
