import Darwin
import Foundation
import MonitorPeakCore

private let help = """
使い方  monitor-peak [--demo [--demo-root DIR]] コマンド
  list                               外付け候補と選択 ID
  status                             現在値・仮想モード・復旧記録
  diagnose                           照合状況と取得元を読み取り専用で診断
  bmd-register UUID                   BMD HDMI の接続先を 1 つ登録
  bmd-unregister                      BMD HDMI の登録を解除
  preview [--display ID] NITS          変更案
  preview-file EDID.bin NITS          保存済み EDID の変更案（接続不要・読み取り専用）
  backup  [--display ID]               現在の EDID を保存
  apply   [--display ID] NITS --accept-risk
  watch   [--display ID] NITS --accept-risk
  stop | reset                       監視を停止して所有する変更を解除
  recover                            前回の復旧記録を照合して解除
  white-status [--display ID]         基準白の線形設定と保存値
  white-auto [--display ID] --accept-risk         測色器なしで基準白を約 203 nits に調整
  white-fit [--display ID] 実測nits --accept-risk   203 nits を目標に比例補正
  white-set [--display ID] 線形値 --accept-risk      0.001 〜 1 の設定を試す
  white-save [--display ID] 実測nits   現在の設定と測定値を保存
  white-apply [--display ID] --accept-risk          保存した設定に戻す
  white-restore [--display ID]        調整開始前の設定に戻す
  help                               このヘルプ

基準白の変更は終了後も残ります。復帰には white-restore を使います。

apply は一時モード、watch はスリープ復帰を監視します。
適用後は期限内に表示された確認番号を入力し、終了時は Ctrl+C で解除します。
"""

private func stderr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

private struct UsageError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private final class InterruptState {
    private let lock = NSLock()
    private var interrupted = false

    func interrupt() {
        lock.lock()
        interrupted = true
        lock.unlock()
    }

    func received() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return interrupted
    }
}

private struct ConfirmationInput {
    private var partial: [UInt8] = []
    private var discardLine = false
    private(set) var closed = false

    mutating func startPrompt() throws {
        if isatty(STDIN_FILENO) == 1 {
            guard tcflush(STDIN_FILENO, TCIFLUSH) == 0 else { throw PeakError("端末の事前入力を消去できません") }
            discardLine = false
        } else {
            for _ in 0..<16 {
                guard let bytes = try readAvailable() else {
                    discardLine = discardLine || !partial.isEmpty
                    partial.removeAll()
                    return
                }
                _ = lines(from: bytes, accepting: false)
            }
            throw PeakError("確認前の入力を消去できません")
        }
        partial.removeAll()
    }

    mutating func responds(to challenge: ConfirmationChallenge?) throws -> Bool {
        guard let bytes = try readAvailable() else { return false }
        return lines(from: bytes, accepting: challenge != nil).contains { $0 == challenge?.code }
    }

