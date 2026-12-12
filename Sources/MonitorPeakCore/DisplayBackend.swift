import Foundation

public struct DisplayIdentity: Codable, Hashable, Sendable {
    public let device: String
    public let connection: String
    public init(device: String, connection: String) {
        self.device = device
        self.connection = connection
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

    static func agreement(_ readings: [Self]) -> Bool? {
        let values = readings.compactMap { reading -> Bool? in
            if case .value(let enabled, _) = reading { return enabled }
            return nil
        }
        let invalid = readings.contains {
            if case .invalid = $0 { return true }
            return false
        }
        return !invalid && Set(values).count == 1 ? values.first : nil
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
    public let virtualMode: Bool?
    public let hdr: HDRState
    public let icc: String?
    public let displayMode: String
    public let potentialEDR: Double
    public let displayID: UInt32?
    public let issue: String?
    public let canSetVirtualEDID: Bool
    public let diagnostics: [String]

    public init(identity: DisplayIdentity, model: String, registryEDID: Data, serviceEDID: Data,
                virtualMode: Bool?, hdr: HDRState, icc: String?, displayMode: String, potentialEDR: Double,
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
    // Revalidate identity and both reads, then check authorization immediately before writing.
    func setVirtualEDID(_ edid: Data?, matching snapshot: DisplaySnapshot,
                        authorize: () throws -> Void) throws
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
