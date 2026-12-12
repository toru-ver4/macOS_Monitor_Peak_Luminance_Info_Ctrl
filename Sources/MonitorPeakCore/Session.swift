import Foundation

public let startupWarning = """
このツールは非公開 API を使用し、画面が映らなくなるおそれがあります。動作は無保証です。自己責任でご利用ください。異常時は再適用を停止して解除し、映像ケーブルを抜き挿ししてください。改善しなければモニターの電源入れ直しや Mac の再起動をお試しください。
適用法令で認められる範囲で、作者は利用に伴う損害について責任を負いません。
"""

public enum SessionMode: String, Codable, CaseIterable {
    case temporary, persistent
}

public struct ApplyRequest: Codable {
    public let identity: DisplayIdentity
    public let originalHash: String
    public let nits: Double
    public let mode: SessionMode

    public init(snapshot: DisplaySnapshot, nits: Double, mode: SessionMode) {
        identity = snapshot.identity
        originalHash = digest(snapshot.registryEDID)
        self.nits = nits
        self.mode = mode
    }
}

public func originalEDID(_ snapshot: DisplaySnapshot) throws -> EDID {
    let edid = try EDID(snapshot.registryEDID)
    guard snapshot.virtualModeKnown, !snapshot.virtualMode, snapshot.registryEDID == snapshot.serviceEDID else {
        throw PeakError("仮想 EDID が無効であることを両経路で確認できません")
    }
    guard snapshot.hdrEnabled else {
        throw PeakError("PQ 対応です。macOS のディスプレイ設定で HDR が有効か確認してください")
    }
    return edid
}

func uniqueDisplay(_ identity: DisplayIdentity, in displays: [DisplaySnapshot]) throws -> DisplaySnapshot {
    let matches = displays.filter { $0.identity.device == identity.device }
    guard !identity.device.isEmpty, !identity.connection.isEmpty, matches.count == 1,
          let match = matches.first, match.identity == identity else {
        throw PeakError("対象の個体と接続を一意に照合できません")
    }
    return match
}

public enum SessionEvent { case sleep, wake, connectionChanged }

public struct SessionStatus: Codable {
    public enum Phase: String, Codable { case starting, confirm, active, sleeping, restored, unchanged, failed }
    public let phase: Phase
    public let message: String
    public let deadline: TimeInterval?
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
    private var lease: ExclusiveLock?
    private var baseline: DisplaySnapshot?
    private var replacement: Data?
    private var deadline: TimeInterval?
    private var wakeAt: TimeInterval?
    private var reapplicationUsed = false
    private var sleeping = false
    private var observedICC: String?
    private var observedMode: String?
    private var summary = ""
    private(set) var stopAttempted = false
    public private(set) var status = SessionStatus(phase: .starting, message: "起動中", deadline: nil)

    init(backend: DisplayBackend, store: RecoveryStore, request: ApplyRequest, boot: String,
         token: UUID = UUID(), now: @escaping () -> TimeInterval, pause: @escaping () -> Void,
         keepRunning: @escaping () -> Bool = { true }) {
        self.backend = backend
        self.store = store
        self.request = request
        self.boot = boot
        self.token = token
        self.now = now
        self.pause = pause
        self.keepRunning = keepRunning
    }

    func start() throws {
        lease = try store.lock()
        if try store.load() != nil {
            let result = try Self.restore(backend, store: store, boot: boot, pause: pause)
            throw PeakError("前回の復旧を確認しました。対象を再選択してください。\(result)")
        }
        let snapshot = try current()
        let edid = try originalEDID(snapshot)
        guard digest(edid.data) == request.originalHash else { throw PeakError("選択後に元 EDID が変化しました") }
        let preview = try edid.preview(request.nits)
        guard preview.data != edid.data else {
            status = SessionStatus(phase: .unchanged, message: "同じ輝度コードです", deadline: nil)
            return
        }
        let backup = try store.backup(snapshot)
        baseline = snapshot
        observedICC = snapshot.icc
        observedMode = snapshot.displayMode
        replacement = preview.data
        summary = String(format: "%.2f nits（コード %d）", preview.encoded, preview.code)
            + "\nバックアップ \(backup.path)\nFinder で開くには open \(shellQuote(store.backups.path))"
        try apply()
    }

