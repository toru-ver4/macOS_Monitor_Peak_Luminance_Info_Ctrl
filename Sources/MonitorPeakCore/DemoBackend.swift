import Foundation

public final class DemoBackend: DisplayBackend {
    private let file: URL?
    private var state: Data?
    private static let identity = DisplayIdentity(device: "synthetic-device", connection: "synthetic-connection")
    public static let original: Data = {
        var base = [UInt8](repeating: 0, count: 128)
        base.replaceSubrange(0..<8, with: [0, 255, 255, 255, 255, 255, 255, 0])
        base[126] = 1
        var cta = [UInt8](repeating: 0, count: 128)
        cta.replaceSubrange(0..<11, with: [2, 3, 11, 0, 0xe6, 6, 4, 1, 138, 79, 30])
        base[127] = 0 &- base.reduce(UInt8(0), &+)
        cta[127] = 0 &- cta.reduce(UInt8(0), &+)
        return Data(base + cta)
    }()

    public init(root: URL? = nil) {
        file = root?.appendingPathComponent("SyntheticOverride.bin")
    }

    public func whiteScale(for display: DisplaySnapshot) -> WhiteScale? {
        WhiteScale(cap: 18_139_184, level: nil)
    }

    public func displays() throws -> [DisplaySnapshot] {
        let current: Data?
        if let file {
            do { current = try Data(contentsOf: file) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { current = nil }
        } else {
            current = state
        }
        return [DisplaySnapshot(identity: Self.identity, model: "デモ HDR ディスプレイ",
                                registryEDID: current ?? Self.original, serviceEDID: current ?? Self.original,
                                virtualMode: current == nil ? .disabled : .enabled, hdr: .enabled, icc: "synthetic",
                                displayMode: "3840×2160 @ 60 Hz", potentialEDR: 4, displayID: 1,
                                diagnostics: [
                                    "合成 IORegistry と AV の EDID は一致",
                                    "合成 VirtualEDIDMode = \(current == nil ? 0 : 1)",
                                    "HDR 情報源 合成データ"
                                ])]
    }

    public func setVirtualEDID(_ edid: Data?, matching snapshot: DisplaySnapshot,
                               authorize: () throws -> Void) throws {
        let live = try uniqueDisplay(snapshot.identity, in: displays())
        guard live.registryEDID == snapshot.registryEDID, live.virtualMode == snapshot.virtualMode else {
            throw PeakError("デモの現在値が変わりました")
        }
        try authorize()
        if let file {
            if let edid { try edid.write(to: file, options: .atomic) }
            else { try FileManager.default.removeItem(at: file) }
        } else {
            state = edid
        }
    }
}
