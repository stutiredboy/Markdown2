import AppKit
import SwiftUI
import XCTest
@testable import MD2App

/// Focused real native paste coverage. This suite owns windows and the general
/// pasteboard, so run only with the coordinator's exclusive GUI lease.
final class PortableAttachmentGUITests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
                          "Set MD2_RUN_GUI_TESTS=1 to run portable attachment GUI tests.")
    }

    @MainActor
    func testNativeFilePasteUsesCopyDefaultAndExplicitLinkWithUndo() throws {
        try NativeTestClipboard.run(#function) { scope, live in
            for handling in [ImageFileHandling.copy, .link] {
                let harness = try AttachmentWindow(handling: handling)
                defer { harness.close() }
                try scope.replace(with: ClipboardRecipe.appKit(live, allowing: NativeTestClipboard.fileTypes) {
                    NativeTestClipboard.writeFileURL(harness.imageURL, to: $0)
                })
                let editor = try XCTUnwrap(harness.store.editorSession.textView as? MarkdownSourceTextView)
                XCTAssertTrue(harness.window.makeFirstResponder(editor))
                editor.setSelectedRange(NSRange(location: 4, length: 0))
                let inserted = try scope.consume {
                    editor.paste(nil)
                    try harness.waitUntil { harness.store.text != "text" && !harness.store.isWorkingOnAttachments }
                    return harness.store.text
                } verify: { inserted in
                    let hasImage = inserted.hasPrefix("text![")
                    let assets = harness.documentDirectory.appendingPathComponent("assets")
                    XCTAssertTrue(hasImage)
                    if handling == .copy {
                        let usesAssets = inserted.contains("(assets/")
                        XCTAssertTrue(usesAssets)
                        let count = try FileManager.default.contentsOfDirectory(atPath: assets.path).count
                        XCTAssertEqual(count, 1)
                        return hasImage && usesAssets && count == 1
                    }
                    let linksToImage = inserted.contains(ImageAttachmentManager.markdownLinkPath(harness.imageURL.path))
                    let hasAssets = FileManager.default.fileExists(atPath: assets.path)
                    XCTAssertTrue(linksToImage)
                    XCTAssertFalse(hasAssets)
                    return hasImage && linksToImage && !hasAssets
                }
                harness.store.undoManager.undo()
                try harness.waitUntil { harness.store.text == "text" }
                harness.store.undoManager.redo()
                try harness.waitUntil { harness.store.text == inserted }
            }
        }
    }

    @MainActor
    func testNativeBitmapPasteAndCollectionUseRetainedEditorUndo() throws {
        try NativeTestClipboard.run(#function) { scope, live in
            let harness = try AttachmentWindow(handling: .link)
            defer { harness.close() }
            let bytes = try Data(contentsOf: harness.imageURL)
            try scope.replace(with: ClipboardRecipe.appKit(live, allowing: NativeTestClipboard.pngTypes) {
                $0.setData(bytes, forType: .png)
            })
            let editor = try XCTUnwrap(harness.store.editorSession.textView as? MarkdownSourceTextView)
            editor.setSelectedRange(NSRange(location: 4, length: 0))
            try scope.consume {
                editor.paste(nil)
                try harness.waitUntil { harness.store.text.contains("(assets/") && !harness.store.isWorkingOnAttachments }
            } verify: { _ in
                let assets = harness.documentDirectory.appendingPathComponent("assets")
                let count = try FileManager.default.contentsOfDirectory(atPath: assets.path).count
                XCTAssertEqual(count, 1)
                return count == 1
            }
            harness.store.undoManager.undo()
            try harness.waitUntil { harness.store.text == "text" }
            editor.setSelectedRange(NSRange(location: 4, length: 0))
            let original = "text\n" + ImageAttachmentManager.directImageReference(forFile: harness.imageURL)
            editor.insertText("\n" + ImageAttachmentManager.directImageReference(forFile: harness.imageURL), replacementRange: NSRange(location: 4, length: 0))
            try harness.waitUntil { harness.store.text == original }
            Task { await harness.store.collectLocalImages(folder: "assets") }
            try harness.waitUntil { harness.store.alert != nil && !harness.store.isWorkingOnAttachments }
            XCTAssertTrue(harness.store.text.contains("(assets/"))
            harness.store.alert = nil
            harness.store.undoManager.undo()
            try harness.waitUntil { harness.store.text == original }
        }
    }

}

@MainActor
private final class AttachmentWindow: NSObject, NSWindowDelegate {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("md2-attach-gui-\(UUID())")
    let suite = "md2-attach-gui-\(UUID())"
    let store = DocumentStore()
    let window: NSWindow
    var documentDirectory: URL { root.appendingPathComponent("document") }
    var imageURL: URL { root.appendingPathComponent("source.png") }

    init(handling: ImageFileHandling) throws {
        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 650),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        try FileManager.default.createDirectory(at: documentDirectory, withIntermediateDirectories: true)
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: imageURL)
        let document = documentDirectory.appendingPathComponent("notes.md")
        try "text".write(to: document, atomically: true, encoding: .utf8)
        store.open(document)
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.defaultMode = .write
        settings.showsOutlineByDefault = false
        settings.imageFileHandling = handling
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.delegate = self
        let hosting = NSHostingView(rootView: ContentView(document: store, settings: settings, onOpen: {}))
        hosting.frame = NSRect(x: 0, y: 0, width: 900, height: 650)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        try waitUntil {
            guard let editor = self.store.editorSession.textView else { return false }
            return editor.window === self.window && editor.bounds.width > 0 && editor.string == "text"
        }
        XCTAssertTrue(window.makeFirstResponder(store.editorSession.textView))
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { store.undoManager }

    func waitUntil(_ predicate: () -> Bool, timeout: TimeInterval = 5) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline {
            autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        }
        guard predicate() else { throw NSError(domain: "AttachmentWindow.readiness", code: 1) }
    }

    func close() {
        _ = store.closeDocument(discardRecovery: true)
        window.orderOut(nil)
        window.contentView = nil
        window.delegate = nil
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}
