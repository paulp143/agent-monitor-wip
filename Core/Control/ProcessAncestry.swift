import Darwin

/// The process tree of a pid, read from the kernel (D17, best effort). Used to tell which Sylvr session made a call.
/// The chain can be escaped: a double fork or `setsid` leaves the tree. No rule depends on this alone.
public enum ProcessAncestry {
    /// `[pid, parent, grandparent, …]`. Stops before init (pid 1), at pid 0, at a failed lookup, or after 64 entries.
    public static func chain(from pid: pid_t) -> [pid_t] {
        var result = [pid]
        var current = pid
        while result.count < 64 {
            guard let parent = parentPID(of: current), parent > 1, parent != current else { break }
            result.append(parent)
            current = parent
        }
        return result
    }

    /// The parent pid from `sysctl(KERN_PROC_PID)`. nil when the process does not exist.
    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let status = mib.withUnsafeMutableBufferPointer { buffer in
            sysctl(buffer.baseAddress, 4, &info, &size, nil, 0)
        }
        guard status == 0, size == MemoryLayout<kinfo_proc>.stride else { return nil }
        return info.kp_eproc.e_ppid
    }
}
