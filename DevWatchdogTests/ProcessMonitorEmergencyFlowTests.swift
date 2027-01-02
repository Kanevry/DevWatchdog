import XCTest
import Combine
@testable import DevWatchdog

/// Delivers nothing. Runs `onBatchAlert` once, at the point where a scan waits for the batch alert.
@MainActor
private final class SilentNotifications: NotificationService {
    var onBatchAlert: (() -> Void)?

    override func requestPermission() async {}
    override func send(title: String, body: String, sound: Bool) async {}
    override func sendBatchZombieAlert(count: Int, projects: [String: Int], totalMemoryMB: Double) async {
        let action = onBatchAlert
        onBatchAlert = nil
        action?()
    }
}

@MainActor
final class ProcessMonitorEmergencyFlowTests: XCTestCase {

    // MARK: - Setup

    private func makeMonitor(
        processes: [DevProcess] = [],
        notifications: NotificationService? = nil
    ) -> (ProcessMonitor, FakeSystemPressureSource, FakeProcessTerminator, WatchdogConfig) {
        let fake = FakeSystemPressureSource()
        let terminator = FakeProcessTerminator()
        let monitor = ProcessMonitor(
            pressureSource: fake,
            terminator: terminator,
            processList: { processes },
            notificationService: notifications
        )
        let config = WatchdogConfig()
        // Deterministic defaults — don't rely on prior UserDefaults state.
        config.scanInterval = 30
        config.gracePeriod = 30
        config.emergencyModeEnabled = true
        config.emergencyLoadFactor = 2.0
        config.elevatedLoadFactor = 1.0
        config.emergencyCooldown = 30
        return (monitor, fake, terminator, config)
    }

    override func tearDown() async throws {
        // Reset the volatile emergency keys so tests don't leak state.
        let keys = ["emergencyModeEnabled", "emergencyLoadFactor", "elevatedLoadFactor", "emergencyCooldown", "softKillPreferred"]
        for k in keys { UserDefaults.standard.removeObject(forKey: k) }
    }

    // MARK: - Tests

    func testDisabledModeIgnoresCriticalPressureAndLeavesSuspectsAlone() async {
        let (monitor, fake, terminator, config) = makeMonitor()
        config.emergencyModeEnabled = false
        monitor.start(config: config)
        defer { monitor.stop() }

        let critical = makeSnapshot(level: .critical, load: 30, ncpu: 8)
        fake.emit(critical)
        await yieldMainRunLoop()
        XCTAssertEqual(monitor.pressure, critical)
        XCTAssertEqual(monitor.emergencyState, .normal)
        XCTAssertTrue(monitor.stateTransitions.isEmpty)

        // Exercise the scan's independent switch check even with a stale state.
        var suspects = makeSuspects()
        var zombies: [DevProcess] = []
        monitor.promoteEmergencySuspects(&suspects, to: &zombies, state: .emergency, config: config)
        XCTAssertEqual(suspects.count, 4)
        XCTAssertTrue(zombies.isEmpty)
        XCTAssertTrue(terminator.calls.isEmpty)
    }

    func testHostAppMayNotWatchProcessesDuringTests() {
        XCTAssertFalse(AppDelegate.mayWatchProcesses, "Otherwise this test run watches and kills real processes")
    }

    func testFullScanKillsSuspectOnlyWhileModeIsOn() async {
        let (monitor, fake, terminator, config) = makeMonitor(
            processes: [makeBusyProcess()], notifications: SilentNotifications()
        )
        config.emergencyModeEnabled = false
        monitor.start(config: config)
        defer { monitor.stop() }

        fake.emit(makeSnapshot(level: .critical, load: 30, ncpu: 8))
        await yieldMainRunLoop()
        await monitor.scan()
        await monitor.scan()
        XCTAssertEqual(monitor.suspectProcesses.map(\.pid), [901])
        XCTAssertTrue(terminator.calls.isEmpty)

        // Counter-check: the same two scans do kill once the mode is on.
        config.emergencyModeEnabled = true
        fake.emit(makeSnapshot(level: .critical, load: 31, ncpu: 8))
        await yieldMainRunLoop()
        await monitor.scan()
        await monitor.scan()
        XCTAssertTrue(terminator.calls.contains(.terminate(901)))
    }

