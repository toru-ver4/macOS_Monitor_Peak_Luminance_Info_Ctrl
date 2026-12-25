import XCTest
@testable import MonitorPeakCore

private final class MockDisplay: DisplayBackend {
    var identity = DisplayIdentity(device: "device", connection: "connection")
    var original = syntheticEDID()
    var bmdPort: UUID?
    var displayMode = "synthetic"
    var override: Data?
    var separateRegistry: Data?
    var icc = "ICC 1"
    var hdr: HDRState = .enabled
    var additional: [DisplaySnapshot] = []
    var absent = false
    var duplicate = false
    var reportedMode: VirtualModeState?
    var releaseFails = false
    var failAfterApply = false
    var calls: [Data?] = []
    var reads = 0
    var beforeRead: ((Int) -> Void)?
    var edrSample: Double? = 3
    func samplePotentialEDR(for display: DisplaySnapshot) -> Double? { edrSample }
    var beforeWrite: (() -> Void)?

    var snapshot: DisplaySnapshot {
        let current = override ?? original
        let mode = reportedMode ?? (override == nil ? .disabled : .enabled)
        var display = DisplaySnapshot(identity: identity, model: bmdPort == nil ? "Synthetic" : "BMD HDMI",
                                      registryEDID: separateRegistry ?? current, serviceEDID: current,
                                      virtualMode: mode, hdr: hdr, icc: icc, displayMode: displayMode,
                                      potentialEDR: 3, displayID: 10)
        if let bmdPort {
            display.receiver = BMDReceiver.identify(vendor: 2468, product: 0, serial: 1, name: display.model,
                main: false, uuid: bmdPort, registered: bmdPort, registryHash: digest(display.registryEDID),
                serviceHash: digest(display.serviceEDID))
        }
        return display
    }

    func displays() throws -> [DisplaySnapshot] {
        reads += 1
        beforeRead?(reads)
        return (absent ? [] : duplicate ? [snapshot, snapshot] : [snapshot]) + additional
    }

    func setVirtualEDID(_ edid: Data?, matching snapshot: DisplaySnapshot,
                        authorize: () throws -> Void) throws {
        beforeWrite?()
        try authorize()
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
                         running: @escaping () -> Bool = { true },
                         connectionInterrupted: @escaping () -> Bool = { false }) -> DisplaySession {
        DisplaySession(backend: mock, store: store, request: ApplyRequest(snapshot: mock.snapshot, nits: nits, mode: mode),
                       boot: "boot", now: { [clock] in clock!.time }, pause: { [clock] in clock!.time += 0.2 },
                       keepRunning: running, connectionInterrupted: connectionInterrupted)
    }

    private func confirm(_ worker: DisplaySession) throws {
        try worker.confirm(generation: XCTUnwrap(worker.status.confirmation).generation)
    }

    // Opt in with the receiver's private backup. No connected hardware is used.
    func testBMDPresetsAndRollbackWithSavedEDID() throws {
        guard let file = ProcessInfo.processInfo.environment["MONITOR_PEAK_BMD_EDID"] else {
            throw XCTSkip("Set MONITOR_PEAK_BMD_EDID to the original BMD HDMI binary")
        }
        mock.original = try Data(contentsOf: URL(fileURLWithPath: file))
        mock.bmdPort = UUID()
        mock.reportedMode = .missing
        XCTAssertEqual(mock.snapshot.receiver, .original)
        XCTAssertThrowsError(try originalEDID(mock.snapshot)) // Wrong resolution.
        mock.displayMode = "3840×2160 @ 60.0 Hz"
        XCTAssertThrowsError(try session(.persistent).start())
        XCTAssertThrowsError(try session(nits: 600).start())
        XCTAssertThrowsError(try session(nits: 401).start())
        XCTAssertTrue(mock.calls.isEmpty)
        for nits in DisplaySnapshot.bmdPresets {
            let cli = try mock.snapshot.peakPreview(Double(nits), mode: .temporary)
            let gui = try mock.snapshot.peakPreview(Double(nits), mode: .temporary, rounding: .atLeast)
            XCTAssertEqual(cli.data, gui.data)
            let worker = session(nits: gui.encoded)
            try worker.start()
            XCTAssertEqual(worker.status.phase, .confirm)
            XCTAssertEqual(mock.override, cli.data)
            XCTAssertEqual(mock.snapshot.receiver, .overridden)
            XCTAssertThrowsError(try originalEDID(mock.snapshot))
            try confirm(worker)
            try worker.stop()
            XCTAssertEqual(worker.status.phase, .restored)
            XCTAssertEqual(mock.snapshot.receiver, .original)
            XCTAssertFalse(try store.hasRecoveryRecord())
        }
        let worker = session()
        try worker.start()
        mock.displayMode = "1920×1080 @ 60.0 Hz"
        XCTAssertThrowsError(try worker.tick(parentAlive: true, stopRequested: false))
        try worker.stop()
        XCTAssertNil(mock.override)
    }

