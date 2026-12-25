import Foundation

public let startupWarning = """
⚠ 画面が映らなくなる恐れがあります（非公開 API・無保証・自己責任）。
他の EDID 変更ツールは終了してください。設定を上書き・解除する恐れがあります。
基準白の調整はデスクトップ全体の明るさに影響し、終了後も残る場合があります。
映らないときは確認せず15秒待ち、戻らなければ映像ケーブルを抜き挿ししてください。
"""

public let manualRecovery = """
自動再適用を停止しました。内蔵画面など操作できる画面から stop を実行し、戻らなければ Mac 側で映像ケーブルを抜き挿ししてください。必要ならモニターの電源を入れ直すか Mac を再起動し、recover と status で照合してください。
復旧確認後に、GUI で対象を選び直して適用するか、CLI で apply / watch を再実行してください。
"""

public enum SessionMode: String, Codable, CaseIterable {
    case temporary, persistent
}

public struct ApplyRequest: Codable {
    public let identity: DisplayIdentity
    public let originalHash: String
    public let nits: Double
    public let mode: SessionMode
    public let displayID: UInt32?
    let startedWithoutMode: Bool

    public init(snapshot: DisplaySnapshot, nits: Double, mode: SessionMode) {
        identity = snapshot.identity
        originalHash = digest(snapshot.registryEDID)
        self.nits = nits
        self.mode = mode
        displayID = snapshot.displayID
        startedWithoutMode = snapshot.virtualMode == .missing
    }
}

public func supportedEDID(_ snapshot: DisplaySnapshot) throws -> EDID {
    if let issue = snapshot.issue { throw PeakError(issue) }
    guard snapshot.registryEDID == snapshot.serviceEDID else { throw PeakError("二経路の EDID が一致しません") }
    guard snapshot.virtualMode != .invalid else { throw PeakError("仮想モードの値が不正または矛盾しています") }
    let edid = try EDID(snapshot.registryEDID)
    switch snapshot.hdr {
    case .enabled: break
    case .off: throw PeakError("PQ 対応です。macOS のディスプレイ設定で HDR を有効にしてください")
    case .unknown: throw PeakError("macOS で HDR が有効かを判定する情報がありません")
    }
    guard snapshot.canSetVirtualEDID else { throw PeakError("変更用の非公開 IOKit シンボルがありません") }
    return edid
}

public func originalEDID(_ snapshot: DisplaySnapshot) throws -> EDID {
    let edid = try supportedEDID(snapshot)
    if let receiver = snapshot.receiver {
        guard receiver == .original, digest(edid.data) == BMDReceiver.originalHash else {
            throw PeakError("BMD HDMI が元の EDID ではありません。stop / recover で確認してください")
        }
        guard snapshot.displayMode.hasPrefix("3840×2160 @ "), snapshot.icc != nil else {
            throw PeakError("BMD HDMI では 3840×2160 と ICC の確認が必要です")
        }
    }
    guard snapshot.virtualMode != .enabled else { throw PeakError("仮想 EDID が有効です。復旧状態を確認してください") }
    return edid
}

func uniqueDisplay(_ identity: DisplayIdentity, in displays: [DisplaySnapshot]) throws -> DisplaySnapshot {
    let matches = displays.filter { $0.identity.device == identity.device }
    guard !identity.device.isEmpty, !identity.connection.isEmpty, matches.count == 1,
          let match = matches.first, match.identity == identity, match.issue == nil else {
        throw PeakError("対象の個体と接続を一意に照合できません")
    }
    return match
}

public enum SessionEvent {
    case sleep, wake, connectionChanged(displayID: UInt32?)

    func affectsConnection(_ target: UInt32?) -> Bool {
        guard case .connectionChanged(let id) = self else { return false }
        guard let id, id != 0, let target, target != 0 else { return true }
        return id == target
    }
}

public struct ConfirmationChallenge: Codable, Equatable {
    public let generation: UUID
    public let code: String
}

public struct SessionStatus: Codable {
    public enum Phase: String, Codable { case starting, confirm, active, sleeping, restored, unchanged, failed }
    public let phase: Phase
    public let message: String
    public let deadline: TimeInterval?
    public var confirmation: ConfirmationChallenge? = nil
}

