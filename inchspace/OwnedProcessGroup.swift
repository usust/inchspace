import Darwin
import Foundation

/// Capture only a new group led by the process we just launched. Descendants can
/// outlive the leader, including while they still have a pipe open.
nonisolated struct OwnedProcessGroup: Sendable {
    private let leader: Process
    private let id: pid_t

    init?(_ process: Process) {
        let pid = process.processIdentifier
        guard pid > 1, pid != getpgrp(), process.isRunning, getpgid(pid) == pid else { return nil }
        leader = process
        id = pid
    }

    var isRunning: Bool {
        guard id != getpgrp() else { return false }
        let current = getpgid(id)
        // If the leader has gone, never signal a newly reused PID.
        if current == -1 { return errno == ESRCH && kill(-id, 0) == 0 }
        return current == id && leader.isRunning
    }

    @discardableResult
    func send(_ signal: Int32) -> Bool {
        isRunning && kill(-id, signal) == 0
    }
}