    private mutating func readAvailable() throws -> [UInt8]? {
        guard !closed else { return nil }
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, 0)
        if ready == 0 || (ready < 0 && errno == EINTR) { return nil }
        guard ready > 0, (descriptor.revents & Int16(POLLIN | POLLHUP)) != 0 else {
            throw PeakError("端末の入力を監視できません")
        }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = read(STDIN_FILENO, &buffer, buffer.count)
        if count < 0 && (errno == EINTR || errno == EAGAIN) { return nil }
        guard count >= 0 else { throw PeakError("端末の入力を読み取れません") }
        if count == 0 { closed = true; return nil }
        return Array(buffer.prefix(count))
    }

    private mutating func lines(from bytes: [UInt8], accepting: Bool) -> [String] {
        var result: [String] = []
        for byte in bytes {
            if byte == 10 {
                if accepting, !discardLine, let line = String(bytes: partial, encoding: .utf8) {
                    result.append(line.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                partial.removeAll(keepingCapacity: true)
                discardLine = false
            } else if !accepting || partial.count >= 64 {
                discardLine = true
            } else if !discardLine {
                partial.append(byte)
            }
        }
        return result
    }
}

private func describe(_ screen: DisplaySnapshot, detailed: Bool, diagnostic: Bool) {
    let value: String
    if let issue = screen.issue {
        value = issue
    } else {
        switch Result(catching: { try EDID(screen.registryEDID) }) {
        case .success(let edid):
            value = edid.maximumNits.map { String(format: "%.2f nits（コード %d）", $0, edid.maximumCode) }
                ?? "最大輝度は未指定"
        case .failure(let error): value = error.localizedDescription
        }
    }
    let number = screen.displayID.map { "画面 \($0)  " } ?? ""
    print("\(number)\(screen.selectionID)  \(screen.model)  \(value)")
    if screen.isBMDReceiver { print("  登録済み BMD HDMI・一時適用専用（400 / 800 / 3200 / 6400 / 10000 nits）") }
    if detailed {
        let virtual = screen.virtualMode.description
        print("  仮想モード \(virtual)、HDR \(screen.hdr.rawValue)、\(screen.displayMode)、潜在 EDR \(screen.potentialEDR)")
    }
    do { _ = try originalEDID(screen) }
    catch where error.localizedDescription != value { print("  \(error.localizedDescription)") }
    catch {}
    if diagnostic { screen.diagnostics.forEach { print("  \($0)") } }
}

private func runWhite(_ command: String, options: [String], environment: ExecutionEnvironment,
                      selection: String?) throws -> Int32 {
    var args = options
    if ["white-auto", "white-fit", "white-set", "white-apply"].contains(command) {
        guard let index = args.firstIndex(of: "--accept-risk") else { throw UsageError("--accept-risk が必要です") }
        args.remove(at: index)
    }
    let action: WhiteAction
    switch command {
    case "white-status": action = .status
    case "white-auto": action = .auto203
    case "white-apply": action = .apply
    case "white-restore": action = .restore
    case "white-fit", "white-set", "white-save":
        guard args.count == 1, let value = Double(args.removeFirst()), value.isFinite, value > 0 else {
            throw UsageError("正の有限な数値を 1 つ指定してください")
        }
        if command == "white-set" { action = .linear(Float(value)) }
        else if command == "white-fit" { action = .fit(value) }
        else { action = .save(value) }
    default: throw UsageError("不明な基準白コマンドです")
    }
    guard args.isEmpty else { throw UsageError("余分な引数があります") }
    let display = try selectDisplay(selection, in: environment.backend().displays())
    let status = try environment.white(action, for: display)
    print("\(display.model)  HDR Reference White (203 nits)  目標値・要実測")
    print("現在の線形設定 \(status.current)")
    if let estimate = status.auto203 {
        print(String(format: "簡易調整　推定上限 %.2f nits、203 nits 相当の線形設定 %.7f（実測なし）",
                     estimate.limit, estimate.linear))
    } else { print("簡易調整　利用不可") }
    if let original = status.original {
        print("元の線形設定 \(original)　復帰は white-restore --display \(display.selectionID)")
    } else { print("基準白の復帰記録なし") }
    if let saved = status.preset {
        print("保存値 \(saved.linear)　保存時の実測 \(saved.measured) nits")
    }
    return 0
}

private func printPreview(_ edid: EDID, _ preview: PeakPreview) {
    let current = edid.maximumNits.map { String(format: "%.2f nits", $0) } ?? "未指定"
    print(String(format: "現在 %@、希望 %.2f nits → %.2f nits（コード %d）",
                 current, preview.requested, preview.encoded, preview.code))
    if edid.needsMaximumInsertion { print("最大輝度欄を 1 バイト追加します") }
    if let old = preview.originalMinimum, let new = preview.encodedMinimum {
        print(String(format: "最低輝度の換算値 %.4f → %.4f nits", old, new))
    } else if let new = preview.encodedMinimum {
        print(String(format: "最低輝度の換算値 不明 → %.4f nits", new))
    } else { print("最低輝度は不明です") }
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

    if command == "bmd-register" || command == "bmd-unregister" {
        guard !demo else { throw UsageError("デモでは BMD の登録を変更できません") }
        let port: UUID?
        if command == "bmd-register" {
            guard args.count == 2, let uuid = UUID(uuidString: args[1]) else {
                throw UsageError("diagnose に表示された BMD の UUID を指定してください")
            }
            port = uuid
        } else {
            guard args.count == 1 else { throw UsageError("bmd-unregister は引数不要です") }
            port = nil
        }
        try RecoveryStore(root: RecoveryStore.standardRoot).setBMDPort(port)
        print(port == nil ? "BMD 接続先の登録を解除しました" : "BMD 接続先を登録しました。diagnose で照合してください")
        return 0
    }

    if command == "preview-file" {
        guard args.count == 3, let nits = Double(args[2]), nits.isFinite else {
            throw UsageError("preview-file EDID.bin NITS を指定してください")
        }
        let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: args[1]))
        defer { try? input.close() }
        // Read one byte beyond the maximum EDID length to detect oversized files.
        let edid = try EDID(input.read(upToCount: 256 * 128 + 1) ?? Data())
        let preview = try edid.preview(nits)
        printPreview(edid, preview)
        print("元の EDID SHA-256 \(digest(edid.data))")
        print("変更案 SHA-256 \(digest(preview.data))")
        return 0
    }

    let white = ["white-status", "white-auto", "white-fit", "white-set", "white-save", "white-apply", "white-restore"].contains(command)
    guard white || ["list", "status", "diagnose", "preview", "backup", "apply", "watch", "stop", "reset", "recover"].contains(command) else {
        throw UsageError("不明なコマンドです")
    }
    var options = Array(args.dropFirst())
    let takesNits = ["preview", "apply", "watch"].contains(command)
    let selects = white || takesNits || command == "backup"
    var selected: String?
    if selects, let start = options.firstIndex(of: "--display") {
        guard start + 1 < options.count else { throw UsageError("画面 ID を指定してください") }
        selected = options[start + 1]
        options.removeSubrange(start...start + 1)
    }

    if white {
        guard !demo || demoRoot != nil || command == "white-status" else {
            throw UsageError("基準白のデモは --demo-root DIR で保存先を共有してください")
        }
        let environment: ExecutionEnvironment = demo ? .demo(demoRoot ?? ExecutionEnvironment.newDemoRoot()) : .live
        return try runWhite(command, options: options, environment: environment, selection: selected)
    }
    let writes = command == "apply" || command == "watch"
    if writes {
        guard let consent = options.firstIndex(of: "--accept-risk") else { throw UsageError("--accept-risk が必要です") }
        options.remove(at: consent)
    }
    let nits: Double?
    if takesNits {
        guard options.count == 1, let value = Double(options[0]), value.isFinite else {
            throw UsageError("有限の nits 数値を 1 つ指定してください")
        }
        nits = value
    } else {
        guard options.isEmpty else { throw UsageError("余分な引数があります") }
        nits = nil
    }

    let root = demo ? (demoRoot ?? ExecutionEnvironment.newDemoRoot()) : nil
    let readOnly = ["list", "status", "diagnose", "preview"].contains(command)
    let environment = root.map(ExecutionEnvironment.demo) ?? .live
    defer {
        if !readOnly, demoRoot == nil, command != "backup", let root,
           FileManager.default.fileExists(atPath: root.path),
           (try? environment.recoveryStatus()) == "復旧記録なし" {
            try? FileManager.default.removeItem(at: root)
        }
    }
    if command == "stop" || command == "reset" {
        print(try environment.stop())
        return 0
    }
    if command == "recover" {
        print(try environment.checkRecovery() ?? "復旧対象はありません")
        return 0
    }
    if writes, !demo {
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1,
              tcgetpgrp(STDIN_FILENO) == getpgrp(), tcgetpgrp(STDOUT_FILENO) == getpgrp() else {
            throw UsageError("apply / watch には前面の対話端末に接続した標準入力と標準出力が必要です")
        }
    }
    if writes, let result = try environment.checkRecovery() {
        print(result)
        throw PeakError("前回の復旧を確認しました。対象を再選択してください")
    }
    var recoveryStatusFailed = false
    if readOnly {
        do { print(try environment.recoveryStatus()) }
        catch where command == "diagnose" {
            stderr("復旧記録を確認できません。\(error.localizedDescription)")
            recoveryStatusFailed = true
        }
    }
    let screens = try environment.backend().displays()
    if !selects {
        screens.forEach { describe($0, detailed: command != "list", diagnostic: command == "diagnose") }
        if screens.isEmpty { print("外付けディスプレイがありません") }
        if recoveryStatusFailed { return 1 }
        let eligible = screens.contains { (try? supportedEDID($0)) != nil }
        return command == "diagnose" || eligible ? 0 : 1
    }

    let screen: DisplaySnapshot
    do { screen = try selectDisplay(selected, in: screens) }
    catch where !screens.isEmpty { throw UsageError(error.localizedDescription) }
    if command == "backup" {
        print("バックアップ \(try environment.backup(screen).path)")
        return 0
    }
    if screen.virtualMode == .missing {
        print("仮想モードは不明です。現在の EDID を基準にします。")
    }
    guard let nits else { throw UsageError("nits 数値を指定してください") }
    let mode: SessionMode = command == "watch" ? .persistent : .temporary
    let preview = try screen.peakPreview(nits, mode: mode)
    printPreview(try originalEDID(screen), preview)
    if !writes { return 0 }

    let interrupt = InterruptState()
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let signals = [SIGINT, SIGTERM].map { number in
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { interrupt.interrupt() }
        source.resume()
        return source
    }
    defer { signals.forEach { $0.cancel() } }
    let request = ApplyRequest(snapshot: screen, nits: nits, mode: mode)
    let child = try MonitorProcess(environment: environment, request: request)
    do {
        var previous: String?
        var prompted: UUID?
        var replied: UUID?
        var input = ConfirmationInput()
        while true {
            if interrupt.received() {
                try child.stopAndWait()
                print("停止しました")
                return 130
            }
            var challenge: ConfirmationChallenge?
            if let state = try child.state() {
                if state.phase != .failed, state.message != previous { print(state.message); fflush(stdout); previous = state.message }
                switch state.phase {
                case .confirm:
                    guard let current = state.confirmation else { throw PeakError("確認要求を取得できません") }
                    if prompted != current.generation {
                        try input.startPrompt()
                        print("画面を確認できたら期限内に確認番号 \(current.code) を入力してください。")
                        fflush(stdout)
                        prompted = current.generation
                    }
                    if replied != current.generation { challenge = current }
                case .failed: throw PeakError(state.message)
                case .restored, .unchanged: return 0
                case .active, .sleeping, .starting: break
                }
            }
            if try input.responds(to: challenge), let challenge {
                try child.confirm(generation: challenge.generation)
                replied = challenge.generation
            }
            if input.closed, challenge != nil { throw PeakError("確認前に入力が閉じられました") }
            Thread.sleep(forTimeInterval: 0.1)
        }
    } catch {
        let failure = error.localizedDescription
        do { try child.stopAndWait() }
        catch where error.localizedDescription != failure {
            throw PeakError(failure + "\n" + error.localizedDescription)
        }
        throw PeakError(failure)
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if let worker = MonitorProcess.runWorker(arguments: arguments) { exit(worker) }
if arguments.first != "preview-file" { stderr(startupWarning) }
do { exit(try run(arguments)) }
catch let error as UsageError { stderr(error.localizedDescription + "\n" + help); exit(2) }
catch { stderr(error.localizedDescription); exit(1) }