public final class DisplaySession {
    private let backend: DisplayBackend
    private let store: RecoveryStore
    private let request: ApplyRequest
    private let boot: String
    private let token: UUID
    private let now: () -> TimeInterval
    private let pause: () -> Void
    private let keepRunning: () -> Bool
    private let connectionInterrupted: () -> Bool
    private var lease: ExclusiveLock?
    private var baseline: DisplaySnapshot?
    private var replacement: Data?
    private var deadline: TimeInterval?
    private var wakeAt: TimeInterval?
    private var reapplicationUsed = false
    private var lastConfirmationCode: String?
    private var connectionLost = false
    private var observedICC: String?
    private var observedMode: String?
    private var summary = ""
    private(set) var stopAttempted = false
    public private(set) var status = SessionStatus(phase: .starting, message: "起動中", deadline: nil)

    init(backend: DisplayBackend, store: RecoveryStore, request: ApplyRequest, boot: String,
         token: UUID = UUID(), now: @escaping () -> TimeInterval, pause: @escaping () -> Void,
         keepRunning: @escaping () -> Bool = { true }, connectionInterrupted: @escaping () -> Bool = { false }) {
        self.backend = backend
        self.store = store
        self.request = request
        self.boot = boot
        self.token = token
        self.now = now
        self.pause = pause
        self.keepRunning = keepRunning
        self.connectionInterrupted = connectionInterrupted
    }

    func start() throws {
        lease = try store.lock()
        if try store.load() != nil {
            let result = try Self.restore(backend, store: store, boot: boot, pause: pause)
            throw PeakError("前回の復旧を確認しました。対象を再選択してください。\(result)")
        }
        let snapshot = try current()
        let edid = try originalEDID(snapshot)
        guard digest(edid.data) == request.originalHash,
              (snapshot.virtualMode == .missing) == request.startedWithoutMode else {
            throw PeakError("選択後に EDID または仮想モードが変化しました")
        }
        let preview = try snapshot.peakPreview(request.nits, mode: request.mode)
        let backup = try store.backup(snapshot)
        guard preview.data != edid.data else {
            status = SessionStatus(phase: .unchanged, message: "同じ輝度コードです", deadline: nil)
            return
        }
        baseline = snapshot
        observedICC = snapshot.icc
        observedMode = snapshot.displayMode
        replacement = preview.data
        summary = String(format: "%.2f nits（コード %d）", preview.encoded, preview.code)
            + "\nバックアップ \(backup.path)\nFinder で開くには open \(shellQuote(store.backups.path))"
        if request.mode == .persistent { summary += "\nスリープ復帰時の自動再適用はセッション中に一度までです" }
        try apply()
    }

    private func current() throws -> DisplaySnapshot {
        let displays = try backend.displays()
        if baseline != nil, displays.contains(where: {
            $0.identity.device == request.identity.device && !$0.identity.connection.isEmpty
                && $0.identity.connection != request.identity.connection
        }) {
            connectionLost = true
        }
        guard !connectionLost else { throw PeakError("対象の接続が変化しました。\n" + manualRecovery) }
        return try uniqueDisplay(request.identity, in: displays)
    }

    private func apply() throws {
        guard let baseline, let replacement else { throw PeakError("元 EDID がありません") }
        let snapshot = try current()
        guard try originalEDID(snapshot).data == baseline.registryEDID,
              !baseline.isBMDReceiver || (snapshot.receiver == .original && snapshot.displayMode == baseline.displayMode),
              snapshot.virtualMode == baseline.virtualMode else {
            throw PeakError("適用直前に EDID または仮想モードが変化しました")
        }
        var record = RecoveryRecord(token: token, boot: boot, identity: request.identity,
                                    original: digest(baseline.registryEDID), replacement: digest(replacement),
                                    icc: snapshot.icc, displayMode: snapshot.displayMode, displayID: snapshot.displayID,
                                    startedWithoutMode: request.startedWithoutMode)
        try store.save(record)
        deadline = now() + 15
        try backend.setVirtualEDID(replacement, matching: snapshot) {
            guard keepRunning(), let deadline, now() < deadline else {
                throw PeakError("停止要求、親プロセスの終了、または画面の状態変化を検出しました。\n" + manualRecovery)
            }
        }
        record.stage = .applied
        try store.save(record)
        var stableReads = 0
        for _ in 0..<24 {
            guard keepRunning(), let deadline, now() < deadline else { break }
            if let read = try? current(), matchesReplacement(read) {
                stableReads += 1
                if stableReads == 2 {
                    record.stage = .awaitingConfirmation
                    record.observedMode = read.displayMode
                    record.observedEDR = backend.samplePotentialEDR(for: read)
                    try store.save(record)
                    guard keepRunning(), now() < deadline else { break }
                    var code: String
                    repeat { code = String(Int.random(in: 10_000_000...99_999_999)) } while code == lastConfirmationCode
                    lastConfirmationCode = code
                    status = SessionStatus(phase: .confirm, message: summary + "\n" + observe(read, edr: record.observedEDR),
                                           deadline: deadline,
                                           confirmation: ConfirmationChallenge(generation: UUID(), code: code))
                    return
                }
            } else {
                stableReads = 0
            }
            pause()
        }
        throw PeakError("適用後の二経路照合または確認期限に問題が発生しました")
    }

