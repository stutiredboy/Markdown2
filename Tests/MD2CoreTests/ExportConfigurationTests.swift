import AppKit
import Foundation
import Testing
import MD2Core
@testable import MD2App

@MainActor
struct ExportConfigurationTests {
    // MARK: - Persistence

    @Test func exportProfileDefaultsWhenUnset() {
        let defaults = UserDefaults(suiteName: "ExportConfig-default-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults)
        #expect(settings.exportProfile == .default)
    }

    @Test func exportProfilePersistsAcrossInstances() {
        let suiteName = "ExportConfig-persist-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let first = AppSettings(defaults: defaults)
        first.exportProfile = ExportProfile(
            pageSize: .letter,
            orientation: .landscape,
            margins: .custom(top: 10, left: 20, bottom: 30, right: 40),
            showsPageNumbers: true,
            pageNumberAlignment: .right,
            footer: RunningText(center: "{page} / {pageCount}")
        )

        let second = AppSettings(defaults: defaults)
        #expect(second.exportProfile == first.exportProfile)
        #expect(second.exportProfile.pageSize == .letter)
        #expect(second.exportProfile.orientation == .landscape)
        #expect(second.exportProfile.showsPageNumbers)
    }

    // MARK: - Print info matches the profile

    @Test func printInfoMatchesPortraitProfile() {
        let info = DocumentPrinter.makePrintInfo(for: ExportProfile(pageSize: .letter, orientation: .portrait))
        #expect(info.orientation == .portrait)
        #expect(abs(min(info.paperSize.width, info.paperSize.height) - 612) < 1)
        #expect(abs(max(info.paperSize.width, info.paperSize.height) - 792) < 1)
    }

    @Test func printInfoMatchesLandscapeProfile() {
        let info = DocumentPrinter.makePrintInfo(for: ExportProfile(pageSize: .letter, orientation: .landscape))
        #expect(info.orientation == .landscape)
        // Robust to whether AppKit swaps paperSize for orientation: the paper's
        // dimensions are Letter regardless of which is treated as width/height.
        #expect(abs(min(info.paperSize.width, info.paperSize.height) - 612) < 1)
        #expect(abs(max(info.paperSize.width, info.paperSize.height) - 792) < 1)
    }

    // MARK: - The active profile flows into export and print

    @Test func invalidMarginsFailSynchronouslyWithoutTouchingDestination() throws {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        let original = Data("existing PDF".utf8)
        try original.write(to: destination)
        defer { try? FileManager.default.removeItem(at: destination) }
        for margins in [
            PageMargins.custom(top: 0, left: 320, bottom: 0, right: 320),
            .custom(top: 450, left: 0, bottom: 450, right: 0),
            .custom(top: 0, left: 295, bottom: 0, right: 295),
            .custom(top: 380, left: 0, bottom: 380, right: 0),
            .custom(top: .nan, left: 0, bottom: 0, right: 0)
        ] {
            let exporter = PDFExporter(destinationURL: destination, profile: ExportProfile(margins: margins)) {
                Issue.record("Attempted to publish a PDF with invalid margins")
                return false
            }
            var calls = 0
            exporter.export(html: "<p>Body</p>", outline: [], baseURL: nil) { result in
                calls += 1
                guard case let .failure(error) = result,
                      case .invalidMargins = error as? PDFExporter.ExportError else {
                    Issue.record("Expected invalidMargins, got \(result)")
                    return
                }
            }
            #expect(calls == 1)
            exporter.cancel()
            #expect(calls == 1)
            #expect(try Data(contentsOf: destination) == original)
        }
    }

    @Test(arguments: [AppLanguage.english, .zhHans])
    func invalidMarginsBlockExportAndPrintBeforeRendering(language: AppLanguage) async {
        let profile = ExportProfile(margins: .custom(top: 0, left: 320, bottom: 0, right: 320))
        let store = DocumentStore(
            pdfDestinationPicker: { _ in
                Issue.record("The destination picker opened for an invalid profile")
                return nil
            },
            documentPrinterFactory: {
                Issue.record("Printing started for an invalid profile")
                return CapturingPrinter()
            },
            exportProfileProvider: { profile },
            alertTextProvider: { L10n.text($0, language: language) },
            renderWorker: DocumentRenderWorker { Issue.record("Rendered Markdown for an invalid profile") }
        )
        let detail = L10n.text(.alertInvalidMargins, language: language)
        #expect(detail.contains(language == .zhHans ? "设置" : "Settings"))
        await store.exportPDF()
        #expect(store.alert?.detail == detail)
        #expect(!store.isProducingDerivedArtifact)
        store.alert = nil
        await store.print()
        #expect(store.alert?.message == L10n.text(.alertCouldNotPrint, language: language))
        #expect(store.alert?.detail == detail)
        #expect(!store.isProducingDerivedArtifact)
    }

    @Test func exportPDFAppliesProfileFromProvider() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("md2-export-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let destination = dir.appendingPathComponent("out.pdf")

        let profile = ExportProfile(pageSize: .legal, orientation: .landscape, showsPageNumbers: true)
        var capturedProfile: ExportProfile?
        let store = DocumentStore(
            pdfDestinationPicker: { _ in destination },
            pdfExporterFactory: { _, passed in
                capturedProfile = passed
                return CapturingExporter()
            },
            exportProfileProvider: { profile }
        )

        await store.exportPDF()
        #expect(capturedProfile == profile)
    }

    @Test func printAppliesProfileFromProvider() async {
        let profile = ExportProfile(pageSize: .letter, showsPageNumbers: true)
        let printer = CapturingPrinter()
        let store = DocumentStore(
            documentPrinterFactory: { printer },
            exportProfileProvider: { profile }
        )

        await store.print()
        #expect(printer.capturedProfile == profile)
    }
}

@MainActor
private final class CapturingExporter: PDFExporting {
    func cancel() {}
    func export(
        html: String,
        outline: [Heading],
        baseURL: URL?,
        remoteResourcePolicy: RemoteResourcePolicy,
        documentTitle: String,
        remoteImageBlockedLabel: String,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        completion(.success(()))
    }
}

@MainActor
private final class CapturingPrinter: DocumentPrinting {
    func cancel() {}
    private(set) var capturedProfile: ExportProfile?

    func print(
        html: String,
        outline: [Heading],
        baseURL: URL?,
        remoteResourcePolicy: RemoteResourcePolicy,
        profile: ExportProfile,
        documentTitle: String,
        remoteImageBlockedLabel: String,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        capturedProfile = profile
        completion(.success(()))
    }
}