    func testTurningModeOffDuringBatchAlertForgetsThePendingKill() async {
        let notifications = SilentNotifications()
        let (monitor, fake, terminator, config) = makeMonitor(
            processes: [makeBusyProcess()], notifications: notifications
        )
        // Set before start(): its own first scan may already run during the emergency.
        notifications.onBatchAlert = {
            config.emergencyModeEnabled = false
            config.emergencyModeEnabled = true
        }
        monitor.start(config: config)
        defer { monitor.stop() }

        fake.emit(makeSnapshot(level: .critical, load: 30, ncpu: 8))
        await yieldMainRunLoop()
        await monitor.scan()
        XCTAssertNil(notifications.onBatchAlert, "The mode must have been turned off during a batch alert")
        XCTAssertEqual(monitor.emergencyState, .normal)

        // The next emergency starts from scratch: first sighting, then the kill.
        fake.emit(makeSnapshot(level: .critical, load: 31, ncpu: 8))
        await yieldMainRunLoop()
        await monitor.scan()
        XCTAssertTrue(terminator.calls.isEmpty)
        await monitor.scan()
        XCTAssertTrue(terminator.calls.contains(.terminate(901)))
    }

    func testDisablingImmediatelyResetsEmergencyAndTimer() async {
        let (monitor, fake, _, config) = makeMonitor()
        monitor.start(config: config)
        defer { monitor.stop() }

        // Entries of earlier runs are loaded from disk, so only count new ones.
        let testStart = Date()
        var loggedEnd = false
        let logWatch = monitor.sessionLog.$entries.sink { entries in
            if entries.contains(where: { $0.kind == .emergencyExited && $0.timestamp >= testStart }) {
                loggedEnd = true
            }
        }
        defer { logWatch.cancel() }

        fake.emit(makeSnapshot(level: .critical, load: 30, ncpu: 8))
        await yieldMainRunLoop()
        XCTAssertEqual(monitor.emergencyState, .emergency)
        XCTAssertEqual(monitor.scheduledScanInterval, 3)

        var suspects = makeSuspects()
        var zombies: [DevProcess] = []
        monitor.promoteEmergencySuspects(&suspects, to: &zombies, state: monitor.emergencyState, config: config)
        XCTAssertEqual(zombies.map(\.pid), [904, 903, 902])
        XCTAssertEqual(suspects.map(\.pid), [901])

        // Keep one regular candidate alongside the promoted suspects.
        guard let regular = suspects.first else { return XCTFail("Expected one remaining suspect") }
        monitor.zombieProcesses = zombies + [regular]
        XCTAssertFalse(loggedEnd)
        config.emergencyModeEnabled = false
        XCTAssertTrue(loggedEnd, "The log must show when the emergency ended")
        XCTAssertEqual(monitor.zombieProcesses.map(\.pid), [regular.pid])
        XCTAssertEqual(monitor.suspectProcesses.map(\.pid), [904, 903, 902])
        XCTAssertEqual(monitor.emergencyState, .normal)
        XCTAssertEqual(monitor.scheduledScanInterval, config.scanInterval)
        config.emergencyModeEnabled = true
        XCTAssertEqual(monitor.emergencyState, .normal)
        fake.emit(makeSnapshot(level: .elevated, load: 12, ncpu: 8))
        await yieldMainRunLoop()
        XCTAssertEqual(monitor.emergencyState, .elevated)
        XCTAssertEqual(monitor.scheduledScanInterval, 10)
    }

    /// Invented process: busy enough to be a suspect, old enough to be promoted, no rule matches.
    private func makeBusyProcess() -> DevProcess {
        DevProcess(id: 901, user: "fiction", cpuPercent: 95, memPercent: 1, rss: 4096,
                   command: "fiction-busy", startTime: nil, parentPID: 900, isOrphan: false,
                   state: .running, startTimestamp: Int64(Date().timeIntervalSince1970) - 600)
    }

    private func makeSuspects() -> [DevProcess] {
        (901...904).map { id in
            DevProcess(id: Int32(id), user: "fiction", cpuPercent: Double(id - 810),
                       memPercent: 1, rss: 4096, command: "fiction-worker",
                       startTime: nil, parentPID: 900, isOrphan: false, state: .running)
        }
    }

    func testNormalSnapshotYieldsNormalState() async {
        let (monitor, fake, _, config) = makeMonitor()
        monitor.start(config: config)
        defer { monitor.stop() }

        fake.emit(makeSnapshot(level: .normal, load: 0.5, ncpu: 8))

        // Allow RunLoop hop from the subscriber.
        await yieldMainRunLoop()

        XCTAssertEqual(monitor.emergencyState, .normal)
        XCTAssertEqual(monitor.effectiveScanInterval, 30)
        XCTAssertEqual(monitor.effectiveGracePeriod, 30)
    }