    private func matchesReplacement(_ read: DisplaySnapshot) -> Bool {
        read.virtualMode.matches(applied: true, allowMissing: request.startedWithoutMode)
            && (baseline?.isBMDReceiver != true || (read.receiver == .overridden
                && read.hdr == .enabled && read.displayMode == baseline?.displayMode))
            && read.registryEDID == replacement && read.serviceEDID == replacement
    }

    private func observe(_ snapshot: DisplaySnapshot, edr: Double?) -> String {
        var message = "仮想モード \(snapshot.virtualMode.description)、"
            + "表示モード \(snapshot.displayMode)、潜在 EDR \(edr.map { String($0) } ?? "取得不可")"
        if snapshot.icc != observedICC { message += "。ICC が変化しました。ディスプレイ設定をご確認ください" }
        if snapshot.displayMode != observedMode { message += "。表示モードが変化しました" }
        observedICC = snapshot.icc
        observedMode = snapshot.displayMode
        return message
    }

    func confirm(generation: UUID) throws {
        guard status.phase == .confirm, let deadline, now() < deadline else {
            throw PeakError("確認期限を過ぎたか、確認を受け付けていません")
        }
        guard status.confirmation?.generation == generation else { throw PeakError("現在の確認要求と一致しません") }
        guard var record = try store.load(), record.token == token, record.stage == .awaitingConfirmation else {
            throw PeakError("確認時に復旧記録の所有を照合できません")
        }
        record.stage = .confirmed
        try store.save(record)
        guard now() < deadline else { throw PeakError("確認期限を過ぎました") }
        self.deadline = nil
        status = SessionStatus(phase: .active, message: status.message, deadline: nil)
    }

    func tick(parentAlive: Bool, stopRequested: Bool, events: [SessionEvent] = []) throws {
        if events.contains(where: { $0.affectsConnection(baseline?.displayID) }) {
            connectionLost = true
            throw PeakError("対象の接続が変化したか、通知元を照合できません。\n" + manualRecovery)
        }
        if !parentAlive || stopRequested { try stop(); return }
        if let deadline, now() >= deadline {
            try stop()
            throw PeakError("15 秒以内に確認されませんでした。\n" + status.message)
        }
        for event in events {
            switch event {
            case .connectionChanged:
                continue
            case .sleep:
                guard status.phase != .sleeping else {
                    throw PeakError("スリープ通知の順序を確認できません。\n" + manualRecovery)
                }
                guard status.phase == .active, request.mode == .persistent else {
                    try stop()
                    return
                }
                let read = try current()
                guard matchesReplacement(read) else {
                    throw PeakError("スリープ前の変更を照合できません。\n" + manualRecovery)
                }
                wakeAt = nil
                status = SessionStatus(phase: .sleeping, message: "スリープ復帰待ち", deadline: nil)
            case .wake:
                guard status.phase == .sleeping, wakeAt == nil else {
                    throw PeakError("復帰前の接続状態を確認できません。\n" + manualRecovery)
                }
                wakeAt = now() + 2
            }
        }
        if status.phase == .sleeping {
            guard let wakeAt, now() >= wakeAt else { return }
            self.wakeAt = nil
            let read: DisplaySnapshot
            do { read = try current() }
            catch { throw PeakError("スリープ復帰後の対象を照合できません。\n" + manualRecovery) }
            if read.virtualMode.matches(applied: false, allowMissing: request.startedWithoutMode),
               read.registryEDID == baseline?.registryEDID, read.serviceEDID == baseline?.serviceEDID {
                guard !reapplicationUsed else { throw PeakError("スリープ復帰時の再適用は一度までです。\n" + manualRecovery) }
                reapplicationUsed = true
                try apply()
                return
            }
            status = SessionStatus(phase: .active, message: summary, deadline: nil)
        }
        if status.phase == .active || status.phase == .confirm {
            let read = try current()
            guard matchesReplacement(read) else {
                throw PeakError("現在値が自分の適用値と一致しません。\n" + manualRecovery)
            }
            if read.icc != observedICC || read.displayMode != observedMode {
                status = SessionStatus(phase: status.phase, message: summary + "\n" + observe(read, edr: backend.samplePotentialEDR(for: read)),
                                       deadline: status.deadline, confirmation: status.confirmation)
            }
        }
    }

