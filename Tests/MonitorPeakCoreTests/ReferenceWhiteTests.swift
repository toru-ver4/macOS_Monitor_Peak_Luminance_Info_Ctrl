import XCTest
@testable import MonitorPeakCore

private final class TestWhiteDriver: WhiteDriver {
    var value: Float = 0.05020995
    var ignore = false
    var fail = false
    var writes: [Float] = []

    func read(_ id: UInt32) throws -> Float { value }

    func set(_ id: UInt32, _ level: Float) throws {
        writes.append(level)
        if !ignore { value = level }
        if fail { throw PeakError("simulated write error") }
    }
}

final class ReferenceWhiteTests: XCTestCase {
    private let backend = DemoBackend()
    private let driver = TestWhiteDriver()
    private let owner = UUID()
    private var control: WhiteControl!
    private var display: DisplaySnapshot!

    override func setUpWithError() throws {
        let root = try ExecutionEnvironment.demoDirectory()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        control = WhiteControl(store: try RecoveryStore(root: root), driver: driver, backend: backend)
        display = try XCTUnwrap(backend.displays().first)
    }

    @discardableResult
    private func runAction(_ action: WhiteAction) throws -> WhiteStatus {
        try control.perform(action, selected: display, owner: owner)
    }

    func testAutoWhiteUsesCapAndPreservesMeasuredPreset() throws {
        let initial = driver.value
        try runAction(.linear(0.7546372))
        try runAction(.save(203.24))
        try runAction(.restore)
        let plan = try XCTUnwrap(runAction(.status).auto203)
        XCTAssertEqual(plan.limit, 276.781982421875)
        XCTAssertEqual(plan.linear, 0.73342925, accuracy: 0.000001)
        let applied = try runAction(.auto203)
        XCTAssertEqual(applied.original, initial)
        XCTAssertEqual(applied.current, plan.linear)
        XCTAssertEqual(applied.preset?.linear, 0.7546372)
        XCTAssertEqual(applied.preset?.measured, 203.24)
        XCTAssertEqual(try runAction(.restore).current, initial)
    }

    func testWhiteScaleRejectsInvalidOrInconsistentReadings() throws {
        let edid = try EDID(display.registryEDID)
        let cap = 18_139_184.0
        let scale = WhiteScale(cap: cap, level: 1_024_256)
        XCTAssertNotNil(scale.estimate(current: 0.056466494, edid: edid))
        XCTAssertNil(scale.estimate(current: 0.4, edid: edid))
        for invalid in [0, -1, 200 * 65536.0, 1100 * 65536.0, Double.nan, .infinity] {
            XCTAssertNil(WhiteScale(cap: invalid, level: nil).estimate(current: 0.1, edid: edid))
        }
        for invalid in [-1, cap + 1, Double.nan, .infinity] {
            XCTAssertNil(WhiteScale(cap: cap, level: invalid).estimate(current: 0.1, edid: edid))
        }
    }

    func testPeakAloneDoesNotDetermineWhite() throws {
        let original = try EDID(display.registryEDID)
        let scale = WhiteScale(cap: 18_139_184, level: nil)
        for peak in [400.0, 600, 1000, 2000, 4000, 10000] {
            let updated = try EDID(original.preview(peak, rounding: .atLeast).data)
            XCTAssertEqual(scale.estimate(current: 0.2, edid: updated), scale.estimate(current: 0.2, edid: original))
        }
        let other = WhiteScale(cap: 400 * 65536, level: nil)
        XCTAssertNotEqual(scale.estimate(current: 0.2, edid: original), other.estimate(current: 0.2, edid: original))
        try backend.setVirtualEDID(original.preview(600).data, matching: display, authorize: {})
        XCTAssertThrowsError(try runAction(.auto203))
        XCTAssertTrue(driver.writes.isEmpty)
    }