    private func current() throws -> DisplaySnapshot {
        try uniqueDisplay(request.identity, in: backend.displays())
    }

    private func apply() throws {
        guard let baseline, let replacement else { throw PeakError("元 EDID がありません") }
        let snapshot = try current()
        guard try originalEDID(snapshot).data == baseline.registryEDID else {
            throw PeakError("適用直前に元 EDID が変化しました")
        }
        var record = RecoveryRecord(token: token, boot: boot, identity: request.identity,
                                    original: digest(baseline.registryEDID), replacement: digest(replacement),
                                    icc: snapshot.icc, displayMode: snapshot.displayMode)
        try store.save(record)
        deadline = now() + 15
        guard keepRunning() else { throw PeakError("親プロセスが終了しました") }
        try backend.setVirtualEDID(replacement, matching: snapshot)
        var stableReads = 0
        for _ in 0..<24 {
            guard keepRunning(), let deadline, now() < deadline else { break }
            if let read = try? current(), read.virtualModeKnown, read.virtualMode,
               read.registryEDID == replacement, read.serviceEDID == replacement {
                stableReads += 1
                if stableReads == 2 {
                    record.stage = .awaitingConfirmation
                    record.observedMode = read.displayMode
                    record.observedEDR = read.potentialEDR.isFinite ? read.potentialEDR : nil
                    try store.save(record)
                    status = SessionStatus(phase: .confirm, message: summary + "\n" + observe(read),
                                           deadline: deadline)
                    return
                }
            } else {
                stableReads = 0
            }
            pause()
        }
        throw PeakError("適用後の二経路照合または確認期限に問題が発生しました")
    }

    private func observe(_ snapshot: DisplaySnapshot) -> String {
        var message = "仮想モード \(snapshot.virtualMode ? "有効" : "解除済み")、"
            + "表示モード \(snapshot.displayMode)、潜在 EDR \(snapshot.potentialEDR)"
        if snapshot.icc != observedICC { message += "。ICC が変化しました。ディスプレイ設定をご確認ください" }
        if snapshot.displayMode != observedMode { message += "。表示モードが変化しました" }
        observedICC = snapshot.icc
        observedMode = snapshot.displayMode
        return message
    }

    func confirm() throws {
        guard status.phase == .confirm, let deadline, now() < deadline else {
            throw PeakError("確認期限を過ぎたか、確認を受け付けていません")
        }
        guard var record = try store.load(), record.token == token else {
            throw PeakError("確認時に復旧記録の所有を照合できません")
        }
        record.stage = .confirmed
        try store.save(record)
        guard now() < deadline else { throw PeakError("確認期限を過ぎました") }
        self.deadline = nil
        status = SessionStatus(phase: .active, message: status.message, deadline: nil)
    }

    func tick(parentAlive: Bool, stopRequested: Bool, events: [SessionEvent] = []) throws {
        if !parentAlive || stopRequested { try stop(); return }
        if let deadline, now() >= deadline {
            try stop()
            throw PeakError("15 秒以内に確認されなかったため解除しました")
        }
        for event in events {
            switch event {
            case .connectionChanged:
                throw PeakError("接続構成が変わりました。再適用を停止します")
            case .sleep:
                guard status.phase == .active, request.mode == .persistent else {
                    try stop()
                    return
                }
                let read = try current()
                guard read.virtualModeKnown, read.virtualMode, read.registryEDID == replacement,
                      read.serviceEDID == replacement else {
                    throw PeakError("スリープ前の変更を照合できません")
                }
                sleeping = true
                wakeAt = nil
                status = SessionStatus(phase: .sleeping, message: "スリープ復帰待ち", deadline: nil)
            case .wake:
                guard sleeping else { throw PeakError("復帰前の接続状態を確認できません") }
                wakeAt = now() + 2
            }
        }
        if sleeping {
            guard let wakeAt, now() >= wakeAt else { return }
            sleeping = false
            self.wakeAt = nil
            let read = try current()
            if read.virtualModeKnown, !read.virtualMode,
               read.registryEDID == baseline?.registryEDID, read.serviceEDID == baseline?.serviceEDID {
                guard !reapplicationUsed else { throw PeakError("スリープ復帰時の再適用は一度までです") }
                reapplicationUsed = true
                try apply()
                return
            }
            status = SessionStatus(phase: .active, message: summary, deadline: nil)
        }
        if status.phase == .active || status.phase == .confirm {
            let read = try current()
            guard read.virtualModeKnown, read.virtualMode, read.registryEDID == replacement,
                  read.serviceEDID == replacement else { throw PeakError("現在値が自分の適用値と一致しません") }
            if read.icc != observedICC || read.displayMode != observedMode {
                status = SessionStatus(phase: status.phase, message: summary + "\n" + observe(read),
                                       deadline: status.deadline)
            }
        }
    }

