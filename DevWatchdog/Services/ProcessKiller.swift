import Foundation
import Darwin

enum KillResult: Sendable, Equatable {
    case success
    case alreadyDead
    case permissionDenied
    case failed(errno: Int32)
}

final class ProcessKiller: Sendable {
    typealias Scheduler = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void

    private let escalationDelay: TimeInterval
    private let sendSignal: @Sendable (Int32, Int32) -> Int32
    private let isAlive: @Sendable (Int32) -> Bool
    private let verifyIdentity: @Sendable (Int32, Int64, String?) -> Bool
    private let schedule: Scheduler

    init(
        escalationDelay: TimeInterval = 5,
        sendSignal: @escaping @Sendable (Int32, Int32) -> Int32 = { Foundation.kill($0, $1) },
        isAlive: @escaping @Sendable (Int32) -> Bool = { Foundation.kill($0, 0) == 0 },
        verifyIdentity: @escaping @Sendable (Int32, Int64, String?) -> Bool = {
            ProcPIDInfo.verifyIdentity(pid: $0, expectedStart: $1, expectedComm: $2)
        },
        schedule: @escaping Scheduler = { delay, work in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
        }
    ) {
        self.escalationDelay = escalationDelay
        self.sendSignal = sendSignal
        self.isAlive = isAlive
        self.verifyIdentity = verifyIdentity
        self.schedule = schedule
    }

    /// Without a baseline only SIGTERM is safe.
    func kill(pid: Int32) -> KillResult {
        kill(pid: pid, expectedStart: 0, expectedComm: nil)
    }

    func kill(pid: Int32, expectedStart: Int64, expectedComm: String?) -> KillResult {
        guard verifyIdentity(pid, expectedStart, expectedComm) else {
            DWLogger.shared.log(
                "PID-reuse detected — aborted kill of \(pid) (expectedStart=\(expectedStart), comm=\(expectedComm ?? "?"))",
                category: .killer,
                level: .error,
                pid: pid
            )
            return .failed(errno: EPERM)
        }

        // First try SIGTERM (graceful)
        let termResult = sendSignal(pid, SIGTERM)
        if termResult != 0 {
            let err = errno
            if err == ESRCH { return .alreadyDead }
            if err == EPERM { return .permissionDenied }
            return .failed(errno: err)
        }

        schedule(escalationDelay) { [self] in
            // verifyIdentity accepts a missing baseline for SIGTERM only.
            guard expectedStart > 0, isProcessAlive(pid),
                  verifyIdentity(pid, expectedStart, expectedComm) else {
                DWLogger.shared.log(
                    "Skipped SIGKILL for PID \(pid): live identity unconfirmed (expectedStart=\(expectedStart))",
                    category: .killer,
                    level: .info,
                    pid: pid
                )
                return
            }
            _ = sendSignal(pid, SIGKILL)
        }
        return .success
    }

    /// Force kill immediately with SIGKILL (no grace period)
    func forceKill(pid: Int32) {
        _ = sendSignal(pid, SIGKILL)
    }

    /// Check if a process is still running
    func isProcessAlive(_ pid: Int32) -> Bool {
        isAlive(pid)
    }

    /// Freeze a process without killing it: renice to +20 (lowest priority) and SIGSTOP.
    /// Renice failures are ignored — they are not critical. SIGSTOP errors are reported.
    func throttle(pid: Int32) -> KillResult {
        // Best-effort renice. Ignore failures (may fail for processes not owned by user,
        // and SIGSTOP still matters more than priority).
        _ = Darwin.setpriority(PRIO_PROCESS, UInt32(bitPattern: pid), 20)

        let result = sendSignal(pid, SIGSTOP)
        if result != 0 {
            let err = errno
            if err == ESRCH { return .alreadyDead }
            if err == EPERM { return .permissionDenied }
            return .failed(errno: err)
        }
        return .success
    }

    /// Resume a previously throttled/stopped process via SIGCONT.
    func resume(pid: Int32) -> KillResult {
        let result = sendSignal(pid, SIGCONT)
        if result != 0 {
            let err = errno
            if err == ESRCH { return .alreadyDead }
            if err == EPERM { return .permissionDenied }
            return .failed(errno: err)
        }
        return .success
    }
}
