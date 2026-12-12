import AppKit
import ColorSync
import Darwin
import IOKit

public final class MacDisplayBackend: DisplayBackend {
    private typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias Copy = @convention(c) (CFTypeRef, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn
    private typealias SetMode = @convention(c) (CFTypeRef, UInt32, CFData?) -> IOReturn

    private let library: UnsafeMutableRawPointer
    private let create: Create
    private let copy: Copy
    private let set: SetMode

    public init() throws {
        #if arch(arm64)
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LOCAL | RTLD_NOW) else {
            throw PeakError("IOKit を読み込めません")
        }
        guard let createSymbol = dlsym(handle, "IOAVServiceCreateWithService"),
              let copySymbol = dlsym(handle, "IOAVServiceCopyEDID"),
              let setSymbol = dlsym(handle, "IOAVServiceSetVirtualEDIDMode") else {
            dlclose(handle)
            throw PeakError("必要な非公開 IOKit シンボルがありません")
        }
        library = handle
        create = unsafeBitCast(createSymbol, to: Create.self)
        copy = unsafeBitCast(copySymbol, to: Copy.self)
        set = unsafeBitCast(setSymbol, to: SetMode.self)
        #else
        throw PeakError("Apple Silicon ネイティブ実行が必要です")
        #endif
    }

    deinit { dlclose(library) }

    private struct Device: Hashable {
        let vendor: UInt32
        let product: UInt32
        let serial: UInt32

        init(display: CGDirectDisplayID) {
            vendor = CGDisplayVendorNumber(display)
            product = CGDisplayModelNumber(display)
            serial = CGDisplaySerialNumber(display)
        }

        init?(edid: Data) {
            let bytes = Array(edid.prefix(16))
            guard bytes.count == 16, bytes.prefix(8).elementsEqual([0, 255, 255, 255, 255, 255, 255, 0]) else { return nil }
            vendor = UInt32(bytes[8]) << 8 | UInt32(bytes[9])
            product = UInt32(bytes[11]) << 8 | UInt32(bytes[10])
            serial = UInt32(bytes[15]) << 24 | UInt32(bytes[14]) << 16 | UInt32(bytes[13]) << 8 | UInt32(bytes[12])
        }

        var valid: Bool { vendor != 0 && product != 0 && serial != 0 && serial != UInt32.max }
    }

    private struct RegistryRead {
        let edid: Data
        let mode: Bool?
        let path: String
        let eotf: Int?
    }

    private struct AVRead {
        let service: CFTypeRef
        let registryID: UInt64
        let edid: Data
        let mode: Bool?
        let path: String
    }

    private func property(_ node: io_registry_entry_t, _ key: String) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(node, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private func registryPath(_ node: io_registry_entry_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard IORegistryEntryGetPath(node, kIOServicePlane, &buffer) == KERN_SUCCESS else { return nil }
        return String(cString: buffer)
    }

    private func virtualMode(_ node: io_registry_entry_t) -> Bool? {
        guard let value = property(node, "VirtualEDIDMode") as? NSNumber, [0, 1].contains(value.doubleValue) else { return nil }
        return value.intValue == 1
    }

    private func registryReads() throws -> [RegistryRead] {
        var iterator: io_iterator_t = 0
        guard IORegistryCreateIterator(kIOMainPortDefault, kIOServicePlane,
                                       IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else {
            throw PeakError("IORegistry を列挙できません")
        }
        defer { IOObjectRelease(iterator) }
        var result: [RegistryRead] = []
        while case let node = IOIteratorNext(iterator), node != 0 {
            defer { IOObjectRelease(node) }
            guard let edid = (property(node, "EDID") ?? property(node, "IODisplayEDID")) as? Data,
                  let path = registryPath(node) else { continue }
            let link = property(node, "LinkDescription") as? [String: Any]
            result.append(RegistryRead(edid: edid, mode: virtualMode(node), path: path,
                                       eotf: (link?["EOTF"] as? NSNumber)?.intValue))
        }
        return result
    }

    private func avReads() throws -> [AVRead] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"),
                                           &iterator) == KERN_SUCCESS else {
            throw PeakError("外付け AV サービスを列挙できません")
        }
        defer { IOObjectRelease(iterator) }
        var result: [AVRead] = []
        while case let node = IOIteratorNext(iterator), node != 0 {
            defer { IOObjectRelease(node) }
            guard property(node, "Location") as? String == "External",
                  let path = registryPath(node),
                  let service = create(kCFAllocatorDefault, node)?.takeRetainedValue() else { continue }
            var registryID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(node, &registryID) == KERN_SUCCESS, registryID != 0 else { continue }
            var data: Unmanaged<CFData>?
            let code = copy(service, &data)
            let read = data?.takeRetainedValue()
            guard code == KERN_SUCCESS, let read else { continue }
            result.append(AVRead(service: service, registryID: registryID, edid: read as Data,
                                 mode: virtualMode(node), path: path))
        }
        return result
    }

