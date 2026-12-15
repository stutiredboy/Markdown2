import AppKit
import Darwin

/// Independently verifies the sealed launcher lineage, watcher and input target.
@MainActor
struct PreviewHostGate {
    private struct Plan: Decodable {
        let phase: String
        let source: String
        let bundle: String
        let anchor: PreviewProcessStamp
        let root: PreviewProcessStamp
        let controller: PreviewProcessStamp
        let watcher: PreviewProcessStamp
        let xctest: String
        let launchers: Set<String>
    }

    let root: URL
    private let plan: Plan
    private let lineage: PreviewHostLineage

    static func open(_ admission: PreviewCopyAdmission, source: String) throws -> Self? {
        guard let root = admission.root, let pin = admission.pin else { return nil }
        let seal = root.appendingPathComponent("w/activation.json")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: seal.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600,
              PreviewCopyAdmission.canonical(seal.path) == seal.path,
              let bytes = try? Data(contentsOf: seal),
              let plan = try? JSONDecoder().decode(Plan.self, from: bytes),
              plan.phase == pin.phase, plan.source == PreviewCopyAdmission.canonical(source),
              plan.bundle == pin.bundle, plan.anchor.uid == getuid(),
              plan.watcher.executable == root.appendingPathComponent("tools/desk-state").path,
              plan.root.uid == getuid(), plan.controller.uid == getuid(),
              plan.launchers.contains(plan.xctest),
              PreviewCopyAdmission.canonical(plan.xctest) == plan.xctest
        else { throw ClipboardFault.preparation }
        let gate = Self(root: root, plan: plan, lineage: PreviewHostLineage(
            root: plan.root, controller: plan.controller, xctest: plan.xctest, launchers: plan.launchers))
        try gate.check()
        return gate
    }

    func check() throws {
        let stop = root.appendingPathComponent("private/stop")
        var info = stat()
        guard lstat(stop.path, &info) == -1, errno == ENOENT,
              let watcher = PreviewProcesses.link(plan.watcher.pid), watcher.stamp == plan.watcher,
              watcher.parent == plan.controller.pid, watcher.group == watcher.stamp.pid,
              watcher.stamp.start >= plan.controller.start,
              lineage.lineage(getpid(), requireXCTest: true)?.first?.stamp.pid == getpid()
        else { throw ClipboardFault.stopped }
    }

    func authorizeWindow() throws { try verifyFront(allowAnchor: true) }

    func requireForeground() throws { try verifyFront(allowAnchor: false) }

    private func verifyFront(allowAnchor: Bool) throws {
        try check()
        guard let front = NSWorkspace.shared.frontmostApplication,
              let stamp = PreviewProcesses.link(front.processIdentifier)?.stamp,
              stamp == lineage.lineage(getpid(), requireXCTest: true)?.first?.stamp || (allowAnchor && stamp == plan.anchor)
        else { throw ClipboardFault.context }
        try check()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == stamp.pid,
              PreviewProcesses.link(stamp.pid)?.stamp == stamp else { throw ClipboardFault.context }
    }
}

extension PreviewCopyAdmission {
    @MainActor func requireGate(_ gate: PreviewHostGate?) throws {
        guard root == gate?.root else { throw ClipboardFault.preparation }
        try gate?.check()
    }
}
