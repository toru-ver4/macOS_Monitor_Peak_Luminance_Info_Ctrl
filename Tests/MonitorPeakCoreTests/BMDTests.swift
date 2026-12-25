import XCTest
@testable import MonitorPeakCore

final class BMDTests: XCTestCase {
    func testRequiresEveryIdentityCheckAndTwoMatchingReads() throws {
        let port = UUID()
        let hash = BMDReceiver.originalHash
        func identify(vendor: UInt32 = 2468, product: UInt32 = 0, serial: UInt32 = 1,
                      name: String? = "BMD HDMI", main: Bool = false,
                      uuid: UUID? = port, registered: UUID? = port,
                      registry: String? = hash, service: String? = hash) -> BMDReceiver? {
            BMDReceiver.identify(vendor: vendor, product: product, serial: serial, name: name,
                                 main: main, uuid: uuid, registered: registered,
                                 registryHash: registry, serviceHash: service)
        }
        XCTAssertEqual(identify(), .original)
        for revised in BMDReceiver.replacements.values {
            XCTAssertEqual(identify(registry: revised, service: revised), .overridden)
            XCTAssertNil(identify(service: revised))
        }
        XCTAssertNil(identify(main: true))
        XCTAssertNil(identify(vendor: 1))
        XCTAssertNil(identify(product: 1))
        XCTAssertNil(identify(serial: 2))
        XCTAssertNil(identify(name: "Other HDMI"))
        XCTAssertNil(identify(uuid: UUID()))
        XCTAssertNil(identify(registered: nil))
        XCTAssertNil(identify(uuid: nil, registered: nil))
        XCTAssertNil(identify(registry: nil, service: nil))
        XCTAssertNil(identify(registry: "unknown", service: "unknown"))
    }

    func testPortRegistrationIsPrivateAndLockedDuringSessions() throws {
        let root = try ExecutionEnvironment.demoDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecoveryStore(root: root)
        let port = UUID()
        XCTAssertNil(try store.bmdPort())
        try store.setBMDPort(port)
        try store.setBMDPort(port)
        XCTAssertEqual(try RecoveryStore(readOnly: root).bmdPort(), port)
        XCTAssertThrowsError(try store.setBMDPort(UUID()))
        try withExtendedLifetime(store.lock()) {
            XCTAssertThrowsError(try store.setBMDPort(nil))
        }
        let identity = DisplayIdentity(device: "test", connection: "test")
        try store.save(RecoveryRecord(token: UUID(), boot: "boot", identity: identity,
                                      original: "a", replacement: "b", icc: nil, displayMode: "4K"))
        XCTAssertThrowsError(try store.setBMDPort(nil))
        XCTAssertEqual(try store.bmdPort(), port)
        try store.clear()
        let file = root.appendingPathComponent("BMDPort.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertThrowsError(try store.bmdPort())
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try store.write(Data("broken".utf8), to: file)
        XCTAssertThrowsError(try store.bmdPort())
        try store.setBMDPort(nil)
        XCTAssertNil(try store.bmdPort())
    }

    func testReceiverCannotUseWhiteOrStartOnAnOverride() throws {
        let backend = DemoBackend()
        var display = try XCTUnwrap(backend.displays().first)
        display.receiver = .overridden
        XCTAssertThrowsError(try originalEDID(display))
        XCTAssertThrowsError(try ExecutionEnvironment.live.white(.status, for: display))
        display.receiver = .original
        XCTAssertThrowsError(try originalEDID(display)) // Valid but unrelated EDID.
    }
}