    private func candidates() throws -> [(DisplaySnapshot, CFTypeRef)] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else {
            throw PeakError("画面を列挙できません")
        }
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else {
            throw PeakError("画面一覧が変化しました")
        }
        let displays = ids.prefix(Int(count))
        let av = try avReads()
        let registry = try registryReads()
        let screens = NSScreen.screens
        return displays.compactMap { id -> (DisplaySnapshot, CFTypeRef)? in
            guard CGDisplayIsBuiltin(id) == 0, CGDisplayIsInMirrorSet(id) == 0, CGDisplayIsActive(id) != 0 else { return nil }
            let device = Device(display: id)
            guard device.valid, displays.filter({ Device(display: $0) == device }).count == 1 else { return nil }
            let possibleAV = av.filter { Device(edid: $0.edid) == device }
            let possibleRegistry = registry.filter { Device(edid: $0.edid) == device }
            guard possibleAV.count == 1, let service = possibleAV.first, possibleRegistry.count == 1,
                  let io = possibleRegistry.first,
                  let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                  let displayUUID = CFUUIDCreateString(kCFAllocatorDefault, uuid) as String?,
                  let screen = screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }),
                  let mode = CGDisplayCopyDisplayMode(id) else { return nil }

            // Distinct CoreGraphics, AV and registry identities must all stay unique.
            let individual = "\(device.vendor):\(device.product):\(device.serial)"
            let connection = "\(displayUUID)|\(service.registryID)|\(service.path)|\(io.path)"
            let modeValues = Set([service.mode, io.mode].compactMap { $0 })
            let potential = screen.maximumPotentialExtendedDynamicRangeColorComponentValue
            let icc = Self.observeICC(id, uuid: uuid)
            let eotf = io.eotf ?? Self.savedEOTF(displayUUID)
            let snapshot = DisplaySnapshot(
                identity: DisplayIdentity(device: digest(Data(individual.utf8)), connection: digest(Data(connection.utf8))),
                model: screen.localizedName, registryEDID: io.edid, serviceEDID: service.edid,
                virtualMode: modeValues == [true], hdrEnabled: eotf == 2 && potential > 1,
                icc: icc, displayMode: "\(mode.pixelWidth)×\(mode.pixelHeight) @ \(mode.refreshRate) Hz",
                potentialEDR: potential, virtualModeKnown: modeValues.count == 1)
            return (snapshot, service.service)
        }
    }

    private static func observeICC(_ id: CGDirectDisplayID, uuid: CFUUID) -> String? {
        let colorSpace: CGColorSpace? = CGDisplayCopyColorSpace(id)
        let profile = colorSpace?.copyICCData().map { digest($0 as Data) }
        let info = ColorSyncDeviceCopyDeviceInfo(kColorSyncDisplayDeviceClass.takeUnretainedValue(), uuid)?
            .takeRetainedValue() as NSDictionary?
        guard info != nil || profile != nil else { return nil }
        let customProfiles = kColorSyncCustomProfiles.takeUnretainedValue() as String
        let defaultProfile = kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String
        let infoAssignment = info.map {
            let custom = $0[customProfiles] as? [String: Any] ?? [:]
            let selected = custom.keys.sorted().map { key in "\(key)=\(String(describing: custom[key]))" }
            return [String(describing: $0[defaultProfile])] + selected
        }
        let assignment = infoAssignment.map { digest(Data($0.joined(separator: "|").utf8)) } ?? "unknown"
        return assignment + "|" + (profile ?? "unknown")
    }

    private static func savedEOTF(_ uuid: String) -> Int? {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/ByHost")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let values = files.filter { $0.lastPathComponent.hasPrefix("com.apple.windowserver.displays.") && $0.pathExtension == "plist" }
            .flatMap { file -> [Int] in
                guard let data = try? Data(contentsOf: file),
                      let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                      let sets = plist["DisplaySets"] as? [String: Any],
                      let configs = sets["Configs"] as? [[String: Any]] else { return [] }
                return configs.flatMap {
                    ($0["DisplayConfig"] as? [[String: Any]] ?? []).compactMap {
                        guard ($0["UUID"] as? String)?.lowercased() == uuid.lowercased(),
                              let link = $0["LinkDescription"] as? [String: Any] else { return nil }
                        return (link["EOTF"] as? NSNumber)?.intValue
                    }
                }
            }
        return Set(values).count == 1 ? values.first : nil
    }

    public func displays() throws -> [DisplaySnapshot] { try candidates().map(\.0) }

    public func setVirtualEDID(_ edid: Data?, matching snapshot: DisplaySnapshot) throws {
        let values = try candidates()
        let match = try uniqueDisplay(snapshot.identity, in: values.map(\.0))
        guard let service = values.first(where: { $0.0.identity == match.identity })?.1,
              match.virtualModeKnown, match.virtualMode == snapshot.virtualMode,
              match.registryEDID == snapshot.registryEDID, match.serviceEDID == snapshot.serviceEDID else {
            throw PeakError("IOKit 呼び出し直前に対象が変化しました")
        }
        if let edid {
            let original = try originalEDID(match)
            let target = try EDID(edid)
            guard edid != original.data, try original.preview(EDID.nits(target.maximumCode)).data == edid else {
                throw PeakError("許可されていない EDID 差分です")
            }
        } else {
            guard match.virtualMode else { throw PeakError("解除できる仮想モードがありません") }
        }
        let result = set(service, edid == nil ? 0 : 1, edid.map { $0 as CFData })
        guard result == KERN_SUCCESS else { throw PeakError("仮想 EDID の変更に失敗しました (IOReturn \(result))") }
    }
}
