import AppKit
import Darwin
import Foundation

public enum ExecutionEnvironment {
    case live
    case demo(URL)

    public var root: URL {
        switch self {
        case .live: return RecoveryStore.standardRoot
        case .demo(let root): return root
        }
    }

    public var isDemo: Bool {
        if case .demo = self { return true }
        return false
    }

    public static func validatedDemoRoot(_ root: URL) throws -> URL {
        let destination = root.resolvingSymlinksInPath().standardizedFileURL
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        guard destination.pathComponents.starts(with: temporary.pathComponents),
              destination.pathComponents.count > temporary.pathComponents.count else {
            throw PeakError("デモの保存先には専用の一時ディレクトリを指定してください")
        }
        _ = try RecoveryStore.validateDirectory(destination, allowMissing: true)
        return destination
    }

    public static func newDemoRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("MonitorPeak-" + UUID().uuidString, isDirectory: true)
    }

    public static func demoDirectory() throws -> URL {
        let root = try validatedDemoRoot(newDemoRoot())
        try RecoveryStore.directory(root)
        return root
    }

    public func backend() throws -> DisplayBackend {
        switch self {
        case .live: return try MacDisplayBackend()
        case .demo(let root): return DemoBackend(root: root)
        }
    }

    fileprivate func bootIdentity() throws -> String {
        // Demo sessions deliberately do not query the host's boot information.
        isDemo ? "synthetic-boot" : try bootSession()
    }

    public func checkRecovery() throws -> String? {
        try checkRecovery(ownedBy: nil)
    }

    fileprivate func checkRecovery(ownedBy token: UUID?) throws -> String? {
        guard let record = try RecoveryStore.recoveryRecord(at: root),
              token == nil || record.token == token else { return nil }
        let store = try RecoveryStore(root: root)
        return try DisplaySession.recover(backend: backend(), store: store, boot: bootIdentity(), ownedBy: token)
    }

    public func recoveryStatus() throws -> String {
        guard try RecoveryStore.recoveryRecord(at: root) != nil else { return "復旧記録なし" }
        return "復旧記録あり。監視中は stop で停止できます。残存記録は recover で照合してください。"
    }

    public func backup(_ selected: DisplaySnapshot) throws -> URL {
        let store = try RecoveryStore(root: root)
        let lease = try store.lock()
        return try withExtendedLifetime(lease) {
            guard try !store.hasRecoveryRecord() else {
                throw PeakError("復旧記録があります。stop または recover で照合してください")
            }
            let snapshot = try uniqueDisplay(selected.identity, in: backend().displays())
            let original = try originalEDID(snapshot)
            guard original.data == selected.registryEDID, snapshot.virtualMode == selected.virtualMode else {
                throw PeakError("選択後に EDID または仮想モードが変化しました")
            }
            return try store.backup(snapshot)
        }
    }

    public func stop() throws -> String {
        let store = try RecoveryStore(root: root)
        do {
            let lease = try store.lock()
            return try withExtendedLifetime(lease) {
                guard try store.hasRecoveryRecord() else { return "復旧対象はありません" }
                return try DisplaySession.restore(backend(), store: store, boot: bootIdentity()) {
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
        } catch is BusyError {
            guard let record = try store.load() else { throw BusyError() }
            let directory = sessionDirectory(record.token)
            try store.write(Data(), to: directory.appendingPathComponent("stop"))
            for _ in 0..<120 {
                if let state = try? readStatus(directory), state.phase == .restored { return state.message }
                if let state = try? readStatus(directory), state.phase == .failed { throw PeakError(state.message) }
                if try store.load() == nil { return "復旧記録は解消されました。status で現在値を確認してください" }
                Thread.sleep(forTimeInterval: 0.1)
            }
            throw PeakError("監視プロセスから解除の応答がありません。表示の復旧手順を確認してください")
        }
    }

    fileprivate func sessionDirectory(_ token: UUID) -> URL {
        root.appendingPathComponent("Session-" + token.uuidString, isDirectory: true)
    }
}

private struct MonitorStatusFile: Codable {
    let workerPID: Int32
    let state: SessionStatus
}

private func readStatus(_ directory: URL) throws -> SessionStatus {
    let data = try Data(contentsOf: directory.appendingPathComponent("status.json"))
    return try JSONDecoder().decode(MonitorStatusFile.self, from: data).state
}

private func writeStatus(_ state: SessionStatus, store: RecoveryStore, directory: URL) throws {
    let result = MonitorStatusFile(workerPID: getpid(), state: state)
    try store.write(JSONEncoder().encode(result), to: directory.appendingPathComponent("status.json"))
}

public final class MonitorProcess {
    private let environment: ExecutionEnvironment
    private let process = Process()
    private let token = UUID()
    private let directory: URL
    private var handledExit = false

    public var running: Bool { process.isRunning }

    public init(environment: ExecutionEnvironment, request: ApplyRequest) throws {
        self.environment = environment
        let store = try RecoveryStore(root: environment.root)
        directory = environment.sessionDirectory(token)
        try RecoveryStore.directory(directory)
        do {
            try store.write(JSONEncoder().encode(request), to: directory.appendingPathComponent("request.json"))
            guard let executable = Bundle.main.executableURL else { throw PeakError("実行ファイルの場所が不明です") }
            process.executableURL = executable
            process.arguments = ["--monitor-worker", token.uuidString, String(getpid())]
                + (environment.isDemo ? ["--demo-root", environment.root.path] : [])
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    public func state() throws -> SessionStatus? {
        if process.isRunning { return try? readStatus(directory) }
        if let status = try? readStatus(directory), [.restored, .unchanged, .failed].contains(status.phase) {
            return status
        }
        if !handledExit {
            handledExit = true
            let recovery = try environment.checkRecovery(ownedBy: token)
            throw PeakError("監視プロセスが異常終了しました。\(recovery ?? "この監視プロセスの復旧対象はありません")")
        }
        throw PeakError("監視プロセスが異常終了しました")
    }

    public func confirm(generation: UUID) throws {
        try command("confirm", data: Data(generation.uuidString.utf8))
    }

    public func stop() throws {
        if process.isRunning { try command("stop") }
    }

    public func stopAndWait() throws {
        try stop()
        for _ in 0..<120 {
            if !process.isRunning {
                if let result = try state(), result.phase == .failed { throw PeakError(result.message) }
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw PeakError("解除を待っています。監視プロセスは親の終了後も復旧を試みます")
    }

    private func command(_ name: String, data: Data = Data()) throws {
        try RecoveryStore(root: environment.root).write(data, to: directory.appendingPathComponent(name))
    }

    deinit {
        if process.isRunning { try? stop() }
        else { try? FileManager.default.removeItem(at: directory) }
    }

    // Called by both executables before constructing any UI or live backend.
    public static func runWorker(arguments: [String]) -> Int32? {
        if arguments.first == "--monitor-edr" {
            signal(SIGTERM, SIG_DFL)
            guard arguments.count == 2,
                  let screen = try? selectDisplay(arguments[1], in: MacDisplayBackend().displays()),
                  screen.issue == nil, screen.registryEDID == screen.serviceEDID else { return 1 }
            print(digest(screen.registryEDID), screen.potentialEDR)
            return 0
        }
        guard arguments.first == "--monitor-worker" else { return nil }
        guard arguments.count == 3 || arguments.count == 5,
              let token = UUID(uuidString: arguments[1]), let parent = Int32(arguments[2]),
              parent > 1, getppid() == parent else { return 2 }
        let environment: ExecutionEnvironment
        if arguments.count == 5 {
            guard arguments[3] == "--demo-root",
                  let root = try? ExecutionEnvironment.validatedDemoRoot(URL(fileURLWithPath: arguments[4], isDirectory: true))
            else { return 2 }
            environment = .demo(root)
        } else {
            environment = .live
        }
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let directory = environment.sessionDirectory(token)
        do {
            let store = try RecoveryStore(root: environment.root)
            try RecoveryStore.directory(directory)
            let request = try JSONDecoder().decode(ApplyRequest.self,
                from: Data(contentsOf: directory.appendingPathComponent("request.json")))
            let backend = try environment.backend()
            let alive = { getppid() == parent }
            let stopping = { FileManager.default.fileExists(atPath: directory.appendingPathComponent("stop").path) }
            let events = environment.isDemo ? nil : SystemDisplayEvents(target: request.displayID)
            let worker = DisplaySession(backend: backend, store: store, request: request,
                                        boot: try environment.bootIdentity(), token: token,
                                        now: { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 },
                                        pause: { Thread.sleep(forTimeInterval: 0.2) },
                                        keepRunning: { alive() && !stopping() && !(events?.hasPendingEvents ?? false) },
                                        connectionInterrupted: { events?.hasPendingConnectionChange ?? false })
            func publish(_ state: SessionStatus) throws {
                try writeStatus(state, store: store, directory: directory)
            }
            do {
                guard events?.registered != false else { throw PeakError("画面構成の監視を開始できません") }
                try worker.start()
                try publish(worker.status)
                while [.confirm, .active, .sleeping].contains(worker.status.phase) {
                    let before = worker.status
                    try worker.tick(parentAlive: alive(), stopRequested: stopping(), events: events?.drain() ?? [])
                    let confirmation = directory.appendingPathComponent("confirm")
                    do {
                        let data = try Data(contentsOf: confirmation)
                        try FileManager.default.removeItem(at: confirmation)
                        if let generation = worker.status.confirmation?.generation,
                           before.confirmation?.generation == generation,
                           String(data: data, encoding: .utf8).flatMap(UUID.init(uuidString:)) == generation,
                           alive(), !stopping(), !(events?.hasPendingEvents ?? false) {
                            try worker.confirm(generation: generation)
                        }
                    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                        // No response is waiting.
                    }
                    if worker.status.phase != before.phase || worker.status.message != before.message
                        || worker.status.confirmation != before.confirmation {
                        try publish(worker.status)
                    }
                    let nextPoll = Date().addingTimeInterval(0.2)
                    RunLoop.current.run(until: nextPoll)
                    if nextPoll.timeIntervalSinceNow > 0 { Thread.sleep(until: nextPoll) }
                }
                return 0
            } catch {
                var message = error.localizedDescription
                if !worker.stopAttempted {
                    do { try worker.stop(); message += "\n" + worker.status.message }
                    catch { message += "\n復旧エラー \(error.localizedDescription)" }
                }
                try publish(SessionStatus(phase: .failed, message: message, deadline: nil))
                return 1
            }
        } catch {
            if let store = try? RecoveryStore(root: environment.root) {
                let state = SessionStatus(phase: .failed, message: error.localizedDescription, deadline: nil)
                try? writeStatus(state, store: store, directory: directory)
            }
            return 1
        }
    }
}

private final class SystemDisplayEvents {
    private let lock = NSLock()
    private var queue: [SessionEvent] = []
    private var observers: [NSObjectProtocol] = []
    private let center = NSWorkspace.shared.notificationCenter
    private let target: UInt32?
    private(set) var registered = false

    var hasPendingEvents: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !queue.isEmpty
    }

    var hasPendingConnectionChange: Bool {
        lock.lock()
        defer { lock.unlock() }
        return queue.contains { $0.affectsConnection(target) }
    }

    init(target: UInt32?) {
        self.target = target
        for (name, event) in [(NSWorkspace.willSleepNotification, SessionEvent.sleep),
                              (NSWorkspace.didWakeNotification, .wake)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.append(event)
            })
        }
        registered = CGDisplayRegisterReconfigurationCallback(displayChanged, Unmanaged.passUnretained(self).toOpaque()) == .success
        if !registered { append(.connectionChanged(displayID: nil)) }
    }

    deinit {
        if registered { CGDisplayRemoveReconfigurationCallback(displayChanged, Unmanaged.passUnretained(self).toOpaque()) }
        observers.forEach(center.removeObserver)
    }

    func append(_ event: SessionEvent) {
        if case .connectionChanged = event, !event.affectsConnection(target) { return }
        lock.lock()
        queue.append(event)
        lock.unlock()
    }

    func drain() -> [SessionEvent] {
        lock.lock()
        defer { lock.unlock() }
        let events = queue
        queue.removeAll(keepingCapacity: true)
        return events
    }
}

private func displayChanged(_ id: CGDirectDisplayID, _ flags: CGDisplayChangeSummaryFlags,
                            _ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let changes: CGDisplayChangeSummaryFlags = [.addFlag, .removeFlag, .enabledFlag, .disabledFlag, .mirrorFlag, .unMirrorFlag]
    let layout: CGDisplayChangeSummaryFlags = [.beginConfigurationFlag, .movedFlag, .setMainFlag, .setModeFlag, .desktopShapeChangedFlag]
    let events = Unmanaged<SystemDisplayEvents>.fromOpaque(context).takeUnretainedValue()
    if !flags.subtracting(changes.union(layout)).isEmpty {
        events.append(.connectionChanged(displayID: nil))
    } else if !flags.intersection(changes).isEmpty {
        events.append(.connectionChanged(displayID: id == 0 ? nil : id))
    }
}