    func testFitSaveRestoreReapply() throws {
        let original = driver.value
        XCTAssertEqual(try runAction(.fit(100)).current, original * 2.03, accuracy: 0.000001)
        let final = try runAction(.fit(202)).current
        XCTAssertEqual(try runAction(.save(203.1)).preset?.measured, 203.1)
        XCTAssertEqual(try runAction(.status).original, original)
        XCTAssertEqual(try runAction(.restore).current, original)
        XCTAssertNil(try runAction(.restore).original)
        driver.value = 0.08
        XCTAssertEqual(try runAction(.apply).current, final)
        XCTAssertEqual(try runAction(.restore).current, 0.08)
        XCTAssertEqual(driver.writes.count, 5)
        XCTAssertFalse(try control.store.hasRecoveryRecord())
    }

    func testNoWriteOnRejectedInput() throws {
        for value in [Double.nan, .infinity, 0, -5, 0.01, 100000] {
            XCTAssertThrowsError(try runAction(.fit(value)))
        }
        for value in [Float.nan, .infinity, 0, -1, 1.1] {
            XCTAssertThrowsError(try runAction(.linear(value)))
        }
        XCTAssertThrowsError(try runAction(.apply))
        XCTAssertThrowsError(try runAction(.save(0)))
        XCTAssertTrue(driver.writes.isEmpty)
        XCTAssertNil(try runAction(.status).original)
    }

    func testRestoreAfterErrorOrIgnoredSetter() throws {
        let original = driver.value
        driver.fail = true
        XCTAssertThrowsError(try runAction(.linear(0.12)))
        driver.fail = false
        driver.ignore = true
        XCTAssertThrowsError(try runAction(.restore))
        XCTAssertEqual(try runAction(.status).original, original)
        driver.ignore = false
        XCTAssertEqual(try runAction(.restore).current, original)
    }

    func testAutomaticRestoreRespectsOwnerAndOutsideChanges() throws {
        let initial = driver.value
        try runAction(.linear(0.15))
        _ = try control.perform(.restore, selected: display, owner: UUID(), automatic: true)
        XCTAssertEqual(driver.value, 0.15)
        driver.value = 0.08
        XCTAssertThrowsError(try control.perform(.restore, selected: display, owner: owner, automatic: true))
        XCTAssertEqual(driver.value, 0.08)
        XCTAssertEqual(try runAction(.restore).current, initial)
        try runAction(.linear(0.1))
        _ = try control.perform(.restore, selected: display, owner: owner, automatic: true)
        XCTAssertEqual(driver.value, initial)
        XCTAssertNil(try runAction(.status).original)
    }

    func testStaleReadingAndPendingStatus() throws {
        let demo = ExecutionEnvironment.demo(control.store.root)
        XCTAssertFalse(try demo.whiteRestoreAvailable(for: display))
        XCTAssertThrowsError(try control.perform(.fit(100), selected: display, owner: owner, expected: 0.5))
        XCTAssertThrowsError(try control.perform(.save(203), selected: display, owner: owner, expected: 0.5))
        XCTAssertTrue(driver.writes.isEmpty)
        try runAction(.linear(0.1))
        XCTAssertTrue(try demo.whiteRestoreAvailable(for: display))
        try runAction(.restore)
        XCTAssertFalse(try demo.whiteRestoreAvailable(for: display))
    }

    func testWrongConnectionAndBusyLock() throws {
        let stale = DisplaySnapshot(identity: DisplayIdentity(device: display.identity.device, connection: "other"),
                                    model: display.model, registryEDID: display.registryEDID, serviceEDID: display.serviceEDID,
                                    virtualMode: .disabled, hdr: .enabled, icc: nil, displayMode: "test", potentialEDR: 4, displayID: 1)
        XCTAssertThrowsError(try control.perform(.linear(0.2), selected: stale, owner: owner))
        let lock = try ExclusiveLock(control.store.root.appendingPathComponent("White.lock"))
        defer { withExtendedLifetime(lock) {} }
        XCTAssertThrowsError(try runAction(.linear(0.2)))
        XCTAssertTrue(driver.writes.isEmpty)
    }
}
