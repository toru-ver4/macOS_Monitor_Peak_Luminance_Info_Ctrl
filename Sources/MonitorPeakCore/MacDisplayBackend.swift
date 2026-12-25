import AppKit
import ColorSync
import Darwin
import IOKit

public final class MacDisplayBackend: DisplayBackend {
    private typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias Copy = @convention(c) (CFTypeRef, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn
    private typealias SetMode = @convention(c) (CFTypeRef, UInt32, CFData?) -> IOReturn

    private let library: UnsafeMutableRawPointer
    private let create: Create?
    private let copy: Copy?
    private let set: SetMode?

    public init() throws {
        #if arch(arm64)
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LOCAL | RTLD_NOW) else {
            throw PeakError("IOKit を読み込めません")
        }
        library = handle
        create = dlsym(handle, "IOAVServiceCreateWithService").map { unsafeBitCast($0, to: Create.self) }
        copy = dlsym(handle, "IOAVServiceCopyEDID").map { unsafeBitCast($0, to: Copy.self) }
        set = dlsym(handle, "IOAVServiceSetVirtualEDIDMode").map { unsafeBitCast($0, to: SetMode.self) }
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
        let mode: VirtualModeReading
        let path: String
        let eotf: Int?
        let registryID: UInt64?
    }

    private struct AVRead {
        let service: CFTypeRef
        let registryID: UInt64
        let edid: Data
        let mode: VirtualModeReading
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

    private func virtualMode(_ node: io_registry_entry_t) -> VirtualModeReading {
        guard let value = property(node, "VirtualEDIDMode") else { return .missing }
        let typeID = CFGetTypeID(value)
        let type = (CFCopyTypeIDDescription(typeID) as String?) ?? "CFType \(typeID)"
        guard typeID == CFNumberGetTypeID(), let number = value as? NSNumber,
              [0, 1].contains(number.doubleValue) else { return .invalid(type: type) }
        return .value(number.doubleValue == 1, type: type)
    }

