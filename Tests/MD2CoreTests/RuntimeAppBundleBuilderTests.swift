import Foundation
import Testing
@testable import MD2App

struct RuntimeAppBundleBuilderTests {
    @Test func relaunchArgumentsConvertRelativeDocumentPathsToAbsolute() {
        let arguments = DirectLaunchBootstrap.normalizedRelaunchArguments(
            ["--ignored-flag", "Examples/Sample.md"],
            currentDirectoryPath: "/tmp/Markdown2"
        )

        #expect(arguments == ["--ignored-flag", "/tmp/Markdown2/Examples/Sample.md"])
    }

    @Test func relaunchArgumentsPreserveAbsoluteDocumentPaths() {
        let arguments = DirectLaunchBootstrap.normalizedRelaunchArguments(
            ["/Users/example/Notes.md"],
            currentDirectoryPath: "/tmp/Markdown2"
        )

        #expect(arguments == ["/Users/example/Notes.md"])
    }

    @Test func relaunchArgumentsKeepPreferenceValuesAndNormalizeAllDocumentPaths() {
        let arguments = ["-psn_0_123", "-MD2.PreferTabsForDocuments", "NO", "First.md", "--", "-Second.md"]
        let normalized = DirectLaunchBootstrap.normalizedRelaunchArguments(
            arguments, currentDirectoryPath: "/tmp/Markdown2"
        )

        #expect(DirectLaunchBootstrap.documentArgumentIndices(arguments) == [3, 5])
        #expect(normalized == ["-psn_0_123", "-MD2.PreferTabsForDocuments", "NO",
                               "/tmp/Markdown2/First.md", "--", "/tmp/Markdown2/-Second.md"])
    }

    @Test func buildCopiesCompanionResourceBundles() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("RuntimeAppBundleBuilderTests-\(UUID().uuidString)", isDirectory: true)
        let productDirectory = root.appendingPathComponent("Products", isDirectory: true)
        let executableURL = productDirectory.appendingPathComponent("Markdown2")
        let bundleURL = productDirectory.appendingPathComponent("MD2_MD2Core.bundle", isDirectory: true)
        let bundleMarkerURL = bundleURL.appendingPathComponent("marker.txt")
        let appURL = root.appendingPathComponent("Markdown2.app", isDirectory: true)
        defer { try? fileManager.removeItem(at: root) }

        try fileManager.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        try "binary".write(to: executableURL, atomically: true, encoding: .utf8)
        try "resource".write(to: bundleMarkerURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)

        try RuntimeAppBundleBuilder().build(bundleURL: appURL, executableURL: executableURL)

        let copiedMarkerURL = appURL
            .appendingPathComponent("Contents/Resources/MD2_MD2Core.bundle", isDirectory: true)
            .appendingPathComponent("marker.txt")
        #expect(fileManager.fileExists(atPath: copiedMarkerURL.path))
    }

    /// The generated plist applies when SwiftPM's executable is run directly.
    @Test func buildDeclaresMacOS26MinimumSystemVersion() throws {
        let (appURL, root) = try makeAppBundle()
        defer { try? FileManager.default.removeItem(at: root) }

        let plist = try readInfoPlist(at: appURL)
        #expect(plist["LSMinimumSystemVersion"] as? String == "26.0")
    }

    @Test func generatedBundleHasMacOS26MachOAndPlist() throws {
        let fileManager = FileManager.default
        let testBundle = Bundle(for: RuntimeAppBundleTestLocation.self).bundleURL
        try #require(testBundle.pathExtension == "xctest")
        let executableURL = testBundle.deletingLastPathComponent()
            .appendingPathComponent("Markdown2")
        try #require(fileManager.isExecutableFile(atPath: executableURL.path))

        let temporary = ProcessInfo.processInfo.environment["TMPDIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? fileManager.temporaryDirectory
        let root = temporary
            .appendingPathComponent("RuntimeAppBundleFloor-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: root) }
        let app = root.appendingPathComponent("Markdown2.app", isDirectory: true)
        try RuntimeAppBundleBuilder().build(bundleURL: app, executableURL: executableURL)
        let plist = try readInfoPlist(at: app)
        #expect(plist["CFBundleIdentifier"] as? String == "dev.codex.md2.debug")

        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let verifier = repository.appendingPathComponent("Scripts/verify_macos_bundle.py")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", verifier.path, "--app", app.path]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationReason == .exit && process.terminationStatus == 0)

        // The runtime wrapper has no bundle seal. Verify the standalone
        // signature and prove the wrapper retains the same executable bytes.
        let bundledExecutable = app.appendingPathComponent("Contents/MacOS/Markdown2")
        #expect(fileManager.contentsEqual(atPath: executableURL.path, andPath: bundledExecutable.path))
        let signature = Process()
        signature.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signature.arguments = ["--verify", "--strict", executableURL.path]
        try signature.run()
        signature.waitUntilExit()
        #expect(signature.terminationReason == .exit && signature.terminationStatus == 0)
    }

    @Test func buildKeepsDefaultBundleIdentifier() throws {
        let (appURL, root) = try makeAppBundle()
        defer { try? FileManager.default.removeItem(at: root) }

        let plist = try readInfoPlist(at: appURL)
        #expect(plist["CFBundleIdentifier"] as? String == "dev.codex.md2.debug")
    }

    @Test func buildDeclaresOnlyMarkdownDocumentTypes() throws {
        let (appURL, root) = try makeAppBundle()
        defer { try? FileManager.default.removeItem(at: root) }

        let plist = try readInfoPlist(at: appURL)
        let types = try #require(plist["CFBundleDocumentTypes"] as? [[String: Any]])
        #expect(types.count == 1)
        let markdown = try #require(types.first)
        let extensions = ["md", "markdown", "mdown", "mkd"]
        #expect(markdown["CFBundleTypeExtensions"] as? [String] == extensions)
        #expect(markdown["LSItemContentTypes"] as? [String] == ["net.daringfireball.markdown", "public.markdown"])
        #expect(markdown["LSHandlerRank"] as? String == "None")

        let imported = try #require(plist["UTImportedTypeDeclarations"] as? [[String: Any]])
        #expect(imported.count == 1)
        let declaration = try #require(imported.first)
        #expect(declaration["UTTypeIdentifier"] as? String == "net.daringfireball.markdown")
        let tags = try #require(declaration["UTTypeTagSpecification"] as? [String: Any])
        #expect(tags["public.filename-extension"] as? [String] == extensions)
    }

    /// The GUI guard launches a real app under a test-only identity so it never
    /// touches the developer's own preferences domain; this is the seam it uses.
    @Test func buildUsesSuppliedBundleIdentifier() throws {
        let (appURL, root) = try makeAppBundle(bundleIdentifier: "dev.codex.md2.gui-guard")
        defer { try? FileManager.default.removeItem(at: root) }

        let plist = try readInfoPlist(at: appURL)
        #expect(plist["CFBundleIdentifier"] as? String == "dev.codex.md2.gui-guard")
    }

    private func makeAppBundle(
        bundleIdentifier: String = "dev.codex.md2.debug"
    ) throws -> (appURL: URL, root: URL) {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("RuntimeAppBundleBuilderTests-\(UUID().uuidString)", isDirectory: true)
        let productDirectory = root.appendingPathComponent("Products", isDirectory: true)
        let executableURL = productDirectory.appendingPathComponent("Markdown2")
        let appURL = root.appendingPathComponent("Markdown2.app", isDirectory: true)

        try fileManager.createDirectory(at: productDirectory, withIntermediateDirectories: true)
        try "binary".write(to: executableURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)

        try RuntimeAppBundleBuilder(bundleIdentifier: bundleIdentifier)
            .build(bundleURL: appURL, executableURL: executableURL)

        return (appURL, root)
    }

    private func readInfoPlist(at appURL: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: appURL.appendingPathComponent("Contents/Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try #require(plist as? [String: Any])
    }
}

private final class RuntimeAppBundleTestLocation: NSObject {}
