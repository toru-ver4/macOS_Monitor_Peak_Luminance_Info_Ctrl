import AppKit
import MonitorPeakCore
import SwiftUI

@MainActor
final class PeakModel: ObservableObject {
    let environment: ExecutionEnvironment
    @Published var screens: [DisplaySnapshot] = []
    @Published var selected = ""
    @Published var nits = "400"
    @Published var mode: SessionMode = .temporary
    @Published var notice = ""
    @Published var status: SessionStatus?
    @Published var active = false
    @Published private var activeBaseline: EDID?
    @Published var backupReady = false
    private var worker: MonitorProcess?
    private var timer: Timer?
    private var identificationPanels: [NSPanel] = []
    private var identificationTimer: Timer?

    init(environment: ExecutionEnvironment) { self.environment = environment }

    func start() {
        guard timer == nil else { return }
        let warning = NSAlert()
        warning.messageText = "HDR 検証ツールの使用前に"
        warning.informativeText = startupWarning
        warning.alertStyle = .warning
        warning.runModal()
        do {
            if let restored = try environment.checkRecovery() { notice = restored }
        } catch { notice = error.localizedDescription }
        guard load(initial: true) else { return }
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    var screen: DisplaySnapshot? { screens.first { $0.selectionID == selected } }

    var original: EDID? {
        if let activeBaseline { return activeBaseline }
        guard let screen else { return nil }
        return try? originalEDID(screen)
    }

    var preview: PeakPreview? {
        guard let original, let value = Double(nits) else { return nil }
        return try? original.preview(value)
    }

    @discardableResult
    func load(initial: Bool = false, updateNotice: Bool = true) -> Bool {
        do {
            let list = try environment.backend().displays()
            screens = list
            if screen == nil { selected = ""; backupReady = false }
            guard updateNotice else { return true }
            let eligible = list.contains { (try? originalEDID($0)) != nil }
            if !eligible {
                let reasons = list.compactMap { display -> String? in
                    do { _ = try originalEDID(display); return nil }
                    catch { return "\(display.model) \(display.selectionID)　\(error.localizedDescription)" }
                }
                let reason = list.isEmpty ? "外付けディスプレイがありません" : reasons.joined(separator: "\n")
                if initial { endUnsupported(reason); return false }
                notice = reason
            } else if list.count == 1, let only = list.first {
                selected = only.selectionID
                saveOriginal(only)
            } else if let screen {
                saveOriginal(screen)
            } else if notice.isEmpty {
                notice = "外付けディスプレイが複数あります。画面を識別して対象を選択してください。"
            }
            return true
        } catch {
            if initial { endUnsupported(error.localizedDescription); return false }
            if updateNotice { notice = error.localizedDescription }
            return false
        }
    }

    func choose(_ id: String) {
        selected = id
        backupReady = false
        if let screen {
            do { _ = try originalEDID(screen) }
            catch { endUnsupported(error.localizedDescription); return }
            notice = ""
            saveOriginal(screen)
        }
    }

    private func saveOriginal(_ screen: DisplaySnapshot) {
        backupReady = false
        do {
            let saved = try environment.backup(screen)
            let message = "バックアップ \(saved.path)"
            if !notice.contains(message) { notice = [notice, message].filter { !$0.isEmpty }.joined(separator: "\n") }
            backupReady = true
        } catch { notice = error.localizedDescription }
    }

    private func endUnsupported(_ reason: String) {
        let alert = NSAlert()
        alert.messageText = "通常起動を終了します"
        alert.informativeText = [notice, reason, "CLI の diagnose で診断し、復旧記録は stop または recover で照合できます。"]
            .filter { !$0.isEmpty }.joined(separator: "\n")
        alert.runModal()
        NSApp.terminate(nil)
    }

    func identify() {
        identificationTimer?.invalidate()
        hideIdentification()
        if environment.isDemo {
            notice = screens.map { "画面 \($0.displayID ?? 0)　\($0.model)　\($0.selectionID)" }.joined(separator: "\n")
            return
        }
        guard load(updateNotice: false) else { return }
        for screen in NSScreen.screens {
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            guard let display = screens.first(where: { $0.displayID == id }), let id else { continue }
            let bounds = screen.visibleFrame
            let frame = NSRect(x: bounds.midX - 155, y: bounds.midY - 50, width: 310, height: 100)
            let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.setFrame(frame, display: true)
            panel.level = .floating
            panel.ignoresMouseEvents = true
            panel.contentView = NSHostingView(rootView:
                VStack {
                    Text("画面 \(id)").font(.largeTitle.bold())
                    Text(display.selectionID).monospaced()
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            )
            panel.orderFrontRegardless()
            identificationPanels.append(panel)
        }
        identificationTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideIdentification() }
        }
    }