    func testInsertMaximumAndRestoreUnspecifiedOriginal() throws {
        mock.original = syntheticEDID(extensions: [hdrWithoutMaximum()])
        mock.reportedMode = .missing
        let worker = session()
        try worker.start()
        XCTAssertEqual(worker.status.phase, .confirm)
        XCTAssertEqual(try EDID(XCTUnwrap(mock.override)).maximumNits, 400)
        XCTAssertEqual(try store.load()?.original, digest(mock.original))
        try worker.stop()
        XCTAssertEqual(worker.status.phase, .restored)
        XCTAssertEqual(mock.snapshot.registryEDID, mock.original)
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testApplyConfirmAndRelease() throws {
        let worker = session()
        try worker.start()
        XCTAssertEqual(worker.status.phase, .confirm)
        XCTAssertEqual(worker.status.deadline, 115)
        XCTAssertEqual(try EDID(XCTUnwrap(mock.override)).maximumCode, 96)
        XCTAssertEqual(try store.load()?.stage, .awaitingConfirmation)
        XCTAssertEqual(try store.load()?.observedEDR, 3)
        try confirm(worker)
        XCTAssertEqual(worker.status.phase, .active)
        XCTAssertEqual(try store.load()?.stage, .confirmed)
        try worker.stop()
        XCTAssertEqual(worker.status.phase, .restored)
        XCTAssertEqual(mock.calls.count, 2)
        XCTAssertNil(mock.calls.last!)
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testTransitionEDRComesFromFreshRead() throws {
        mock.reportedMode = .missing
        mock.edrSample = 4
        let worker = session()
        try worker.start()
        XCTAssertEqual(try store.load()?.observedEDR, 4)
        XCTAssertTrue(worker.status.message.contains("潜在 EDR 4.0"))
        mock.edrSample = 9.934863
        try worker.stop()
        XCTAssertTrue(worker.status.message.contains("潜在 EDR 9.934863"))
    }

    func testUnavailableEDRDoesNotReportStaleValueOrPreventRollback() throws {
        mock.edrSample = nil
        let worker = session()
        try worker.start()
        XCTAssertNil(try store.load()?.observedEDR)
        XCTAssertTrue(worker.status.message.contains("潜在 EDR 取得不可"))
        try worker.stop()
        XCTAssertTrue(worker.status.message.contains("潜在 EDR 取得不可"))
        XCTAssertNil(mock.override)
    }

    func testMissingModeAllowsPreviewApplyConfirmationAndStop() throws {
        mock.reportedMode = .missing
        let original = try originalEDID(mock.snapshot)
        XCTAssertEqual(original.data, mock.original)
        let preview = try original.preview(400)
        XCTAssertEqual(preview.code, 96)

        let worker = session()
        try worker.start()
        XCTAssertEqual(worker.status.phase, .confirm)
        XCTAssertEqual(mock.calls, [preview.data])
        try confirm(worker)
        try worker.tick(parentAlive: true, stopRequested: false)
        XCTAssertEqual(worker.status.phase, .active)
        try worker.tick(parentAlive: true, stopRequested: true)
        XCTAssertEqual(worker.status.phase, .restored)
        XCTAssertEqual(mock.calls, [preview.data, nil])
        XCTAssertEqual(try originalEDID(mock.snapshot).data, mock.original)
        XCTAssertFalse(worker.status.message.contains("仮想モードの解除を確認しました"))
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

    func testEnabledOrInvalidModeAndHDROffNeverWrite() throws {
        for mode in [VirtualModeState.enabled, .invalid] {
            mock.reportedMode = mode
            XCTAssertThrowsError(try originalEDID(mock.snapshot))
            XCTAssertThrowsError(try session().start())
            XCTAssertTrue(mock.calls.isEmpty)
        }
        mock.reportedMode = nil
        mock.hdr = .off
        XCTAssertThrowsError(try session().start())
        XCTAssertTrue(mock.calls.isEmpty)
    }

    func testDisabledAtSelectionThenMissingAtStartNeverWrites() throws {
        let worker = session()
        mock.reportedMode = .missing
        XCTAssertThrowsError(try worker.start())
        XCTAssertTrue(mock.calls.isEmpty)
    }

    func testModeObservationsDistinguishMissingInvalidAndConflictingValues() {
        let off = VirtualModeReading.value(false, type: "CFNumber")
        let on = VirtualModeReading.value(true, type: "CFNumber")
        XCTAssertEqual(VirtualModeReading.agreement([]), .invalid)
        XCTAssertEqual(VirtualModeReading.agreement([.missing]), .invalid)
        XCTAssertEqual(VirtualModeReading.agreement([off]), .invalid)
        XCTAssertEqual(VirtualModeReading.agreement([.missing, .missing]), .missing)
        XCTAssertEqual(VirtualModeReading.agreement([off, on]), .invalid)
        XCTAssertEqual(VirtualModeReading.agreement([off, .invalid(type: "CFString")]), .invalid)
        XCTAssertEqual(VirtualModeReading.agreement([.missing, .invalid(type: "CFString")]), .invalid)
        XCTAssertEqual(VirtualModeReading.agreement([.missing, off]), .disabled)
        XCTAssertEqual(VirtualModeReading.agreement([on, .missing]), .enabled)
        XCTAssertEqual(VirtualModeReading.agreement([on, on]), .enabled)
    }

    func testMultipleExternalDisplaysRequireSelectionEvenWithOneEligible() throws {
        let unknown = DisplaySnapshot(
            identity: DisplayIdentity(device: "", connection: ""), model: mock.snapshot.model,
            registryEDID: Data(), serviceEDID: Data(), virtualMode: .invalid, hdr: .unknown,
            icc: nil, displayMode: "unknown", potentialEDR: 0, displayID: 20,
            issue: "個体・接続を照合できません")
        mock.additional = [unknown]
        let displays = try mock.displays()
        XCTAssertThrowsError(try selectDisplay(nil, in: displays))
        let selected = try selectDisplay(unknown.selectionID, in: displays)
        XCTAssertThrowsError(try originalEDID(selected))
        XCTAssertEqual(try selectDisplay(mock.snapshot.selectionID, in: displays).displayID, 10)
    }

    func testAlreadySameCodeBacksUpWithoutWriting() throws {
        let worker = session(nits: 1000)
        try worker.start()
        XCTAssertEqual(worker.status.phase, .unchanged)
        XCTAssertTrue(mock.calls.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.backups.path))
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
        XCTAssertThrowsError(try worker.confirm(generation: UUID()))
        try worker.start()
        clock.time = 115
        XCTAssertThrowsError(try confirm(worker))
        XCTAssertThrowsError(try worker.tick(parentAlive: true, stopRequested: false))
        XCTAssertNil(mock.override)
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testMissingModeReleasesAtConfirmationDeadline() throws {
        mock.reportedMode = .missing
        let worker = session()
        try worker.start()
        let replacement = try XCTUnwrap(mock.override)
        clock.time = try XCTUnwrap(worker.status.deadline)
        XCTAssertThrowsError(try confirm(worker))
        XCTAssertThrowsError(try worker.tick(parentAlive: true, stopRequested: false))
        XCTAssertEqual(mock.calls, [replacement, nil])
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
        try confirm(worker)
        try worker.tick(parentAlive: false, stopRequested: false)
        XCTAssertNil(mock.override)
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testSetterErrorAfterMutationPreservesUnprovenRecord() throws {
        mock.failAfterApply = true
        let worker = session()
        XCTAssertThrowsError(try worker.start())
        XCTAssertNotNil(mock.override)
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls.count, 1)
        XCTAssertEqual(try store.load()?.stage, .applying)
    }

    func testMismatchedReadbackDoesNotConfirmOrReleaseUnknownState() throws {
        mock.separateRegistry = mock.original
        let worker = session()
        XCTAssertThrowsError(try worker.start())
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls.count, 1)
        XCTAssertTrue(try store.hasRecoveryRecord())
    }

    func testMissingModeDoesNotConfirmOrReleaseWithMismatchedReadback() throws {
        mock.reportedMode = .missing
        mock.separateRegistry = mock.original
        let worker = session()
        XCTAssertThrowsError(try worker.start())
        XCTAssertNil(worker.status.confirmation)
        let replacement = try XCTUnwrap(mock.override)
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls, [replacement])
        XCTAssertTrue(try store.hasRecoveryRecord())
    }

    func testMissingModeDoesNotReleaseAfterSetterThrows() throws {
        mock.reportedMode = .missing
        mock.failAfterApply = true
        let worker = session()
        XCTAssertThrowsError(try worker.start())
        let replacement = try XCTUnwrap(mock.override)
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls, [replacement])
        XCTAssertTrue(try store.hasRecoveryRecord())
    }

