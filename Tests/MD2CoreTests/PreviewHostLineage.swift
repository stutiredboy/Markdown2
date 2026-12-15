import Darwin
import Foundation

struct PreviewProcessStamp: Codable, Hashable {
    let pid: pid_t
    let uid: uid_t
    let seconds: UInt64
    let micros: UInt64
    let executable: String

    var start: Date { Date(timeIntervalSince1970: Double(seconds) + Double(micros) / 1_000_000) }
}

struct PreviewProcessLink: Equatable {
    let stamp: PreviewProcessStamp
    let parent: pid_t
    let group: pid_t
}


struct PreviewProcesses {
    private static func bsd(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid), info.pbi_status != UInt32(SZOMB) else { return nil }
        return info
    }

    static func link(_ pid: pid_t) -> PreviewProcessLink? {
        guard let before = bsd(pid) else { return nil }
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0,
              let path = buffer.withUnsafeBufferPointer({ $0.baseAddress.map { String(cString: $0) } }),
              path.hasPrefix("/"), let after = bsd(pid),
              before.pbi_start_tvsec == after.pbi_start_tvsec,
              before.pbi_start_tvusec == after.pbi_start_tvusec,
              before.pbi_ppid == after.pbi_ppid, before.pbi_uid == after.pbi_uid,
              before.pbi_pgid == after.pbi_pgid else { return nil }
        return PreviewProcessLink(
            stamp: PreviewProcessStamp(pid: pid, uid: after.pbi_uid, seconds: after.pbi_start_tvsec,
                                micros: after.pbi_start_tvusec, executable: PreviewCopyAdmission.canonical(path) ?? ""),
            parent: pid_t(after.pbi_ppid), group: pid_t(after.pbi_pgid)
        )
    }
}

struct PreviewHostLineage {
    let root: PreviewProcessStamp
    let controller: PreviewProcessStamp
    let xctest: String
    let launchers: Set<String>
    var inspect: (pid_t) -> PreviewProcessLink? = PreviewProcesses.link

    func rootIsLive() -> Bool {
        guard let running = inspect(root.pid) else { return false }
        return running.stamp == root && running.parent == controller.pid && running.group == root.pid
            && inspect(controller.pid)?.stamp == controller
    }

    // Validate a live path twice. PID, UID, start time, executable, parent
    // and group must still be the same at the end of the walk.
    func lineage(_ pid: pid_t, requireXCTest: Bool) -> [PreviewProcessLink]? {
        guard pid != root.pid, let leaf = inspect(pid),
              requireXCTest ? leaf.stamp.executable == xctest : launchers.contains(leaf.stamp.executable)
        else { return nil }
        var chain = [leaf]
        var item = leaf
        while item.parent != root.pid {
            guard chain.count < 16, item.parent > 1,
                  let parent = inspect(item.parent),
                  parent.stamp.uid == root.uid,
                  launchers.contains(parent.stamp.executable),
                  parent.stamp.start <= item.stamp.start,
                  !chain.contains(where: { $0.stamp.pid == parent.stamp.pid }) else { return nil }
            chain.append(parent)
            item = parent
        }
        guard item.stamp.start >= root.start, leaf.stamp.uid == root.uid, rootIsLive(),
              chain.allSatisfy({ inspect($0.stamp.pid) == $0 }), rootIsLive()
        else { return nil }
        return chain
    }
}
