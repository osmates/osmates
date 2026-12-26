import Darwin

// When processes started, in microseconds since 1970, which tells one from a later one of its number.
public enum ProcessStart {
    public static func of(_ process: pid_t) -> Int64? {
        read(KERN_PROC_PID, process).first.map(time)
    }

    public static func isRunning(_ process: pid_t, startedAt: Int64) -> Bool {
        running(KERN_PROC_PID, process)[process] == startedAt
    }

    // A group's processes that haven't exited.
    public static func group(_ leader: pid_t) -> [pid_t: Int64] {
        running(KERN_PROC_PGRP, leader)
    }

    // Whether launchd runs a program of this name for this user.
    public static func isLaunched(_ name: String) -> Bool {
        read(KERN_PROC_UID, pid_t(bitPattern: getuid())).contains { process in
            process.kp_eproc.e_ppid == 1 && process.kp_proc.p_stat != CChar(SZOMB)
                && withUnsafeBytes(of: process.kp_proc.p_comm) { $0.prefix { $0 != 0 }.elementsEqual(name.utf8) }
        }
    }

    private static func running(_ filter: Int32, _ value: pid_t) -> [pid_t: Int64] {
        Dictionary(
            read(filter, value).filter { $0.kp_proc.p_stat != CChar(SZOMB) }.map { ($0.kp_proc.p_pid, time(of: $0)) },
            uniquingKeysWith: { first, _ in first })
    }

    private static func time(of process: kinfo_proc) -> Int64 {
        let start = process.kp_proc.p_starttime
        return Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec)
    }

    private static func read(_ filter: Int32, _ value: pid_t) -> [kinfo_proc] {
        var name = [CTL_KERN, KERN_PROC, filter, value]
        var size = 0
        guard sysctl(&name, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var found = [kinfo_proc](repeating: kinfo_proc(), count: size / stride)
        guard sysctl(&name, 4, &found, &size, nil, 0) == 0 else { return [] }
        return Array(found.prefix(size / stride))
    }
}