    func testModeLostAfterSuccessfulSetterKeepsRecordUntilOriginalVerified() throws {
        let worker = session()
        mock.beforeRead = { [weak mock] _ in
            if mock?.override != nil { mock?.reportedMode = .missing }
        }
        XCTAssertThrowsError(try worker.start())
        XCTAssertEqual(try store.load()?.stage, .applied)
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls.count, 1)
        let replacement = try XCTUnwrap(mock.override)
        mock.override = nil
        XCTAssertThrowsError(try worker.stop())
        XCTAssertTrue(try store.hasRecoveryRecord())
        mock.identity = DisplayIdentity(device: "device", connection: "reconnected")
        mock.separateRegistry = replacement
        XCTAssertThrowsError(try worker.stop())
        XCTAssertTrue(try store.hasRecoveryRecord())
        mock.separateRegistry = nil
        try worker.stop()
        XCTAssertTrue(worker.status.message.contains("仮想モードは不明"))
        XCTAssertEqual(try originalEDID(mock.snapshot).data, mock.original)
        XCTAssertEqual(mock.calls.count, 1)
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testConnectionChangesAfterSetterAndBothPathsStillShowReplacement() throws {
        let worker = session()
        let initial = mock.identity
        mock.beforeRead = { [weak mock] _ in
            if mock?.override != nil {
                mock?.identity = DisplayIdentity(device: "device", connection: "changed after setter")
            }
        }
        XCTAssertThrowsError(try worker.start())
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls.count, 1)
        XCTAssertEqual(try store.load()?.connectionInterrupted, true)
        mock.beforeRead = nil
        mock.identity = initial
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls.count, 1)
        mock.override = nil
        try worker.stop()
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testMissingModeReconnectOnlyClearsRecordAfterOriginalReturns() throws {
        mock.reportedMode = .missing
        let worker = session()
        try worker.start()
        let replacement = try XCTUnwrap(mock.override)
        mock.identity = DisplayIdentity(device: "device", connection: "reconnected")
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls, [replacement])
        XCTAssertTrue(try store.hasRecoveryRecord())

        mock.override = nil
        try worker.stop()
        XCTAssertEqual(mock.calls, [replacement])
        XCTAssertFalse(try store.hasRecoveryRecord())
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

    func testChildExitRecoversOnlyItsOwnJournal() throws {
        var worker: DisplaySession? = session()
        try worker?.start()
        let record = try XCTUnwrap(store.load())
        worker = nil

        XCTAssertNil(try DisplaySession.recover(backend: mock, store: store, boot: "boot", ownedBy: UUID()))
        XCTAssertEqual(try store.load()?.token, record.token)
        XCTAssertEqual(mock.calls.count, 1)
        XCTAssertNotNil(mock.override)

        XCTAssertNotNil(try DisplaySession.recover(backend: mock, store: store, boot: "boot", ownedBy: record.token))
        XCTAssertNil(mock.override)
        XCTAssertEqual(mock.calls.count, 2)
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testMissingModeRecoversAfterWorkerExit() throws {
        mock.reportedMode = .missing
        var worker: DisplaySession? = session()
        try worker?.start()
        let replacement = try XCTUnwrap(mock.override)
        worker = nil

        XCTAssertNotNil(try DisplaySession.recover(backend: mock, store: store, boot: "boot", ownedBy: nil))
        XCTAssertEqual(mock.calls, [replacement, nil])
        XCTAssertNil(mock.override)
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testLegacyJournalDoesNotOptIntoMissingModeRecovery() throws {
        var worker: DisplaySession? = session()
        try worker?.start()
        worker = nil
        var journal = try XCTUnwrap(store.load())
        journal.startedWithoutMode = nil
        try store.save(journal)
        mock.reportedMode = .missing
        XCTAssertThrowsError(try DisplaySession.restore(mock, store: store, boot: "boot", pause: {}))
        XCTAssertEqual(mock.calls.count, 1)
        XCTAssertTrue(try store.hasRecoveryRecord())
    }

    func testMissingModeDoesNotIgnoreExplicitConflictDuringRelease() throws {
        mock.reportedMode = .missing
        let worker = session()
        try worker.start()
        mock.reportedMode = .invalid
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls.count, 1)
        XCTAssertTrue(try store.hasRecoveryRecord())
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
        try confirm(worker)
        try worker.tick(parentAlive: true, stopRequested: false, events: [.sleep])
        XCTAssertNil(mock.override)
        XCTAssertEqual(worker.status.phase, .restored)
    }

    func testPersistentWakeRequiresNewConfirmationAndReappliesOnce() throws {
        let worker = session(.persistent)
        try worker.start()
        let first = try XCTUnwrap(worker.status.confirmation)
        try confirm(worker)
        try worker.tick(parentAlive: true, stopRequested: false,
                        events: [.connectionChanged(displayID: 20), .sleep])
        XCTAssertEqual(worker.status.phase, .sleeping)
        mock.override = nil
        try worker.tick(parentAlive: true, stopRequested: false,
                        events: [.connectionChanged(displayID: 20), .wake, .connectionChanged(displayID: 30)])
        clock.time += 2
        try worker.tick(parentAlive: true, stopRequested: false)
        XCTAssertEqual(worker.status.phase, .confirm)
        XCTAssertEqual(mock.calls.count, 2)
        let second = try XCTUnwrap(worker.status.confirmation)
        XCTAssertNotEqual(first.generation, second.generation)
        XCTAssertNotEqual(first.code, second.code)
        XCTAssertThrowsError(try worker.confirm(generation: first.generation))
        XCTAssertEqual(worker.status.phase, .confirm)
        try confirm(worker)
        try worker.tick(parentAlive: true, stopRequested: false, events: [.sleep])
        mock.override = nil
        try worker.tick(parentAlive: true, stopRequested: false, events: [.wake])
        clock.time += 2
        XCTAssertThrowsError(try worker.tick(parentAlive: true, stopRequested: false))
        try worker.stop()
        XCTAssertEqual(mock.calls.count, 2)
    }

    func testMissingModeWatchReappliesOnWakeAndRequiresNewConfirmation() throws {
        mock.reportedMode = .missing
        let worker = session(.persistent)
        try worker.start()
        let first = try XCTUnwrap(worker.status.confirmation)
        let replacement = try XCTUnwrap(mock.override)
        try confirm(worker)
        try worker.tick(parentAlive: true, stopRequested: false, events: [.sleep])
        XCTAssertEqual(worker.status.phase, .sleeping)
        mock.override = nil
        try worker.tick(parentAlive: true, stopRequested: false, events: [.wake])
        clock.time += 2
        try worker.tick(parentAlive: true, stopRequested: false)
        XCTAssertEqual(worker.status.phase, .confirm)
        XCTAssertEqual(mock.calls, [replacement, replacement])
        XCTAssertThrowsError(try worker.confirm(generation: first.generation))
        try confirm(worker)
        try worker.stop()
        XCTAssertEqual(mock.calls, [replacement, replacement, nil])
        XCTAssertFalse(try store.hasRecoveryRecord())
    }

    func testUnplugStopsRatherThanWritingToReconnectedDisplay() throws {
        let worker = session(.persistent)
        try worker.start()
        try confirm(worker)
        try worker.tick(parentAlive: true, stopRequested: false, events: [.sleep])
        mock.override = nil
        mock.identity = DisplayIdentity(device: "device", connection: "reconnected")
        XCTAssertThrowsError(try worker.tick(parentAlive: true, stopRequested: false, events: [.wake, .connectionChanged(displayID: 10)]))
        try worker.stop()
        XCTAssertEqual(mock.calls.count, 1)
    }

    func testUnknownConnectionEventPreventsReleaseAndReapplyEvenWithMatchingReadback() throws {
        let worker = session(.persistent)
        try worker.start()
        try confirm(worker)
        try worker.tick(parentAlive: true, stopRequested: false, events: [.sleep])
        XCTAssertThrowsError(try worker.tick(parentAlive: true, stopRequested: false,
                                             events: [.connectionChanged(displayID: nil), .wake]))
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls.count, 1)
        XCTAssertEqual(try store.load()?.connectionInterrupted, true)
    }

    func testConnectionEventAtReleaseBoundaryRevokesLaterRecoveryWrites() throws {
        var interrupted = false
        let worker = session(connectionInterrupted: { interrupted })
        try worker.start()
        mock.beforeWrite = { interrupted = true }
        XCTAssertThrowsError(try worker.stop())
        mock.beforeWrite = nil
        interrupted = false
        XCTAssertEqual(try store.load()?.connectionInterrupted, true)
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls.count, 1)
    }

    func testForeignEDIDNeverReceivesRelease() throws {
        let worker = session(.persistent)
        try worker.start()
        try confirm(worker)
        mock.override = try EDID(mock.original).preview(800).data
        XCTAssertThrowsError(try worker.tick(parentAlive: true, stopRequested: false))
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls.count, 1)
    }

    func testMissingModeWatchDoesNotReleaseForeignEDID() throws {
        mock.reportedMode = .missing
        let worker = session(.persistent)
        try worker.start()
        try confirm(worker)
        let replacement = try XCTUnwrap(mock.override)
        let foreign = try EDID(mock.original).preview(800).data
        mock.override = foreign
        XCTAssertThrowsError(try worker.tick(parentAlive: true, stopRequested: false))
        XCTAssertThrowsError(try worker.stop())
        XCTAssertEqual(mock.calls, [replacement])
        XCTAssertEqual(mock.override, foreign)
        XCTAssertTrue(try store.hasRecoveryRecord())
    }

    func testICCChangesAreReportedAndPreserved() throws {
        let worker = session()
        try worker.start()
        try confirm(worker)
        mock.icc = "User's new ICC"
        try worker.tick(parentAlive: true, stopRequested: false)
        XCTAssertTrue(worker.status.message.contains("ICC が変化"))
        try worker.stop()
        XCTAssertEqual(mock.icc, "User's new ICC")
        XCTAssertTrue(worker.status.message.contains("ICC が変化"))
    }
}