    func stop() throws {
        stopAttempted = true
        let result: String
        if lease != nil, try store.load()?.token == token {
            result = try Self.restore(backend, store: store, boot: boot, pause: pause)
        } else {
            result = "変更はありません"
        }
        status = SessionStatus(phase: .restored, message: result, deadline: nil)
    }

    static func recover(backend: DisplayBackend, store: RecoveryStore, boot: String) throws -> String {
        let lease = try store.lock()
        return try withExtendedLifetime(lease) {
            try restore(backend, store: store, boot: boot) { Thread.sleep(forTimeInterval: 0.2) }
        }
    }

    static func restore(_ backend: DisplayBackend, store: RecoveryStore, boot: String,
                        pause: () -> Void) throws -> String {
        guard let record = try store.load() else { return "復旧対象はありません" }
        func readback() throws -> DisplaySnapshot {
            let displays = try backend.displays()
            let matches = displays.filter { $0.identity.device == record.identity.device }
            guard matches.count == 1, let only = matches.first else {
                throw PeakError("再起動前の対象を一意に確認できません")
            }
            return only
        }
        func matches(_ read: DisplaySnapshot, _ hash: String, virtual: Bool) -> Bool {
            read.virtualModeKnown && read.virtualMode == virtual
                && digest(read.registryEDID) == hash && digest(read.serviceEDID) == hash
        }
        // Let the two sources settle before accepting the original during rollback.
        var originalReads = 0
        for attempt in 0..<15 {
            let read = try? readback()
            if let read, matches(read, record.original, virtual: false) {
                originalReads += 1
            } else {
                originalReads = 0
            }
            if let read {
                if originalReads >= 2 {
                    try store.clear()
                    var message = "両経路で元 EDID を確認しました。表示モード \(read.displayMode)、潜在 EDR \(read.potentialEDR)"
                    if read.icc != record.icc { message += "。ICC が変化しています" }
                    if read.displayMode != record.displayMode { message += "。表示モードが変化しています" }
                    return message
                }
                if record.boot == boot, read.identity == record.identity,
                   matches(read, record.replacement, virtual: true) {
                    try backend.setVirtualEDID(nil, matching: read)
                    for _ in 0..<24 {
                        if let restored = try? readback(), restored.identity == record.identity,
                           matches(restored, record.original, virtual: false) {
                            try store.clear()
                            var message = "両経路で元 EDID を確認しました。表示モード \(restored.displayMode)、潜在 EDR \(restored.potentialEDR)"
                            if read.icc != restored.icc || restored.icc != record.icc { message += "。ICC が変化しています" }
                            if restored.displayMode != record.displayMode { message += "。表示モードが変化しています" }
                            return message
                        }
                        pause()
                    }
                    throw PeakError("解除後の二経路照合に失敗しました。復旧記録を保持しています")
                }
            }
            if attempt < 14 { pause() }
        }
        throw PeakError("対象または変更の所有を確認できないため復旧を保留しました。ケーブルの再接続後に recover を実行してください")
    }
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
