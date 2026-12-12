import Darwin
import Foundation
import MonitorPeakCore

private let help = """
使い方  monitor-peak [--demo [--demo-root DIR]] コマンド
  list                               外付け候補と選択 ID
  status                             現在値・仮想モード・復旧記録
  preview [--display ID] NITS          変更案
  apply   [--display ID] NITS --accept-risk
  watch   [--display ID] NITS --accept-risk
  stop | reset                       監視を停止して所有する変更を解除
  recover                            前回の復旧記録を照合して解除
  help                               このヘルプ

apply は一時モード、watch はスリープ復帰を監視します。
適用後は 15 秒以内に「yes」と入力し、終了時は Ctrl+C で解除します。
"""

private func stderr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

private struct UsageError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private final class PromptState {
    private let lock = NSLock()
    private var interrupted = false
    private var reply: Bool?

    func interrupt() {
        lock.lock()
        interrupted = true
        lock.unlock()
    }

    func ask() {
        DispatchQueue.global().async {
            let approved = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines) == "yes"
            self.lock.lock()
            self.reply = approved
            self.lock.unlock()
        }
    }

    func take() -> (Bool, Bool?) {
        lock.lock()
        defer { lock.unlock() }
        let value = reply
        reply = nil
        return (interrupted, value)
    }
}

private func describe(_ screen: DisplaySnapshot, detailed: Bool) {
    let peak = Result { try EDID(screen.registryEDID) }
    let value: String
    switch peak {
    case .success(let edid):
        value = String(format: "%.2f nits（コード %d）", EDID.nits(edid.maximumCode), edid.maximumCode)
    case .failure(let error): value = error.localizedDescription
    }
    print("\(screen.selectionID)  \(screen.model)  \(value)")
    if detailed {
        let virtual = screen.virtualModeKnown ? (screen.virtualMode ? "有効" : "解除済み") : "不明"
        print("  仮想モード \(virtual)、HDR \(screen.hdrEnabled ? "有効" : "オフまたは不明")、\(screen.displayMode)、潜在 EDR \(screen.potentialEDR)")
        if screen.registryEDID != screen.serviceEDID { print("  EDID の二経路が一致していません") }
    }
}

private func run(_ arguments: [String]) throws -> Int32 {
    var args = arguments
    var demo = false
    var demoRoot: URL?
    if args.first == "--demo" {
        demo = true
        args.removeFirst()
        if args.first == "--demo-root" {
            guard args.count >= 2 else { throw UsageError("デモ用ディレクトリを指定してください") }
            demoRoot = try ExecutionEnvironment.validatedDemoRoot(URL(fileURLWithPath: args[1], isDirectory: true))
            args.removeFirst(2)
        }
    }
    let command = args.first ?? "help"
    if ["help", "--help", "-h"].contains(command) { print(help); return 0 }

    guard ["list", "status", "preview", "apply", "watch", "stop", "reset", "recover"].contains(command) else {
        throw UsageError("不明なコマンドです")
    }
    var options = Array(args.dropFirst())
    let selects = ["preview", "apply", "watch"].contains(command)
    var selected: String?
    if selects, let start = options.firstIndex(of: "--display") {
        guard start + 1 < options.count else { throw UsageError("画面 ID を指定してください") }
        selected = options[start + 1]
        options.removeSubrange(start...start + 1)
    }

    let writes = command == "apply" || command == "watch"
    if writes {
        guard let consent = options.firstIndex(of: "--accept-risk") else { throw UsageError("--accept-risk が必要です") }
        options.remove(at: consent)
    }
    let nits: Double?
    if selects {
        guard options.count == 1, let value = Double(options[0]), value.isFinite else {
            throw UsageError("有限の nits 数値を 1 つ指定してください")
        }
        nits = value
    } else {
        guard options.isEmpty else { throw UsageError("余分な引数があります") }
        nits = nil
    }

    let root = try demo ? (demoRoot ?? ExecutionEnvironment.demoDirectory()) : nil
    defer {
        if demoRoot == nil, let root, let store = try? RecoveryStore(root: root),
           (try? store.hasRecoveryRecord()) == false {
            try? FileManager.default.removeItem(at: root)
        }
    }
    let environment = root.map(ExecutionEnvironment.demo) ?? .live
    if command == "stop" || command == "reset" {
        print(try environment.stop())
        return 0
    }
    if command == "recover" {
        print(try environment.checkRecovery() ?? "復旧対象はありません")
        return 0
    }
    do {
        if let result = try environment.checkRecovery() {
            print(result)
            if writes { throw PeakError("前回の復旧を確認しました。対象を再選択してください") }
        }
    } catch is BusyError where command == "status" || command == "list" {
        stderr("監視中のセッションがあります")
    }
    let screens = try environment.backend().displays()
    if !selects {
        if screens.isEmpty { print("個体・接続を照合できる外付け候補がありません") }
        screens.forEach { describe($0, detailed: command == "status") }
        if command == "status" {
            print(try RecoveryStore(root: environment.root).hasRecoveryRecord() ? "復旧記録あり" : "復旧記録なし")
        }
        return 0
    }

    let eligible = screens.filter { (try? originalEDID($0)) != nil }
    let matches = selected.map { selection in screens.filter { $0.selectionID == selection } }
        ?? (eligible.isEmpty ? screens : eligible)
    guard matches.count == 1, let screen = matches.first, let nits else {
        throw UsageError("list の結果から --display ID で対象を 1 台選んでください")
    }
    let edid = try originalEDID(screen)
    let preview = try edid.preview(nits)
    print(String(format: "元 %.2f nits、希望 %.2f nits → %.2f nits（コード %d）",
                 EDID.nits(edid.maximumCode), preview.requested, preview.encoded, preview.code))
    if let old = preview.originalMinimum, let new = preview.encodedMinimum {
        print(String(format: "最低輝度の換算値 %.4f → %.4f nits", old, new))
    } else { print("最低輝度は不明です") }
    if !writes || preview.data == edid.data { return 0 }

    let prompt = PromptState()
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let signals = [SIGINT, SIGTERM].map { number in
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { prompt.interrupt() }
        source.resume()
        return source
    }
    defer { signals.forEach { $0.cancel() } }
    let request = ApplyRequest(snapshot: screen, nits: nits, mode: command == "watch" ? .persistent : .temporary)
    let child = try MonitorProcess(environment: environment, request: request)
    var previous: String?
    var waiting = false
    while true {
        let (interrupted, response) = prompt.take()
        if interrupted || response == false {
            try child.stopAndWait()
            print("解除しました")
            return interrupted ? 130 : 1
        }
        if response == true { try child.confirm() }
        if let state = try child.state() {
            if state.message != previous { print(state.message); fflush(stdout); previous = state.message }
            switch state.phase {
            case .confirm:
                if !waiting {
                    print("画面を確認できたら期限内に yes と入力してください。")
                    fflush(stdout)
                    prompt.ask()
                    waiting = true
                }
            case .active, .sleeping: waiting = false
            case .failed:
                try child.stopAndWait()
                return 1
            case .restored, .unchanged:
                try child.stopAndWait()
                return 0
            case .starting: break
            }
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if let worker = MonitorProcess.runWorker(arguments: arguments) { exit(worker) }
stderr(startupWarning)
do { exit(try run(arguments)) }
catch let error as UsageError { stderr(error.localizedDescription + "\n" + help); exit(2) }
catch { stderr(error.localizedDescription); exit(1) }