    private func hideIdentification() {
        identificationPanels.forEach { $0.orderOut(nil) }
        identificationPanels.removeAll()
    }

    func apply() {
        guard !active, backupReady, let screen, let original, let preview, let value = Double(nits) else { return }
        guard preview.data != original.data else { notice = "同じ輝度コードです"; return }
        hideIdentification()
        do {
            if let recovery = try environment.checkRecovery() {
                notice = recovery + "\n対象を再選択してください"
                load(updateNotice: false)
                backupReady = false
                return
            }
            worker = try MonitorProcess(environment: environment,
                                        request: ApplyRequest(snapshot: screen, nits: value, mode: mode))
            activeBaseline = original
            active = true
            status = nil
            notice = "監視プロセスを起動中です"
        } catch { notice = error.localizedDescription }
    }

    func poll() {
        guard let worker else { return }
        // If the worker exits during this poll, the next poll can still collect its final state.
        let wasRunning = worker.running
        do {
            if let current = try worker.state() {
                if current.phase != status?.phase || current.message != status?.message {
                    notice = current.message
                    load(updateNotice: false)
                }
                status = current
            }
            if !wasRunning { finish() }
        } catch { notice = error.localizedDescription; finish() }
    }

    private func finish() {
        worker = nil
        active = false
        status = nil
        activeBaseline = nil
        load(updateNotice: false)
    }

    func confirm(_ generation: UUID) {
        do { try worker?.confirm(generation: generation) }
        catch { notice = error.localizedDescription }
    }

    func stop() {
        do {
            if let worker { try worker.stop() }
            else { notice = try environment.stop(); load(updateNotice: false) }
        } catch { notice = error.localizedDescription }
    }

    func recover() {
        do { notice = try environment.checkRecovery() ?? "復旧対象はありません"; load(updateNotice: false) }
        catch { notice = error.localizedDescription }
    }

    func terminate() {
        do { try worker?.stopAndWait() }
        catch {
            let alert = NSAlert()
            alert.messageText = "解除の結果を確認できません"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        if environment.isDemo, let store = try? RecoveryStore(root: environment.root),
           (try? store.hasRecoveryRecord()) == false {
            try? FileManager.default.removeItem(at: environment.root)
        }
    }

    func openBackups() {
        let directory = environment.root.appendingPathComponent("Backups", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) { notice = "まだバックアップがありません"; return }
        if !NSWorkspace.shared.open(directory) { notice = "Finder でバックアップを開けませんでした" }
    }
}

@MainActor
final class PeakDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (() -> Void)?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        onTerminate?()
        return .terminateNow
    }
}