    func stop() throws {
        stopAttempted = true
        let result: String
        if lease != nil, try store.load()?.token == token {
            result = try Self.restore(backend, store: store, boot: boot, pause: pause,
                                      connectionInterrupted: { self.connectionLost || self.connectionInterrupted() })
        } else {
            result = "変更はありません"
        }
        status = SessionStatus(phase: .restored, message: result, deadline: nil)
    }

    static func recover(backend: DisplayBackend, store: RecoveryStore, boot: String,
                        ownedBy token: UUID?) throws -> String? {
        let lease = try store.lock()
        return try withExtendedLifetime(lease) {
            if let token, try store.load()?.token != token { return nil }
            return try restore(backend, store: store, boot: boot) { Thread.sleep(forTimeInterval: 0.2) }
        }
    }

    static func restore(_ backend: DisplayBackend, store: RecoveryStore, boot: String,
                        pause: () -> Void, connectionInterrupted: () -> Bool = { false }) throws -> String {
        guard var record = try store.load() else { return "復旧対象はありません" }

        func readback() throws -> DisplaySnapshot {
            let matches = try backend.displays().filter { $0.identity.device == record.identity.device }
            guard matches.count == 1, let only = matches.first, only.issue == nil else {
                throw PeakError("復旧対象の個体を一意に確認できません")
            }
            return only
        }
        func matches(_ read: DisplaySnapshot, _ hash: String) -> Bool {
            digest(read.registryEDID) == hash && digest(read.serviceEDID) == hash
        }
        func recordInterruption() throws {
            guard record.connectionInterrupted != true else { return }
            record.connectionInterrupted = true
            try store.save(record)
        }
        let failure = "対象または変更の所有を確認できないため復旧を保留しました。復旧記録を保持しています。\n" + manualRecovery
        if connectionInterrupted() { try recordInterruption() }
        let allowMissing = record.startedWithoutMode == true
        var releaseAttempted = false
        var previousOriginal: (identity: DisplayIdentity, mode: VirtualModeState)?
        var iccChanged = false
        // Require two consecutive original reads on the same connection, including after a cable reconnect.
        for _ in 0..<24 {
            if let read = try? readback() {
                if read.identity != record.identity || connectionInterrupted() { try recordInterruption() }
                iccChanged = iccChanged || read.icc != record.icc
                // An obsolete connection's record may be retired without asserting the new mode is disabled.
                let newConnection = record.displayID != nil && read.identity != record.identity
                let originalVerified = matches(read, record.original)
                    && read.virtualMode.matches(applied: false, allowMissing: allowMissing || newConnection)
                if originalVerified {
                    if previousOriginal?.identity == read.identity, previousOriginal?.mode == read.virtualMode {
                        try store.clear()
                        var message = read.virtualMode == .disabled
                            ? "両経路で元 EDID と仮想モードの解除を確認しました。"
                            : "両経路で適用前の EDID を確認しました。仮想モードは不明です。"
                        let edr = backend.samplePotentialEDR(for: read)
                        message += "表示モード \(read.displayMode)、潜在 EDR \(edr.map { String($0) } ?? "取得不可")"
                        if iccChanged { message += "。ICC が変化しています" }
                        if read.displayMode != record.displayMode { message += "。表示モードが変化しています" }
                        return message
                    }
                    previousOriginal = (read.identity, read.virtualMode)
                } else {
                    previousOriginal = nil
                    if !releaseAttempted, record.boot == boot, record.connectionInterrupted != true,
                       record.stage.setterSucceeded, read.identity == record.identity,
                       read.virtualMode.matches(applied: true, allowMissing: allowMissing),
                       matches(read, record.replacement) {
                        do {
                            try backend.setVirtualEDID(nil, matching: read) {
                                if connectionInterrupted() {
                                    try recordInterruption()
                                    throw PeakError("解除直前に接続変更を検出しました")
                                }
                            }
                        } catch {
                            throw PeakError("\(error.localizedDescription)\n" + failure)
                        }
                        releaseAttempted = true
                    }
                }
            } else {
                previousOriginal = nil
            }
            pause()
        }
        if connectionInterrupted() { try recordInterruption() }
        throw PeakError(failure)
    }
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
