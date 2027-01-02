import Darwin
import XCTest
@testable import DevWatchdog

final class PIDReuseGuardTests: XCTestCase {
    private let pid: Int32 = 81234

    // Run the scheduled work synchronously so negative assertions cover the entire escalation.
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [Int32] = []
        private var checks = 0
        var signals: [Int32] { lock.withLock { sent } }
        var identityChecks: Int { lock.withLock { checks } }

        func killer(
            initialStart: Int64? = 111,
            laterStart: Int64? = 111,
            laterComm: String = "fiction",
            alive: Bool = true,
            delay: TimeInterval = 5
        ) -> ProcessKiller {
            ProcessKiller(
                escalationDelay: delay,
                sendSignal: { [self] pid, signal in
                    XCTAssertEqual(pid, 81234)
                    lock.withLock { sent.append(signal) }
                    return 0
                },
                isAlive: { pid in
                    XCTAssertEqual(pid, 81234)
                    return alive
                },
                verifyIdentity: { [self] pid, expectedStart, expectedComm in
                    XCTAssertEqual(pid, 81234)
                    lock.withLock { checks += 1 }
                    if expectedStart == 0 { return true }
                    let afterTerm = signals.contains(SIGTERM)
                    let start = afterTerm ? laterStart : initialStart
                    let comm = afterTerm ? laterComm : "fiction"
                    return start == expectedStart && (expectedComm == nil || expectedComm == comm)
                },
                schedule: { seconds, work in
                    XCTAssertEqual(seconds, delay)
                    work()
                }
            )
        }
    }

    func testKillWithZeroBaselineSucceeds() {
        let probe = Probe()
        XCTAssertEqual(probe.killer().kill(pid: pid, expectedStart: 0, expectedComm: nil), .success)
        XCTAssertEqual(probe.signals, [SIGTERM])
    }

    func testPlainKillDoesNotEscalateWithoutBaseline() {
        let probe = Probe()
        XCTAssertEqual(probe.killer().kill(pid: pid), .success)
        XCTAssertEqual(probe.signals, [SIGTERM])
    }

    func testKillWithMatchingBaselineSucceeds() {
        let probe = Probe()
        let killer = probe.killer(delay: 0.25)
        XCTAssertEqual(killer.kill(pid: pid, expectedStart: 111, expectedComm: "fiction"), .success)
        XCTAssertEqual(probe.identityChecks, 2)
        XCTAssertEqual(probe.signals, [SIGTERM, SIGKILL])
    }

    func testReusedPIDAfterTermDoesNotReceiveKill() {
        let probe = Probe()
        let killer = probe.killer(laterStart: 222)
        XCTAssertEqual(killer.kill(pid: pid, expectedStart: 111, expectedComm: nil), .success)
        XCTAssertEqual(probe.signals, [SIGTERM])
    }

    func testDeadProcessAfterTermDoesNotReceiveKill() {
        let probe = Probe()
        let killer = probe.killer(alive: false)
        XCTAssertEqual(killer.kill(pid: pid, expectedStart: 111, expectedComm: nil), .success)
        XCTAssertEqual(probe.signals, [SIGTERM])
    }

    func testLookupFailureAfterSuccessfulLivenessProbeSkipsKill() {
        let probe = Probe()
        let killer = probe.killer(laterStart: nil)
        XCTAssertEqual(killer.kill(pid: pid, expectedStart: 111, expectedComm: nil), .success)
        XCTAssertEqual(probe.signals, [SIGTERM])
    }

    func testChangedCommAfterTermOnlyBlocksWhenSupplied() {
        for comm: String? in [nil, "fiction"] {
            let probe = Probe()
            let killer = probe.killer(laterComm: "invented")
            XCTAssertEqual(killer.kill(pid: pid, expectedStart: 111, expectedComm: comm), .success)
            XCTAssertEqual(probe.signals, comm == nil ? [SIGTERM, SIGKILL] : [SIGTERM])
        }
    }

    func testKillWithMismatchedStartTimestampIsAborted() {
        let probe = Probe()
        XCTAssertEqual(probe.killer().kill(pid: pid, expectedStart: 222, expectedComm: nil), .failed(errno: EPERM))
        XCTAssertTrue(probe.signals.isEmpty)
    }

    func testKillWithMismatchedCommIsAborted() {
        let probe = Probe()
        XCTAssertEqual(probe.killer().kill(pid: pid, expectedStart: 111, expectedComm: "invented"), .failed(errno: EPERM))
        XCTAssertTrue(probe.signals.isEmpty)
    }

    func testKillOfDeadPIDWithBaselineIsAborted() {
        let probe = Probe()
        let killer = probe.killer(initialStart: nil)
        XCTAssertEqual(killer.kill(pid: pid, expectedStart: 111, expectedComm: nil), .failed(errno: EPERM))
        XCTAssertTrue(probe.signals.isEmpty)
    }

    // MARK: - KillResult equatability (sanity)

    func testKillResultSucceededEqualityCheck() {
        // Ensure the KillResult enum has the expected cases and supports Equatable.
        let a: KillResult = .success
        let b: KillResult = .success
        XCTAssertEqual(a, b)
    }

    func testKillResultFailedCarriesErrno() {
        let r: KillResult = .failed(errno: 1)
        if case .failed(let e) = r {
            XCTAssertEqual(e, 1)
        } else {
            XCTFail("Expected .failed(errno:) case")
        }
    }
}
