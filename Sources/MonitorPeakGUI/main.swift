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
    @Published var originalCode: UInt8?
    private var worker: MonitorProcess?
    private var timer: Timer?

    init(environment: ExecutionEnvironment) { self.environment = environment }

    func start() {
        guard timer == nil else { return }
        load(initial: true)
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    var screen: DisplaySnapshot? { screens.first { $0.selectionID == selected } }

    var original: EDID? {
        guard let screen else { return nil }
        return try? originalEDID(screen)
    }

    var preview: PeakPreview? {
        guard let original, let value = Double(nits) else { return nil }
        return try? original.preview(value)
    }

    func load(initial: Bool = false, updateNotice: Bool = true) {
        do {
            if initial, let restored = try environment.checkRecovery() { notice = restored }
            let list = try environment.backend().displays()
            screens = list
            if !list.contains(where: { $0.selectionID == selected }) { selected = "" }
            if list.count == 1, let only = list.first { selected = only.selectionID }
            if updateNotice {
                if list.isEmpty { notice = "個体・接続を照合できる外付け候補がありません" }
                else if let screen, !screen.virtualMode { _ = try originalEDID(screen) }
            }
        } catch { if updateNotice { notice = error.localizedDescription } }
    }

    func choose(_ id: String) {
        selected = id
        originalCode = nil
        notice = ""
        if let screen {
            do { _ = try originalEDID(screen) }
            catch { notice = error.localizedDescription }
        }
    }

    func apply() {
        guard !active, let screen, let original, let preview, let value = Double(nits) else { return }
        guard preview.data != original.data else { notice = "同じ輝度コードです"; return }
        do {
            if let recovery = try environment.checkRecovery() {
                notice = recovery + "\n対象を再選択してください"
                load(updateNotice: false)
                return
            }
            worker = try MonitorProcess(environment: environment,
                                        request: ApplyRequest(snapshot: screen, nits: value, mode: mode))
            originalCode = original.maximumCode
            active = true
            status = nil
            notice = "監視プロセスを起動中です"
        } catch { notice = error.localizedDescription }
    }

    func poll() {
        guard let worker else { return }
        do {
            if let current = try worker.state() {
                if current.phase != status?.phase || current.message != status?.message {
                    notice = current.message
                    load(updateNotice: false)
                }
                status = current
            }
            if !worker.running { finish() }
        } catch { notice = error.localizedDescription; finish() }
    }

    private func finish() {
        worker = nil
        active = false
        status = nil
        originalCode = nil
        load(updateNotice: false)
    }

    func confirm() {
        do { try worker?.confirm() }
        catch { notice = error.localizedDescription }
    }

    func stop() {
        do {
            if let worker { try worker.stop() }
            else { notice = try environment.stop(); load(updateNotice: false) }
        } catch { notice = error.localizedDescription }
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
    @State private var warning = true
    @State private var consent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.environment.isDemo ? "MonitorPeak デモ" : "MonitorPeak").font(.largeTitle.bold())
            HStack {
                Picker("外付けディスプレイ", selection: Binding(get: { model.selected }, set: model.choose)) {
                    Text("選択してください").tag("")
                    ForEach(model.screens, id: \.selectionID) {
                        Text("\($0.model)  \($0.selectionID)").tag($0.selectionID)
                    }
                }.disabled(model.active)
                Button("更新") { model.load() }.disabled(model.active)
            }
            if let screen = model.screen, let current = try? EDID(screen.registryEDID) {
                HStack {
                    value("元のピーク", code: model.originalCode ?? (screen.virtualMode ? nil : current.maximumCode))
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
                Text("Persistent（起動中に監視）").tag(SessionMode.persistent)
            }.disabled(model.active)
            HStack {
                Button("適用") { consent = true }
                    .disabled(warning || model.preview == nil || model.active)
                Button("再適用を停止して解除", action: model.stop)
                Button("バックアップを Finder で開く", action: model.openBackups)
            }
            if model.status?.phase == .confirm {
                Button("画面を確認しました（15 秒以内）", action: model.confirm)
                    .buttonStyle(.borderedProminent)
            }
            ScrollView {
                Text(model.notice).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(minHeight: 86)
        }
        .padding(24)
        .frame(minWidth: 580, minHeight: 440)
        .alert("起動時の警告", isPresented: $warning) {
            Button("閉じる", role: .cancel) {}
        } message: { Text(startupWarning) }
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
        if model.status?.phase == .confirm {
            Button("画面を確認しました", action: model.confirm)
        }
        Button("再適用を停止して解除", action: model.stop)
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
