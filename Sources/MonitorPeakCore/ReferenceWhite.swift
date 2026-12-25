import CoreGraphics
import Darwin
import Foundation

public enum WhiteAction {
    case status, auto203, linear(Float), fit(Double), save(Double), apply, restore
}

public struct WhitePreset: Codable {
    public let linear: Float
    public let measured: Double
}

// Empirical scale observed on an external HDR display. Neither property is a photometer.
public struct WhiteScale {
    let cap: Double
    let level: Double?

    func estimate(current: Float, edid: EDID) -> WhiteEstimate? {
        let limit = cap / 65536
        guard (203...EDID.nits(255)).contains(limit), (0...1).contains(current),
              let peak = edid.maximumNits, peak + 0.01 >= limit else { return nil }
        if let level {
            guard level.isFinite, (0...cap).contains(level),
                  abs(level / cap - Double(current)) <= 0.001 else { return nil }
        }
        return WhiteEstimate(limit: limit, linear: Float(203 / limit))
    }
}

public struct WhiteEstimate: Equatable {
    public let limit: Double
    public let linear: Float
}

public struct WhiteStatus {
    public let auto203: WhiteEstimate?
    public let current: Float
    public let original: Float?
    public let preset: WhitePreset?

    // A proportional correction is a trial. It does not predict the output of a tone mapper.
    public func estimate(measured: Double) throws -> Float {
        guard measured.isFinite, measured > 0 else { throw PeakError("パッチの実測値を nits で入力してください") }
        return try checkedTarget(Float(Double(current) * 203 / measured))
    }
}

private func checkedTarget(_ value: Float) throws -> Float {
    guard value.isFinite, (0.001...1).contains(value) else {
        throw PeakError("線形設定が試験範囲外です（0.001 〜 1）。数値と測定条件を確認してください")
    }
    return value
}

private struct WhiteChange: Codable {
    let original: Float
    let applied: Float
    let connection: String
    let owner: UUID
}

private struct WhiteFile: Codable {
    let device: String
    var change: WhiteChange?
    var preset: WhitePreset?
}

private func matches(_ value: Float, _ expected: Float) -> Bool {
    abs(value - expected) <= 0.00001
}

protocol WhiteDriver {
    func read(_ id: UInt32) throws -> Float
    func set(_ id: UInt32, _ level: Float) throws
}

private struct SystemWhiteDriver: WhiteDriver {
    typealias Read = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    typealias Write = @convention(c) (UInt32, Float) -> Int32
    typealias CanChange = @convention(c) (UInt32) -> Bool
    private static let framework = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LOCAL | RTLD_LAZY)
    private let canChange: CanChange
    private let getLinear: Read
    private let setLinear: Write

    init() throws {
        guard let library = Self.framework,
              let can = dlsym(library, "DisplayServicesCanChangeBrightness"),
              let get = dlsym(library, "DisplayServicesGetLinearBrightness"),
              let set = dlsym(library, "DisplayServicesSetLinearBrightness") else {
            throw PeakError("この macOS では DisplayServices の輝度調整を利用できません")
        }
        canChange = unsafeBitCast(can, to: CanChange.self)
        getLinear = unsafeBitCast(get, to: Read.self)
        setLinear = unsafeBitCast(set, to: Write.self)
    }

    private func check(_ id: UInt32) throws {
        guard id != 0, CGDisplayIsBuiltin(id) == 0, CGDisplayIsActive(id) != 0,
              CGDisplayIsInMirrorSet(id) == 0, canChange(id) else {
            throw PeakError("この画面では外付け HDR の輝度を調整できません")
        }
    }

    func read(_ id: UInt32) throws -> Float {
        try check(id)
        var value = Float.nan
        let result = getLinear(id, &value)
        guard result == 0, (0...1).contains(value) else {
            throw PeakError("線形設定を取得できません（\(result)）")
        }
        return value
    }

    func set(_ id: UInt32, _ level: Float) throws {
        try check(id)
        let result = setLinear(id, level)
        guard result == 0 else { throw PeakError("線形設定の変更に失敗しました（\(result)）") }
    }
}

private struct DemoWhiteDriver: WhiteDriver {
    let store: RecoveryStore
    var url: URL { store.root.appendingPathComponent("SyntheticWhite.json") }

    func read(_ id: UInt32) throws -> Float {
        guard let data = try store.readPrivateIfPresent(url) else { return 0.05 }
        return try JSONDecoder().decode(Float.self, from: data)
    }

    func set(_ id: UInt32, _ level: Float) throws {
        try store.write(JSONEncoder().encode(level), to: url)
    }
}

private extension RecoveryStore {
    func whiteURL(_ identity: DisplayIdentity) -> URL {
        root.appendingPathComponent("White-" + digest(Data(identity.device.utf8)) + ".json")
    }

    func readWhite(_ identity: DisplayIdentity) throws -> WhiteFile {
        guard let data = try readPrivateIfPresent(whiteURL(identity)) else { return WhiteFile(device: identity.device) }
        let file = try JSONDecoder().decode(WhiteFile.self, from: data)
        guard file.device == identity.device else { throw PeakError("基準白の保存先が一致しません") }
        return file
    }
}

public extension ExecutionEnvironment {
    func whiteRestoreAvailable(for selected: DisplaySnapshot) throws -> Bool {
        try RecoveryStore(readOnly: root).readWhite(selected.identity).change != nil
    }