struct PeakWindow: View {
    @ObservedObject var model: PeakModel
    @State private var consent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.environment.isDemo ? "MonitorPeak デモ" : "MonitorPeak").font(.largeTitle.bold())
            HStack {
                Picker("外付けディスプレイ", selection: Binding(get: { model.selected }, set: model.choose)) {
                    Text("選択してください").tag("")
                    ForEach(model.screens, id: \.selectionID) {
                        Text("画面 \($0.displayID ?? 0)　\($0.model)　\($0.selectionID)").tag($0.selectionID)
                    }
                }.disabled(model.active)
                Button("更新") { model.load() }.disabled(model.active)
                Button("画面を識別", action: model.identify).disabled(model.active || model.screens.isEmpty)
            }
            if model.screen?.virtualMode == .missing {
                Text("仮想モードは不明です。適用前後の EDID を比較します。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let screen = model.screen, let current = try? EDID(screen.registryEDID) {
                HStack {
                    value("適用前のピーク", code: model.original?.maximumCode)
                    Spacer()
                    value("現在のピーク", code: current.maximumCode)
                }
            }
            HStack {
                TextField("希望値", text: $model.nits).textFieldStyle(.roundedBorder).frame(width: 120)
                Text("nits")
                if let original = model.original {
                    let low = Double(original.averageCode ?? 1)
                    let high = 255.0
                    if low < high {
                        Slider(value: Binding(
                            get: { Double(model.preview?.code ?? original.maximumCode) },
                            set: { model.nits = String(EDID.nits(UInt8($0))) }
                        ), in: low...high, step: 1)
                        .accessibilityLabel("最大輝度コード")
                    }
                }
            }.disabled(model.active)
            if let preview = model.preview {
                Text(String(format: "符号化後 %.2f nits（コード %d）", preview.encoded, preview.code))
                if let old = preview.originalMinimum, let new = preview.encodedMinimum {
                    Text(String(format: "最低輝度の換算値 %.4f → %.4f nits", old, new))
                } else { Text("最低輝度は不明です") }
            }
            Picker("モード", selection: $model.mode) {
                Text("Temporary（一時）").tag(SessionMode.temporary)
                Text("Persistent（復帰時の再適用は一度まで）").tag(SessionMode.persistent)
            }.disabled(model.active)
            HStack {
                Button("適用") { consent = true }
                    .disabled(!model.backupReady || model.preview == nil || model.active)
                Button("再適用を停止して解除", action: model.stop)
                Button("バックアップを Finder で開く", action: model.openBackups)
            }
            if let challenge = model.status?.confirmation, model.status?.phase == .confirm {
                Button("画面を確認しました（15 秒以内）") { model.confirm(challenge.generation) }
                    .buttonStyle(.borderedProminent)
            }
            ScrollView {
                Text(model.notice).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(minHeight: 86)
        }
        .padding(24)
        .frame(minWidth: 580, minHeight: 440)
        .confirmationDialog("画面を確認できる状態で適用しますか？", isPresented: $consent, titleVisibility: .visible) {
            Button("リスクに同意して適用", action: model.apply)
            Button("キャンセル", role: .cancel) {}
        } message: { Text("適用後、15 秒以内に画面を確認してください。") }
    }

    private func value(_ label: String, code: UInt8?) -> some View {
        VStack(alignment: .leading) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(code.map { String(format: "%.2f nits", EDID.nits($0)) } ?? "不明").font(.title2.monospacedDigit())
        }
    }
}

struct PeakApp: App {
    static var environment = ExecutionEnvironment.live
    @NSApplicationDelegateAdaptor(PeakDelegate.self) private var delegate
    @StateObject private var model = PeakModel(environment: Self.environment)

    var body: some Scene {
        Window("MonitorPeak", id: "main") {
            PeakWindow(model: model)
                .onAppear {
                    delegate.onTerminate = model.terminate
                    model.start()
                }
        }
        MenuBarExtra("MonitorPeak", systemImage: "sun.max") {
            PeakMenu(model: model)
        }
    }
}

struct PeakMenu: View {
    @ObservedObject var model: PeakModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("設定を開く") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        if let challenge = model.status?.confirmation, model.status?.phase == .confirm {
            Button("画面を確認しました") { model.confirm(challenge.generation) }
        }
        Button("再適用を停止して解除", action: model.stop)
        Button("復旧記録を照合", action: model.recover).disabled(model.active)
        Button("終了") { NSApp.terminate(nil) }
    }
}

let args = Array(CommandLine.arguments.dropFirst())
if let worker = MonitorProcess.runWorker(arguments: args) { exit(worker) }
do {
    if args == ["--demo"] { PeakApp.environment = .demo(try ExecutionEnvironment.demoDirectory()) }
    else if !args.isEmpty { throw PeakError("使い方  MonitorPeak [--demo]") }
    PeakApp.main()
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(2)
}
