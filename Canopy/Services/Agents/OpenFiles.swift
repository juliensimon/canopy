import Darwin

/// Which files the programs of one terminal have open. Codex and Vibe keep the
/// file of their current conversation open, and say so nowhere else.
enum OpenFiles {
    /// Asks the system directly, without starting a program.
    /// - Parameter andChildren: also what the group's programs started
    ///   themselves, in whatever group.
    static func paths(inGroup group: pid_t, andChildren: Bool = false) -> [String] {
        // 0 and 1 would mean "everything" or the system itself.
        guard group > 1 else { return [] }
        let members = programs(PROC_PGRP_ONLY, group)
        let children = andChildren ? members.flatMap { programs(PROC_PPID_ONLY, $0) } : []
        return Set(members + children).flatMap(paths(of:))
    }

    private static func programs(_ relation: Int32, _ id: pid_t) -> [pid_t] {
        let wanted = proc_listpids(UInt32(relation), UInt32(id), nil, 0)
        guard wanted > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(wanted) / MemoryLayout<pid_t>.size + 8)
        let got = proc_listpids(UInt32(relation), UInt32(id), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return pids.prefix(max(0, Int(got)) / MemoryLayout<pid_t>.size).filter { $0 > 0 }
    }

    private static func paths(of pid: pid_t) -> [String] {
        let wanted = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard wanted > 0 else { return [] }
        // Room for a few that open in between.
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(wanted) / MemoryLayout<proc_fdinfo>.size + 16)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * MemoryLayout<proc_fdinfo>.size))
        return files.prefix(max(0, Int(got)) / MemoryLayout<proc_fdinfo>.size)
            .filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) }
            .compactMap { file in
                var info = vnode_fdinfowithpath()
                let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
                return withUnsafeBytes(of: &info.pvip.vip_path) { bytes in
                    String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                }
            }
    }
}