    func white(_ action: WhiteAction, for selected: DisplaySnapshot, owner: UUID = UUID(),
               automatic: Bool = false, expected: Float? = nil) throws -> WhiteStatus {
        guard !selected.isBMDReceiver else { throw PeakError("BMD HDMI は基準白の調整に対応していません") }
        let store: RecoveryStore
        if case .status = action { store = try RecoveryStore(readOnly: root) }
        else { store = try RecoveryStore(root: root) }
        let driver: WhiteDriver
        if isDemo { driver = DemoWhiteDriver(store: store) }
        else { driver = try SystemWhiteDriver() }
        return try WhiteControl(store: store, driver: driver, backend: backend())
            .perform(action, selected: selected, owner: owner, automatic: automatic, expected: expected)
    }
}

struct WhiteControl {
    let store: RecoveryStore
    let driver: WhiteDriver
    let backend: DisplayBackend

    func perform(_ action: WhiteAction, selected: DisplaySnapshot, owner: UUID,
                 automatic: Bool = false, expected: Float? = nil) throws -> WhiteStatus {
        let lock: ExclusiveLock?
        if case .status = action { lock = nil }
        else { lock = try ExclusiveLock(store.root.appendingPathComponent("White.lock")) }
        defer { withExtendedLifetime(lock) {} }

        let identity = selected.identity
        let url = store.whiteURL(identity)
        let id = try checkedID(selected)
        var file = try store.readWhite(identity)
        let current = try driver.read(id)
        if let expected, !matches(current, expected) {
            throw PeakError("測定中に線形設定が変わりました。現在値を再取得したので、測り直してください")
        }
        func estimate(_ value: Float) -> WhiteEstimate? {
            guard let edid = try? EDID(selected.registryEDID) else { return nil }
            // Brightness readback can precede the corresponding IORegistry update.
            for attempt in 0..<4 {
                guard let scale = backend.whiteScale(for: selected) else { return nil }
                if let result = scale.estimate(current: value, edid: edid) { return result }
                if attempt < 3 { Thread.sleep(forTimeInterval: 0.05) }
            }
            return nil
        }
        let automaticTarget = estimate(current)
        func status(_ value: Float) -> WhiteStatus {
            WhiteStatus(auto203: automaticTarget, current: value, original: file.change?.original, preset: file.preset)
        }
        func save() throws { try store.write(JSONEncoder().encode(file), to: url) }

        let target: Float
        let restoring: Bool
        switch action {
        case .status: return status(current)
        case .restore:
            guard let change = file.change else { return status(current) }
            if automatic {
                guard change.owner == owner else { return status(current) }
                guard change.connection == identity.connection, matches(current, change.applied)
                        || matches(current, change.original) else {
                    throw PeakError("輝度が別途変更されています。必要なら「元の設定に戻す」を選択してください")
                }
            }
            guard (0...1).contains(change.original) else { throw PeakError("元の線形設定が不正です") }
            target = change.original
            restoring = true
        case .save(let measured):
            guard measured.isFinite, measured > 0 else { throw PeakError("保存する設定の実測値を入力してください") }
            file.preset = WhitePreset(linear: try checkedTarget(current), measured: measured)
            try save()
            return status(current)
        case .auto203:
            guard let automaticTarget else {
                throw PeakError("この画面では基準白の推定に必要な輝度情報を確認できません。保存値または手動調整を使ってください")
            }
            target = try checkedTarget(automaticTarget.linear)
            restoring = false
        case .linear(let value):
            target = try checkedTarget(value)
            restoring = false
        case .fit(let measured):
            target = try status(current).estimate(measured: measured)
            restoring = false
        case .apply:
            guard let preset = file.preset else { throw PeakError("この画面に保存した基準白設定がありません") }
            target = try checkedTarget(preset.linear)
            restoring = false
        }

        guard try checkedID(selected) == id, matches(try driver.read(id), current) else {
            throw PeakError("操作中に画面または輝度が変わりました。再取得してください")
        }
        if case .auto203 = action {
            let fresh = try uniqueDisplay(identity, in: backend.displays())
            guard fresh.registryEDID == selected.registryEDID, fresh.serviceEDID == fresh.registryEDID,
                  fresh.displayID == id, fresh.hdr == .enabled, estimate(current) == automaticTarget else {
                throw PeakError("画面の設定が変わりました。再取得してから簡易調整してください")
            }
        }
        if !restoring {
            if target == current { return status(current) }
            // Keep the initial value across adjustments and commit it before invoking the SPI.
            file.change = WhiteChange(original: file.change?.original ?? current, applied: target,
                                      connection: identity.connection, owner: owner)
            try save()
        }
        if current != target { try driver.set(id, target) }
        for attempt in 0..<10 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.08) }
            let value = try driver.read(id)
            if matches(value, target) {
                _ = try checkedID(selected)
                if restoring {
                    file.change = nil
                    try save()
                }
                return status(value)
            }
        }
        throw PeakError("設定値を確認できません。復帰用の値は保持しています")
    }

    private func checkedID(_ selected: DisplaySnapshot) throws -> UInt32 {
        let display = try uniqueDisplay(selected.identity, in: backend.displays())
        guard !display.isBMDReceiver, let id = display.displayID, selected.displayID == id, display.hdr == .enabled,
              display.registryEDID == display.serviceEDID, (try? EDID(display.registryEDID)) != nil else {
            throw PeakError("同じ外付け HDR 画面を確認できません。接続と HDR 設定を確認してください")
        }
        return id
    }
}
