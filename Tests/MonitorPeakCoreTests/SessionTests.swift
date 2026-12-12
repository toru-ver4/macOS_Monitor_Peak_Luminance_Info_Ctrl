import XCTest
@testable import MonitorPeakCore

private final class MockDisplay: DisplayBackend {
    var identity = DisplayIdentity(device: "device", connection: "connection")
    let original = syntheticEDID()
    var override: Data?
    var separateRegistry: Data?
    var icc = "ICC 1"
    var hdr = true
    var absent = false
    var duplicate = false
    var known = true
    var releaseFails = false
    var failAfterApply = false
    var calls: [Data?] = []
    var reads = 0
    var beforeRead: ((Int) -> Void)?

    var snapshot: DisplaySnapshot {
        let current = override ?? original
        return DisplaySnapshot(identity: identity, model: "Synthetic", registryEDID: separateRegistry ?? current,
                               serviceEDID: current, virtualMode: override != nil, hdrEnabled: hdr, icc: icc,
                               displayMode: "synthetic", potentialEDR: 3, virtualModeKnown: known)
    }

    func displays() throws -> [DisplaySnapshot] {
        reads += 1
        beforeRead?(reads)
        return absent ? [] : duplicate ? [snapshot, snapshot] : [snapshot]
    }

    func setVirtualEDID(_ edid: Data?, matching snapshot: DisplaySnapshot) throws {
        calls.append(edid)
        if edid == nil && releaseFails { throw PeakError("解除失敗") }
        override = edid
        if edid != nil && failAfterApply { throw PeakError("適用後に異常終了") }
    }
}

private final class Clock {
    var time: TimeInterval = 100
}

final class SessionTests: XCTestCase {
    private var mock: MockDisplay!
    private var clock: Clock!
    private var store: RecoveryStore!