    func testCriticalSnapshotDrivesEmergencyWithinOneScan() async {
        let (monitor, fake, _, config) = makeMonitor()
        monitor.start(config: config)
        defer { monitor.stop() }

        fake.emit(makeSnapshot(level: .critical, load: 30, ncpu: 8))
        await yieldMainRunLoop()

        XCTAssertEqual(monitor.emergencyState, .emergency)
        XCTAssertEqual(monitor.effectiveScanInterval, 3, "Emergency cadence is 3s")
        XCTAssertEqual(monitor.effectiveGracePeriod, 0, "Emergency collapses grace to 0")
    }

    func testElevatedSnapshotTightensScanInterval() async {
        let (monitor, fake, _, config) = makeMonitor()
        monitor.start(config: config)
        defer { monitor.stop() }

        // loadFactor ~1.5 — elevated but not emergency.
        fake.emit(makeSnapshot(level: .elevated, load: 12, ncpu: 8))
        await yieldMainRunLoop()

        XCTAssertEqual(monitor.emergencyState, .elevated)
        // max(2, min(30/3, 10)) = max(2, min(10, 10)) = 10
        XCTAssertEqual(monitor.effectiveScanInterval, 10)
        // gracePeriod / 2 = 15
        XCTAssertEqual(monitor.effectiveGracePeriod, 15)
    }

    func testDisablingEmergencyModeRestoresStaticInterval() async {
        let (monitor, fake, _, config) = makeMonitor()
        monitor.start(config: config)
        defer { monitor.stop() }

        fake.emit(makeSnapshot(level: .critical, load: 30, ncpu: 8))
        await yieldMainRunLoop()
        XCTAssertEqual(monitor.effectiveScanInterval, 3)

        config.emergencyModeEnabled = false
        await yieldMainRunLoop()
        XCTAssertEqual(monitor.effectiveScanInterval, config.scanInterval,
            "With Emergency Mode off, fall back to the configured static interval")
        XCTAssertEqual(monitor.effectiveGracePeriod, config.gracePeriod)
    }

    func testStateTransitionIsRecorded() async {
        let (monitor, fake, _, config) = makeMonitor()
        monitor.start(config: config)
        defer { monitor.stop() }

        fake.emit(makeSnapshot(level: .critical, load: 30, ncpu: 8))
        await yieldMainRunLoop()

        XCTAssertFalse(monitor.stateTransitions.isEmpty)
        let last = monitor.stateTransitions.last
        XCTAssertEqual(last?.from, .normal)
        XCTAssertEqual(last?.to, .emergency)
    }

    func testDownwardTransitionWaitsForCooldown() async {
        let (monitor, fake, _, config) = makeMonitor()
        // Long cooldown so the test doesn't have to sleep for real seconds.
        config.emergencyCooldown = 3600
        monitor.start(config: config)
        defer { monitor.stop() }

        // Spike to emergency
        fake.emit(makeSnapshot(level: .critical, load: 30, ncpu: 8))
        await yieldMainRunLoop()
        XCTAssertEqual(monitor.emergencyState, .emergency)

        // Pressure drops — but cooldown hasn't elapsed. Must stay in emergency.
        fake.emit(makeSnapshot(level: .normal, load: 0.1, ncpu: 8))
        await yieldMainRunLoop()
        XCTAssertEqual(monitor.emergencyState, .emergency, "Hysteresis must block downward transition during cooldown")
    }

    // MARK: - Helpers

    private func makeSnapshot(
        level: PressureLevel,
        load: Double,
        ncpu: Int
    ) -> SystemPressureSnapshot {
        SystemPressureSnapshot(
            level: level,
            memoryPressure: level,
            loadAverage1m: load,
            ncpu: ncpu,
            swapUsedMB: 0,
            swapTotalMB: 1024,
            timestamp: Date()
        )
    }

    /// Drain pending RunLoop.main work so the pressure sink can deliver.
    /// The sink hops via `.receive(on: RunLoop.main)`, which schedules on the
    /// default RunLoop mode rather than the cooperative pool — so sleeping
    /// alone is not enough; we also need to let the main RunLoop tick.
    private func yieldMainRunLoop() async {
        for _ in 0..<5 {
            try? await Task.sleep(nanoseconds: 20_000_000) // 20 ms
            await MainActor.run {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
        }
    }
}
