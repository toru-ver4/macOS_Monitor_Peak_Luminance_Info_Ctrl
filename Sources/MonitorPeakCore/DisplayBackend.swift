import Foundation

public struct DisplayIdentity: Codable, Hashable, Sendable {
    public let device: String
    public let connection: String
    public init(device: String, connection: String) {
        self.device = device
        self.connection = connection
    }
}

public enum VirtualModeState: Sendable, Equatable {
    case enabled, disabled, missing, invalid

    public var description: String {
        switch self {
        case .enabled: return "有効"
        case .disabled: return "無効"
        case .missing: return "不明（EDID の一致で判定）"
        case .invalid: return "判定不可（値が不正または矛盾）"
        }
    }

    // Missing flags are usable only for sessions started without them.
    func matches(applied: Bool, allowMissing: Bool) -> Bool {
        switch self {
        case .enabled: return applied
        case .disabled: return !applied
        case .missing: return allowMissing
        case .invalid: return false
        }
    }
}

public enum VirtualModeReading: Sendable, Equatable {
    case missing
    case value(Bool, type: String)
    case invalid(type: String)

    var description: String {
        switch self {
        case .missing: return "キーなし"
        case .value(let enabled, let type): return "\(type) = \(enabled ? 1 : 0)"
        case .invalid(let type): return "\(type)（値を判定できません）"
        }
    }

    static func agreement(_ readings: [Self]) -> VirtualModeState {
        guard readings.count == 2 else { return .invalid }
        var state = VirtualModeState.missing
        for reading in readings {
            switch reading {
            case .missing: continue
            case .invalid: return .invalid
            case .value(let enabled, _):
                let next: VirtualModeState = enabled ? .enabled : .disabled
                guard state == .missing || state == next else { return .invalid }
                state = next
            }
        }
        return state
    }
}

public enum HDRState: String, Sendable {
    case enabled = "有効"
    case off = "オフ"
    case unknown = "対応情報または有効状態を確認できません"
}

public struct DisplaySnapshot: Sendable {
    public let identity: DisplayIdentity
    public let model: String
    public let registryEDID: Data
    public let serviceEDID: Data
    public let virtualMode: VirtualModeState
    public let hdr: HDRState
    public let icc: String?
    public let displayMode: String
    public let potentialEDR: Double
    public let displayID: UInt32?
    public let issue: String?
    public let canSetVirtualEDID: Bool
    public let diagnostics: [String]
    var receiver: BMDReceiver?

    public init(identity: DisplayIdentity, model: String, registryEDID: Data, serviceEDID: Data,
                virtualMode: VirtualModeState, hdr: HDRState, icc: String?, displayMode: String, potentialEDR: Double,
                displayID: UInt32? = nil, issue: String? = nil, canSetVirtualEDID: Bool = true,
                diagnostics: [String] = []) {
        self.identity = identity
        self.model = model
        self.registryEDID = registryEDID
        self.serviceEDID = serviceEDID
        self.virtualMode = virtualMode
        self.hdr = hdr
        self.icc = icc
        self.displayMode = displayMode
        self.potentialEDR = potentialEDR
        self.displayID = displayID
        self.issue = issue
        self.canSetVirtualEDID = canSetVirtualEDID
        self.diagnostics = diagnostics
    }
}

public protocol DisplayBackend: AnyObject {
    func displays() throws -> [DisplaySnapshot]
    func samplePotentialEDR(for display: DisplaySnapshot) -> Double?
    func whiteScale(for display: DisplaySnapshot) -> WhiteScale?
    // Revalidate identity and both reads, then check authorization immediately before writing.
    func setVirtualEDID(_ edid: Data?, matching snapshot: DisplaySnapshot,
                        authorize: () throws -> Void) throws
}

public extension DisplayBackend {
    func whiteScale(for display: DisplaySnapshot) -> WhiteScale? { nil }

    func samplePotentialEDR(for display: DisplaySnapshot) -> Double? {
        display.potentialEDR.isFinite ? display.potentialEDR : nil
    }
}

public extension DisplaySnapshot {
    var selectionID: String {
        let key = identity.connection.isEmpty ? "unmatched|\(displayID ?? 0)" : identity.device + "|" + identity.connection
        return String(digest(Data(key.utf8)).prefix(16))
    }
}

public func selectDisplay(_ selection: String?, in displays: [DisplaySnapshot]) throws -> DisplaySnapshot {
    guard !displays.isEmpty else { throw PeakError("外付けディスプレイがありません") }
    let matches = selection.map { id in displays.filter { $0.selectionID == id } } ?? displays
    guard matches.count == 1, let screen = matches.first else {
        throw PeakError("list の結果から --display ID で外付けディスプレイを 1 台選んでください")
    }
    return screen
}

// Product 0 / serial 1 is not a unique device ID. Restrict this exception to the
// receiver EDID and the five exact variants verified in the HDMI capture tests.
enum BMDReceiver: Equatable, Sendable {
    case original, overridden

    static let originalHash = "73710a15197255c15a15d7387a45f3a7894e377af6069c9f5208e70bb9024990"
    static let replacements: [UInt8: String] = [
        96:  "ec8ec08683f74fd72f184886f0f1cd6c9a1a23ad1008a5d7966f34bc9edf60df",
        128: "cbd1d70428136919dbcaecc8f7ee80fda14d4f1e1d70df6aa2e3868cef0f16fc",
        192: "dbfcb4d0233562a447e97d3fa189c4b1c4c202851bb931ee27e7a3ddf445baeb",
        224: "cf89ca230ebda96ea28fec3dbf7835d5ec35a1985b8e9bcf65bc89f3cf0c1398",
        245: "dcaee5c0182c161569de6eaab06bc6a6bc4ddde98d78250cf896bc60dad0c697"
    ]

    static func identify(vendor: UInt32, product: UInt32, serial: UInt32, name: String?,
                         main: Bool, uuid: UUID?, registered: UUID?,
                         registryHash: String?, serviceHash: String?) -> Self? {
        guard vendor == 2468, product == 0, serial == 1, name == "BMD HDMI",
              !main, let uuid, uuid == registered,
              let registryHash, registryHash == serviceHash else { return nil }
        if registryHash == originalHash { return .original }
        return replacements.values.contains(registryHash) ? .overridden : nil
    }
}

public extension DisplaySnapshot {
    var isBMDReceiver: Bool { receiver != nil }
    static let bmdPresets = [400, 800, 3200, 6400, 10000]

    func peakPreview(_ requested: Double, mode: SessionMode, rounding: EDID.PeakRounding = .nearestCode) throws -> PeakPreview {
        let original = try originalEDID(self)
        let result = try original.preview(requested, rounding: rounding)
        if isBMDReceiver {
            guard mode == .temporary else { throw PeakError("BMD HDMI は一時適用専用です") }
            guard Self.bmdPresets.contains(where: { Double($0) == requested }) || requested == result.encoded,
                  BMDReceiver.replacements[result.code] == digest(result.data) else {
                throw PeakError("BMD HDMI は 400 / 800 / 3200 / 6400 / 10000 nits のみ対応します")
            }
        }
        return result
    }
}
