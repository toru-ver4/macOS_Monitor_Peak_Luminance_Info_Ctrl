import Foundation

public struct DisplayIdentity: Codable, Hashable, Sendable {
    public let device: String
    public let connection: String
    public init(device: String, connection: String) {
        self.device = device
        self.connection = connection
    }
}

public struct DisplaySnapshot: Sendable {
    public let identity: DisplayIdentity
    public let model: String
    public let registryEDID: Data
    public let serviceEDID: Data
    public let virtualMode: Bool
    public let hdrEnabled: Bool
    public let icc: String?
    public let displayMode: String
    public let potentialEDR: Double

    public init(identity: DisplayIdentity, model: String, registryEDID: Data, serviceEDID: Data,
                virtualMode: Bool, hdrEnabled: Bool, icc: String?, displayMode: String, potentialEDR: Double) {
        self.identity = identity
        self.model = model
        self.registryEDID = registryEDID
        self.serviceEDID = serviceEDID
        self.virtualMode = virtualMode
        self.hdrEnabled = hdrEnabled
        self.icc = icc
        self.displayMode = displayMode
        self.potentialEDR = potentialEDR
    }
}

public protocol DisplayBackend: AnyObject {
    func displays() throws -> [DisplaySnapshot]
    // Implementations revalidate identity and both reads at the write boundary.
    func setVirtualEDID(_ edid: Data?, matching snapshot: DisplaySnapshot) throws
}