    private func registryEntryID(_ node: io_registry_entry_t) -> UInt64? {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(node, &id) == KERN_SUCCESS && id != 0 ? id : nil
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
                                       eotf: (link?["EOTF"] as? NSNumber)?.intValue, registryID: registryEntryID(node)))
        }
        return result
    }

    private func avReads() throws -> (reads: [AVRead], unreadable: [String]) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"),
                                           &iterator) == KERN_SUCCESS else {
            throw PeakError("外付け AV サービスを列挙できません")
        }
        defer { IOObjectRelease(iterator) }
        var result: [AVRead] = []
        var unreadable: [String] = []
        while case let node = IOIteratorNext(iterator), node != 0 {
            defer { IOObjectRelease(node) }
            guard property(node, "Location") as? String == "External" else { continue }
            let mode = virtualMode(node)
            guard let create, let copy, let path = registryPath(node), let id = registryEntryID(node),
                  let service = create(kCFAllocatorDefault, node)?.takeRetainedValue() else {
                unreadable.append("未照合の DCPAVServiceProxy の VirtualEDIDMode \(mode.description)、AV サービス取得不可")
                continue
            }
            var data: Unmanaged<CFData>?
            let code = copy(service, &data)
            let read = data?.takeRetainedValue()
            guard code == KERN_SUCCESS, let read else {
                unreadable.append("未照合の DCPAVServiceProxy の VirtualEDIDMode \(mode.description)、EDID 取得不可 (IOReturn \(code))")
                continue
            }
            result.append(AVRead(service: service, registryID: id, edid: read as Data, mode: mode, path: path))
        }
        return (result, unreadable)
    }

    private func candidates() throws -> [(snapshot: DisplaySnapshot, service: CFTypeRef?)] {
        // Query into a fixed-size buffer and fail closed if the list might have been truncated.
        var ids = [CGDirectDisplayID](repeating: 0, count: 64)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success,
              count < ids.count else { throw PeakError("画面一覧を完全に列挙できません") }
        let displays = ids.prefix(Int(count))
        let external = displays.filter { CGDisplayIsBuiltin($0) == 0 }
        guard !external.isEmpty else { return [] }
        let avResult = Result { try avReads() }
        let registryResult = Result { try registryReads() }
        let av = try? avResult.get()
        let registry = (try? registryResult.get()) ?? []
        let screens = NSScreen.screens
        return external.map { id in
            let device = Device(display: id)
            let individual = "\(device.vendor):\(device.product):\(device.serial)"
            let possibleAV = av?.reads.filter { Device(edid: $0.edid) == device } ?? []
            let possibleRegistry = registry.filter { Device(edid: $0.edid) == device }
            let service = possibleAV.count == 1 ? possibleAV.first : nil
            let io = possibleRegistry.count == 1 ? possibleRegistry.first : nil
            let graphicsMatches = displays.filter { Device(display: $0) == device }.count
            let screen = screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
            }
            let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
            let displayUUID = uuid.map { CFUUIDCreateString(kCFAllocatorDefault, $0) as String? } ?? nil
            let mode = CGDisplayCopyDisplayMode(id)
            let potential = screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 0
            let linkEOTF = io?.eotf
            let saved = linkEOTF == nil ? displayUUID.flatMap(Self.savedEOTF) : nil
            let eotf = linkEOTF ?? saved
            let hdr: HDRState = eotf == 2 && potential > 1 ? .enabled : (eotf == 0 ? .off : .unknown)
            let hdrSource = linkEOTF != nil ? "IORegistry LinkDescription" :
                (saved != nil ? "WindowServer の保存設定" : "取得不可")
            var diagnostics = [
                "個体の照合候補 CoreGraphics \(graphicsMatches)、IORegistry \(possibleRegistry.count)、AV \(possibleAV.count)",
                "HDR 情報源 \(hdrSource)、EOTF \(eotf.map(String.init) ?? "不明")",
                "変更用 SPI シンボル \(set == nil ? "なし" : "あり")"
            ]
            diagnostics += possibleRegistry.enumerated().map { index, read in
                "IORegistry #\(index + 1) の VirtualEDIDMode \(read.mode.description)"
            }
            diagnostics += possibleAV.enumerated().map { index, read in
                "DCPAVServiceProxy #\(index + 1) の VirtualEDIDMode \(read.mode.description)"
            }
            if let av { diagnostics += av.unreadable }
            if case .failure(let error) = avResult { diagnostics.append(error.localizedDescription) }
            if case .failure(let error) = registryResult { diagnostics.append(error.localizedDescription) }
            if let io, let service {
                diagnostics.append("二経路の EDID \(io.edid == service.edid ? "一致" : "不一致")")
            } else {
                diagnostics.append("二経路の EDID を照合できません")
            }

            let bmdHDMI = screen?.localizedName == "BMD HDMI"
            var receiver: BMDReceiver?
            var deviceID = device.valid ? digest(Data(individual.utf8)) : ""
            var receiverIssue = bmdHDMI ? "検証済みの BMD HDMI の機器情報と一致しません"
                : "製品 ID が 0 のため個体を照合できません。保存済み EDID は preview-file で確認できます"
            if device.product == 0, device.vendor == 2468, let displayUUID,
               let port = UUID(uuidString: displayUUID) {
                do {
                    let registered = try RecoveryStore(readOnly: RecoveryStore.standardRoot).bmdPort()
                    receiver = BMDReceiver.identify(
                        vendor: device.vendor, product: device.product, serial: device.serial,
                        name: screen?.localizedName, main: CGDisplayIsMain(id) != 0,
                        uuid: port, registered: registered,
                        registryHash: io.map { digest($0.edid) }, serviceHash: service.map { digest($0.edid) })
                    if let receiver {
                        deviceID = digest(Data("BMD|\(individual)|\(port.uuidString)".utf8))
                        diagnostics.append(receiver == .original ? "BMD 登録先と元 EDID が一致" : "BMD 登録先と検証済みの変更後 EDID が一致")
                    } else {
                        if CGDisplayIsMain(id) != 0 {
                            receiverIssue = "BMD HDMI をメイン画面から外してください"
                        } else if let registered, registered != port {
                            receiverIssue = "登録した BMD HDMI の接続先と異なります"
                        } else if registered == nil, graphicsMatches == 1,
                           CGDisplayIsInMirrorSet(id) == 0, CGDisplayIsActive(id) != 0,
                           device.serial == 1, bmdHDMI,
                           let io, io.edid == service?.edid, digest(io.edid) == BMDReceiver.originalHash {
                            receiverIssue = "BMD HDMI は未登録です。diagnose で接続先を確認してください"
                            diagnostics.append("この接続先を登録する場合は monitor-peak bmd-register \(port.uuidString)")
                        }
                    }
                } catch { receiverIssue = "BMD の登録情報を読み取れません。\(error.localizedDescription)" }
            }

            let issue: String?
            if CGDisplayIsInMirrorSet(id) != 0 || CGDisplayIsActive(id) == 0 {
                issue = "ミラーリング中または非アクティブの画面です"
            } else if (device.product == 0 || bmdHDMI) && receiver == nil {
                issue = receiverIssue
            } else if (!device.valid && receiver == nil) || graphicsMatches != 1 {
                issue = "外付けディスプレイの個体を一意に照合できません"
            } else if service == nil || io?.registryID == nil || displayUUID == nil || screen == nil || mode == nil {
                issue = "個体・接続と二経路の EDID を一意に照合できません"
            } else {
                issue = nil
            }
            let connection: String
            if let displayUUID, let service, let io, let registryID = io.registryID, issue == nil {
                connection = digest(Data("\(id)|\(displayUUID)|\(service.registryID)|\(service.path)|\(registryID)|\(io.path)".utf8))
            } else {
                connection = ""
            }
            let readings = [io?.mode, service?.mode].compactMap { $0 }
            var snapshot = DisplaySnapshot(
                identity: DisplayIdentity(device: deviceID, connection: connection),
                model: screen?.localizedName ?? "外付けディスプレイ",
                registryEDID: io?.edid ?? Data(), serviceEDID: service?.edid ?? Data(),
                virtualMode: VirtualModeReading.agreement(readings), hdr: hdr,
                icc: issue == nil ? uuid.flatMap { Self.observeICC(id, uuid: $0) } : nil,
                displayMode: mode.map { "\($0.pixelWidth)×\($0.pixelHeight) @ \($0.refreshRate) Hz" } ?? "不明",
                potentialEDR: potential, displayID: id, issue: issue, canSetVirtualEDID: set != nil,
                diagnostics: diagnostics)
            snapshot.receiver = issue == nil ? receiver : nil
            return (snapshot, service?.service)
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

    // The brightness attributes belong to AppleCLCD2, not the DisplayPort EDID node.
    // Never match by enumeration order, model name or peak alone.
    public func whiteScale(for display: DisplaySnapshot) -> WhiteScale? {
        guard let id = display.displayID, CGDisplayIsBuiltin(id) == 0 else { return nil }
        let device = Device(display: id)
        guard device.valid, Device(edid: display.registryEDID) == device else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleCLCD2"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var result: WhiteScale?
        while case let node = IOIteratorNext(iterator), node != 0 {
            defer { IOObjectRelease(node) }
            guard let attrs = property(node, "DisplayAttributes") as? [String: Any],
                  let product = attrs["ProductAttributes"] as? [String: Any],
                  (product["LegacyManufacturerID"] as? NSNumber)?.uint32Value == device.vendor,
                  (product["ProductID"] as? NSNumber)?.uint32Value == device.product,
                  (product["SerialNumber"] as? NSNumber)?.uint32Value == device.serial else { continue }
            guard result == nil, let cap = property(node, "BLNitsCap") as? NSNumber,
                  let level = property(node, "IOMFBBrightnessLevel") as? NSNumber else { return nil }
            result = WhiteScale(cap: cap.doubleValue, level: level.doubleValue)
        }
        return result
    }

    public func displays() throws -> [DisplaySnapshot] { try candidates().map(\.0) }

    // NSScreen in the long-lived worker can retain pre-override headroom.
    // Use a fresh process only at transitions, never for the polling loop.
    public func samplePotentialEDR(for display: DisplaySnapshot) -> Double? {
        guard let executable = Bundle.main.executableURL else { return nil }
        let probe = Process()
        let output = Pipe()
        let done = DispatchSemaphore(value: 0)
        probe.executableURL = executable
        probe.arguments = ["--monitor-edr", display.selectionID]
        probe.standardInput = FileHandle.nullDevice
        probe.standardOutput = output
        probe.standardError = FileHandle.nullDevice
        probe.terminationHandler = { _ in done.signal() }
        do { try probe.run() } catch { return nil }
        guard done.wait(timeout: .now() + 1.5) == .success else {
            if probe.isRunning { probe.terminate() }
            return nil
        }
        guard probe.terminationStatus == 0,
              let data = try? output.fileHandleForReading.read(upToCount: 128),
              let line = String(data: data, encoding: .utf8),
              case let fields = line.split(whereSeparator: \.isWhitespace), fields.count == 2,
              fields[0] == digest(display.registryEDID), let result = Double(fields[1]),
              result.isFinite, result > 0 else { return nil }
        return result
    }

    public func setVirtualEDID(_ edid: Data?, matching snapshot: DisplaySnapshot,
                               authorize: () throws -> Void) throws {
        guard let set else { throw PeakError("変更用の非公開 IOKit シンボルがありません") }
        let values = try candidates()
        let match = try uniqueDisplay(snapshot.identity, in: values.map(\.0))
        guard let service = values.first(where: { $0.0.identity == match.identity })?.1,
              match.virtualMode == snapshot.virtualMode,
              match.registryEDID == snapshot.registryEDID, match.serviceEDID == snapshot.serviceEDID else {
            throw PeakError("IOKit 呼び出し直前に対象が変化しました")
        }
        if let edid {
            let target = try EDID(edid)
            guard let peak = target.maximumNits, edid != match.registryEDID,
                  try match.peakPreview(peak, mode: .temporary).data == edid else {
                throw PeakError("許可されていない EDID 差分です")
            }
        } else {
            // Session.restore has verified the journal and the exact replacement bytes.
            guard match.receiver != .original,
                  match.virtualMode == .enabled || match.virtualMode == .missing else {
                throw PeakError("解除できる仮想モードがありません")
            }
        }
        try authorize()
        let result = set(service, edid == nil ? 0 : 1, edid.map { $0 as CFData })
        guard result == KERN_SUCCESS else { throw PeakError("仮想 EDID の変更に失敗しました (IOReturn \(result))") }
    }
}