    override func setUpWithError() throws {
        mock = MockDisplay()
        clock = Clock()
        store = try RecoveryStore(root: ExecutionEnvironment.demoDirectory())
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: store.root)
    }

    private func session(_ mode: SessionMode = .temporary, nits: Double = 400,
                         running: @escaping () -> Bool = { true }) -> DisplaySession {
        DisplaySession(backend: mock, store: store, request: ApplyRequest(snapshot: mock.snapshot, nits: nits, mode: mode),
                       boot: "boot", now: { [clock] in clock!.time }, pause: { [clock] in clock!.time += 0.2 },
                       keepRunning: running)
    }

    func testApplyConfirmAndRelease() throws {
        let worker = session()
        try worker.start()
        XCTAssertEqual(worker.status.phase, .confirm)
        XCTAssertEqual(worker.status.deadline, 115)
        XCTAssertEqual(try EDID(XCTUnwrap(mock.override)).maximumCode, 96)
        XCTAssertEqual(try store.load()?.stage, .awaitingConfirmation)
        XCTAssertEqual(try store.load()?.observedEDR, 3)
        try worker.confirm()
        XCTAssertEqual(worker.status.phase, .active)
        XCTAssertEqual(try store.load()?.stage, .confirmed)
        try worker.stop()
        XCTAssertEqual(worker.status.phase, .restored)
        XCTAssertEqual(mock.calls.count, 2)
        XCTAssertNil(mock.calls.last!)
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testWrongDisplayAndAmbiguityNeverWrite() throws {
        let wrong = session()
        mock.identity = DisplayIdentity(device: "device", connection: "another")
        XCTAssertThrowsError(try wrong.start())
        try wrong.stop()
        XCTAssertEqual(mock.calls.count, 0)
    }

    func testDuplicateNeverWrites() throws {
        mock.duplicate = true
        XCTAssertThrowsError(try session().start())
        XCTAssertTrue(mock.calls.isEmpty)
    }

    func testChangedBetweenBackupAndSetterNeverWrites() throws {
        let worker = session()
        mock.beforeRead = { [weak mock] count in if count == 2 { mock?.absent = true } }
        XCTAssertThrowsError(try worker.start())
        XCTAssertTrue(mock.calls.isEmpty)
    }

    func testUnknownModeAndHDROffNeverWrite() throws {
        mock.known = false
        XCTAssertThrowsError(try session().start())
        mock.known = true
        mock.hdr = false
        XCTAssertThrowsError(try session().start())
        XCTAssertTrue(mock.calls.isEmpty)
    }

    func testAlreadySameCodeNeverWritesOrBacksUp() throws {
        let worker = session(nits: 1000)
        try worker.start()
        XCTAssertEqual(worker.status.phase, .unchanged)
        XCTAssertTrue(mock.calls.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.backups.path))
    }

    func testSecondWorkerCannotWriteOrUndoFirst() throws {
        let first = session()
        try first.start()
        let second = session()
        XCTAssertThrowsError(try second.start()) { XCTAssertTrue($0 is BusyError) }
        try second.stop()
        XCTAssertEqual(mock.calls.count, 1)
        try first.stop()
        XCTAssertEqual(mock.calls.count, 2)
    }

    func testBackupFailureNeverWrites() throws {
        try Data().write(to: store.backups)
        XCTAssertThrowsError(try session().start())
        XCTAssertTrue(mock.calls.isEmpty)
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testBackupReuseAndPrivatePermissions() throws {
        let saved = try store.backup(mock.snapshot)
        XCTAssertEqual(try store.backup(mock.snapshot).resolvingSymlinksInPath(), saved.resolvingSymlinksInPath())
        XCTAssertEqual(try Data(contentsOf: saved), mock.original)
        let hidden = try FileManager.default.attributesOfItem(atPath: store.backups.path)
        let file = try FileManager.default.attributesOfItem(atPath: saved.path)
        XCTAssertEqual(hidden[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(file[.posixPermissions] as? Int, 0o600)
    }

    func testTimeoutDoesNotAcceptLateConfirmation() throws {
        let worker = session()
        try worker.start()
        clock.time = 115
        XCTAssertThrowsError(try worker.confirm())
        XCTAssertThrowsError(try worker.tick(parentAlive: true, stopRequested: false))
        XCTAssertNil(mock.override)
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testParentGoneBeforeSetterNeverWrites() throws {
        let worker = session(running: { false })
        XCTAssertThrowsError(try worker.start())
        try worker.stop()
        XCTAssertTrue(mock.calls.isEmpty)
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testParentGoneAfterConfirmationReleases() throws {
        let worker = session()
        try worker.start()
        try worker.confirm()
        try worker.tick(parentAlive: false, stopRequested: false)
        XCTAssertNil(mock.override)
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testSetterErrorAfterMutationCanUndo() throws {
        mock.failAfterApply = true
        let worker = session()
        XCTAssertThrowsError(try worker.start())
        XCTAssertNotNil(mock.override)
        try worker.stop()
        XCTAssertNil(mock.override)
    }

    func testMismatchedReadbackDoesNotConfirmOrReleaseUnknownState() throws {
        mock.separateRegistry = mock.original
        let worker = session()
        XCTAssertThrowsError(try worker.start())
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls.count, 1)
        XCTAssertTrue(try store.hasRecoveryRecord())
    }

    func testReleaseFailureKeepsRecordAndCanBeRetried() throws {
        let worker = session()
        try worker.start()
        mock.releaseFails = true
        XCTAssertThrowsError(try worker.stop())
        XCTAssertTrue(try store.hasRecoveryRecord())
        mock.releaseFails = false
        try worker.stop()
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testChildExitSameBootRecoversFromJournal() throws {
        var worker: DisplaySession? = session()
        try worker?.start()
        worker = nil
        _ = try DisplaySession.restore(mock, store: store, boot: "boot", pause: {})
        XCTAssertNil(mock.override)
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testAfterRebootNeverClearsPossibleForeignOverride() throws {
        var worker: DisplaySession? = session()
        try worker?.start()
        worker = nil
        XCTAssertThrowsError(try DisplaySession.restore(mock, store: store, boot: "other", pause: {}))
        XCTAssertEqual(mock.calls.count, 1)
        mock.override = nil
        mock.identity = DisplayIdentity(device: "device", connection: "new after boot")
        _ = try DisplaySession.restore(mock, store: store, boot: "other", pause: {})
        XCTAssertEqual(mock.calls.count, 1)
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testTemporarySleepReleases() throws {
        let worker = session()
        try worker.start()
        try worker.confirm()
        try worker.tick(parentAlive: true, stopRequested: false, events: [.sleep])
        XCTAssertNil(mock.override)
        XCTAssertEqual(worker.status.phase, .restored)
    }

    func testPersistentWakeRequiresNewConfirmationAndReappliesOnce() throws {
        let worker = session(.persistent)
        try worker.start()
        try worker.confirm()
        try worker.tick(parentAlive: true, stopRequested: false, events: [.sleep])
        XCTAssertEqual(worker.status.phase, .sleeping)
        mock.override = nil
        try worker.tick(parentAlive: true, stopRequested: false, events: [.wake])
        clock.time += 2
        try worker.tick(parentAlive: true, stopRequested: false)
        XCTAssertEqual(worker.status.phase, .confirm)
        XCTAssertEqual(mock.calls.count, 2)
        try worker.confirm()
        try worker.tick(parentAlive: true, stopRequested: false, events: [.sleep])
        mock.override = nil
        try worker.tick(parentAlive: true, stopRequested: false, events: [.wake])
        clock.time += 2
        XCTAssertThrowsError(try worker.tick(parentAlive: true, stopRequested: false))
        try worker.stop()
        XCTAssertEqual(mock.calls.count, 2)
    }

    func testUnplugStopsRatherThanWritingToReconnectedDisplay() throws {
        let worker = session(.persistent)
        try worker.start()
        try worker.confirm()
        try worker.tick(parentAlive: true, stopRequested: false, events: [.sleep])
        mock.override = nil
        mock.identity = DisplayIdentity(device: "device", connection: "reconnected")
        XCTAssertThrowsError(try worker.tick(parentAlive: true, stopRequested: false, events: [.wake, .connectionChanged]))
        try worker.stop()
        XCTAssertEqual(mock.calls.count, 1)
    }

    func testForeignEDIDNeverReceivesRelease() throws {
        let worker = session(.persistent)
        try worker.start()
        try worker.confirm()
        mock.override = try EDID(mock.original).preview(800).data
        XCTAssertThrowsError(try worker.tick(parentAlive: true, stopRequested: false))
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls.count, 1)
    }

    func testICCChangesAreReportedAndPreserved() throws {
        let worker = session()
        try worker.start()
        try worker.confirm()
        mock.icc = "User's new ICC"
        try worker.tick(parentAlive: true, stopRequested: false)
        XCTAssertTrue(worker.status.message.contains("ICC が変化"))
        try worker.stop()
        XCTAssertEqual(mock.icc, "User's new ICC")
        XCTAssertTrue(worker.status.message.contains("ICC が変化"))
    }
}
