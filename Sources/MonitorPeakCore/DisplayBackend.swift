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
