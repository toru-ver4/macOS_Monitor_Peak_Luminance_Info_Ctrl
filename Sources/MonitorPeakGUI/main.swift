import AppKit
import MonitorPeakCore
import SwiftUI

@MainActor
final class PeakModel: ObservableObject {
    let environment: ExecutionEnvironment
    @Published var screens: [DisplaySnapshot] = []
    @Published var selected = ""
    static let presets = [400, 600, 1000, 2000, 4000, 10000]
    @Published var preset = 400 {
        didSet { customInput = .text(String(preset)) }
    }
    @Published var custom = false
    @Published var customInput = CustomInput.text("400")

    enum CustomInput {
        case text(String)
        case slider(UInt8)

        var value: Double? {
            switch self {
            case .text(let text): return Double(text.trimmingCharacters(in: .whitespaces))
            case .slider(let code): return EDID.nits(code)
            }
        }

        var label: String {
            switch self {
            case .text(let text): return text
            case .slider(let code): return String(format: "%.2f", EDID.nits(code))
            }
        }
    }
    @Published var mode: SessionMode = .temporary
    @Published var notice = ""
    @Published var status: SessionStatus?
    @Published var active = false
    @Published private var activeBaseline: EDID?
    @Published var backupReady = false
    @Published var whiteTab = false
    @Published var autoWithPeak = false
    @Published var whiteResult = ""
    private var pendingWhite: DisplaySnapshot?
    @Published var whiteState: WhiteStatus?
    @Published var whiteNotice = ""
    @Published var measured = ""
    @Published var linear = ""
    private let whiteOwner = UUID()
    private var adjusted: [String: DisplaySnapshot] = [:]

    func readWhite() {
        measured = ""
        linear = ""
        whiteState = nil
        whiteNotice = ""
        guard let screen else { return }
        do {
            let state = try environment.white(.status, for: screen)
            whiteState = state
            linear = String(state.current)
        } catch { whiteNotice = error.localizedDescription }
    }

    func adjustWhite(_ action: WhiteAction) {
        guard let screen else { return }
        switch action {
        case .auto203, .fit, .linear, .apply: adjusted[screen.identity.device] = screen
        default: break
        }
        do {
            let expected: Float?
            switch action {
            case .fit, .save: expected = whiteState?.current
            default: expected = nil
            }
            let state = try environment.white(action, for: screen, owner: whiteOwner, expected: expected)
            whiteState = state
            linear = String(state.current)
            measured = ""
            switch action {
            case .auto203:
                whiteNotice = "簡易調整を適用しました。203 nits は推定値です。"
            case .save: whiteNotice = "この画面の設定と実測値を保存しました。"
            case .restore:
                adjusted.removeValue(forKey: screen.identity.device)
                whiteNotice = "調整開始前の線形設定に戻しました。"
            default: whiteNotice = "線形設定を読み戻しました。同じパッチを再測定してください。"
            }
        } catch {
            let message = error.localizedDescription
            readWhite()
            whiteNotice = message
        }
        whiteResult = whiteNotice
    }

    private func restoreWhites() {
        for display in adjusted.values {
            do { _ = try environment.white(.restore, for: display, owner: whiteOwner, automatic: true) }
            catch {
                let alert = NSAlert()
                alert.messageText = display.model + " の基準白を復元できませんでした"
                alert.informativeText = error.localizedDescription + "\n再接続後に基準白の「元の設定に戻す」または white-restore を使ってください。"
                alert.runModal()
            }
        }
    }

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
        do {
            let pending = try screens.filter { try environment.whiteRestoreAvailable(for: $0) }
            if !pending.isEmpty {
                let names = pending.map(\.model).joined(separator: "、")
                let hint = "\(names) に基準白の復帰記録があります。HDR Reference White (203 nits) で「元の設定に戻す」を選べます。"
                notice = [hint, notice].filter { !$0.isEmpty }.joined(separator: "\n")
            }
        } catch { notice += "\n基準白の記録を確認できません。\(error.localizedDescription)" }
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    var screen: DisplaySnapshot? { screens.first { $0.selectionID == selected } }
    var isBMD: Bool { screen?.isBMDReceiver == true }

    var original: EDID? {
        if let activeBaseline { return activeBaseline }
        guard let screen else { return nil }
        return try? originalEDID(screen)
    }

    var preview: PeakPreview? {
        guard let original, let value = custom ? customInput.value : Double(preset) else { return nil }
        if isBMD && !active { return try? screen?.peakPreview(value, mode: mode, rounding: .atLeast) }
        return try? original.preview(value, rounding: .atLeast)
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
            _ = try environment.backup(screen)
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
        guard !active, backupReady, let screen, let original, let preview else { return }
        guard preview.data != original.data else { notice = "同じ輝度コードです"; return }
        hideIdentification()
        do {
            if let recovery = try environment.checkRecovery() {
                notice = recovery + "\n対象を再選択してください"
                load(updateNotice: false)
                backupReady = false
                return
            }
            _ = try screen.peakPreview(preview.encoded, mode: mode)
            worker = try MonitorProcess(environment: environment,
                                        request: ApplyRequest(snapshot: screen, nits: preview.encoded, mode: mode))
            pendingWhite = autoWithPeak && !isBMD ? screen : nil
            whiteResult = ""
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
                let firstConfirmation = status?.phase == .confirm && current.phase == .active
                status = current
                if firstConfirmation, let target = pendingWhite {
                    pendingWhite = nil
                    if wasRunning, let screen, screen.identity == target.identity,
                       screen.registryEDID == preview?.data {
                        adjustWhite(.auto203)
                    } else {
                        whiteResult = "ピークの適用先を再確認できず、基準白は変更していません。"
                    }
                }
            }
            if !wasRunning { finish() }
        } catch { notice = error.localizedDescription; finish() }
    }

    private func finish() {
        pendingWhite = nil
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
        pendingWhite = nil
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
        restoreWhites()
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
    @State private var manualWhite = false
    @State private var skippedWhite = false

    private var unchanged: Bool {
        guard let preview = model.preview else { return false }
        return preview.code == model.original?.maximumCode
    }

    private var phaseLabel: String {
        switch model.status?.phase {
        case .confirm: return "画面を確認"
        case .active: return "適用中"
        case .sleeping: return "復帰待ち"
        case .failed: return "要確認"
        case .restored: return "解除済み"
        case .unchanged: return "変更なし"
        case .starting: return "準備中"
        case nil:
            if model.active { return "処理中" }
            if model.screen == nil { return "未選択" }
            return model.backupReady ? "待機中" : "要確認"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            workflow
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 16) {
                    if peakApplied && !model.whiteTab {
                        appliedSummary
                    } else {
                        if peakApplied {
                            step(1, "調整する画面を確認する")
                            row("仮想 EDID の適用先", targetName)
                        } else {
                            displayStep
                        }
                        Divider()
                        if model.whiteTab {
                            whiteSteps
                        } else {
                            peakStep
                            Divider()
                            modeStep
                            Spacer(minLength: 0)
                            applyControls
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary))
                VStack(alignment: .leading, spacing: 14) {
                    if model.whiteTab { whiteReadout }
                    else {
                        readout
                        activity
                    }
                }
                .frame(width: 298)
            }
        }
        .onChange(of: model.whiteTab) { _, showing in if showing { model.readWhite() } }
        .onChange(of: model.selected) { _, _ in
            model.autoWithPeak = false
            if model.isBMD {
                model.whiteTab = false
                model.mode = .temporary
                model.custom = false
                model.preset = 400
            } else if !PeakModel.presets.contains(model.preset) {
                model.preset = 400
            }
            model.whiteResult = ""
            if model.whiteTab { model.readWhite() }
        }
        .onChange(of: model.status?.phase) { _, phase in
            if phase == .confirm {
                model.whiteTab = false
                skippedWhite = false
            } else if model.whiteTab { model.readWhite() }
        }
        .padding(20)
        .frame(minWidth: 824, minHeight: 610)
        .confirmationDialog("画面を確認できる状態で適用しますか？", isPresented: $consent, titleVisibility: .visible) {
            Button("リスクに同意して適用", action: model.apply)
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text(model.autoWithPeak
                 ? "15 秒以内に画面を確認すると、基準白も約 203 nits に調整します。基準白は別途「元の設定に戻す」で解除します。"
                 : "適用後、15 秒以内に画面を確認してください。確認しないと自動で解除を試みます。")
        }
    }

    private var peakApplied: Bool { model.active && model.status?.phase == .active }

    private var targetName: String {
        guard let screen = model.screen else { return "—" }
        guard let id = screen.displayID else { return screen.model }
        return "画面 \(id)　\(screen.model)"
    }

    private var workflow: some View {
        HStack(spacing: 12) {
            destination(white: false, title: "ピーク輝度の設定",
                        detail: peakApplied ? "仮想 EDID を適用中" : "仮想 EDID で最大輝度を指定")
            Image(systemName: "arrow.right").font(.title3.weight(.semibold))
                .foregroundStyle(.secondary).accessibilityHidden(true)
            destination(white: true, title: "基準白の調整", detail: "HDR Reference White (203 nits)")
                .disabled(model.isBMD)
        }
    }

    private func destination(white: Bool, title: String, detail: String) -> some View {
        let selected = model.whiteTab == white
        return Button { model.whiteTab = white } label: {
            HStack(spacing: 12) {
                Image(systemName: white ? "slider.horizontal.3" : "sun.max")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(title).font(.title3.weight(.semibold))
                        if white {
                            Text("任意").font(.caption.bold()).padding(.horizontal, 7).padding(.vertical, 2)
                                .background(.quaternary, in: Capsule())
                        } else if model.environment.isDemo {
                            Text("デモ").font(.caption.bold())
                        }
                    }
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if !white && peakApplied {
                    Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green)
                }
            }
            .padding(.horizontal, 18).frame(maxWidth: .infinity, minHeight: 66)
            .background(selected ? Color.accentColor.opacity(0.10) : Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .stroke(selected ? Color.accentColor : Color.secondary.opacity(0.28), lineWidth: selected ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.active && !peakApplied)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var appliedSummary: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("仮想 EDID を適用しました", systemImage: "checkmark.circle.fill")
                .font(.title2.bold()).foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 10) {
                row("ディスプレイ", targetName)
                row("ピーク輝度", model.preview.map { String(format: "%.2f nits", $0.encoded) } ?? "—")
                row("適用方法", model.mode == .temporary ? "一時適用" : "復帰時に再適用")
            }
            Divider()
            if model.isBMD {
                Text("BMD HDMI への一時適用中です。解除すると元の EDID に戻ります。")
            } else if !model.whiteResult.isEmpty {
                Label("基準白の調整結果", systemImage: "slider.horizontal.3").font(.headline)
                Text(model.whiteResult).textSelection(.enabled)
                Button("基準白の確認・調整へ") { model.whiteTab = true }
                    .controlSize(.large)
            } else if skippedWhite {
                Text("基準白の調整はスキップしました。").foregroundStyle(.secondary)
                Button("基準白の調整へ") { model.whiteTab = true }.controlSize(.large)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("白の明るさも調整しますか？").font(.title3.bold())
                    Text("ピーク輝度だけでは基準白の明るさは決まりません。必要に応じて、203 nits を目安に調整できます。")
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("このまま使う") { skippedWhite = true }
                        Spacer()
                        Button { model.whiteTab = true } label: {
                            HStack {
                                Text("基準白の調整へ")
                                Image(systemName: "arrow.right")
                            }
                        }.buttonStyle(.borderedProminent)
                    }.controlSize(.large).padding(.top, 4)
                }
                .padding(18).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            }
            Spacer(minLength: 0)
            if !model.isBMD {
                Text("基準白の復元は「基準白の調整」→「元の設定に戻す」で行います。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Button("再適用を停止して解除", action: model.stop).controlSize(.large)
        }
    }

    private func step(_ number: Int, _ title: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "\(number).circle.fill").font(.title2).foregroundStyle(.tint)
                .accessibilityLabel("手順 \(number)")
            Text(title).font(.headline)
        }
    }

    private var displayStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            step(1, "外付けディスプレイを選ぶ")
            HStack {
                Picker("外付けディスプレイ", selection: Binding(get: { model.selected }, set: model.choose)) {
                    Text("選択してください").tag("")
                    ForEach(model.screens, id: \.selectionID) {
                        Text("画面 \($0.displayID ?? 0)　\($0.model)　\($0.selectionID)").tag($0.selectionID)
                    }
                }.labelsHidden().frame(minWidth: 160, maxWidth: .infinity)
                Button("画面を識別", action: model.identify).disabled(model.screens.isEmpty)
                Button("更新", systemImage: "arrow.clockwise") {
                    model.load()
                    if model.whiteTab { model.readWhite() }
                }
                    .labelStyle(.iconOnly).help("接続中の画面を再取得")
            }.disabled(model.active)
        }
    }

    private var measuredValue: Double? {
        guard let value = Double(model.measured), value.isFinite, value > 0 else { return nil }
        return value
    }

    @ViewBuilder private var whiteSteps: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                step(2, "基準白を調整する")
                Spacer()
                Picker("調整方法", selection: $manualWhite) {
                    Text("簡易調整").tag(false)
                    Text("測色・手動").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 192)
            }
            if manualWhite { measuredSteps }
            else { simpleSteps }
        }
        .textFieldStyle(.roundedBorder)
        Spacer(minLength: 0)
        HStack {
            Button("元の設定に戻す") { model.adjustWhite(.restore) }
                .disabled(model.whiteState?.original == nil)
            Spacer()
            Button("設定を再取得", action: model.readWhite)
        }.controlSize(.large)
    }

    @ViewBuilder private var simpleSteps: some View {
        if let estimate = model.whiteState?.auto203 {
            Text("測色器なしで、macOS が報告する輝度情報から設定値を推定します。")
                .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
            row("推定に使う白の上限", String(format: "%.2f nits", estimate.limit))
            row("203 nits 相当の線形設定", String(format: "%.7f", estimate.linear))
            Button("約 203 nits に簡易調整") { model.adjustWhite(.auto203) }
                .buttonStyle(.borderedProminent).controlSize(.large)
        } else {
            Text(model.screen == nil ? "外付け画面を選んでください。" : "輝度情報を確認できません。「設定を再取得」または「測色・手動」をお試しください。")
                .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
        }
        Divider().padding(.vertical, 6)
        step(3, "必要に応じて測色済みの値を使う")
        Text("簡易調整で保存値は変わりません。デスクトップ全体の明るさが変わります。")
            .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
        Button("保存した設定を適用") { model.adjustWhite(.apply) }
            .disabled(model.whiteState?.preset == nil)
    }

    private var measuredSteps: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("表示アプリで PQ 203 nits のパッチを開き、測色器で測った値を入力します。")
                .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
            HStack {
                TextField("実測値", text: $model.measured).frame(width: 96)
                Text("nits")
                Spacer()
                Button("203 nits に近づける") {
                    if let value = measuredValue { model.adjustWhite(.fit(value)) }
                }.disabled(measuredValue == nil)
                .buttonStyle(.borderedProminent)
            }
            HStack {
                Text("線形設定")
                TextField("0.001 〜 1", text: $model.linear).frame(width: 108)
                Slider(value: Binding(
                    get: { min(1, max(0.001, Double(model.linear) ?? 0.05)) },
                    set: { model.linear = String(format: "%.6f", $0) }
                ), in: 0.001...1).accessibilityLabel("基準白の線形設定")
                Button("試す") {
                    if let value = Float(model.linear) { model.adjustWhite(.linear(value)) }
                }.disabled(!(0.001...1.0).contains(Double(model.linear) ?? 0))
            }
            Text("通常のデスクトップにも影響します。線形設定は単位のない値です。")
                .font(.callout).foregroundStyle(.secondary)
            Divider().padding(.vertical, 4)
            step(3, "再測定して設定を保存する")
            Text("目標に合ったら、上の実測値を入れ直して現在の設定を保存します。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("現在の設定を保存") {
                    if let value = measuredValue { model.adjustWhite(.save(value)) }
                }.disabled(measuredValue == nil)
                Button("保存した設定を適用") { model.adjustWhite(.apply) }
                    .disabled(model.whiteState?.preset == nil)
            }
        }
        .disabled(model.whiteState == nil)
    }

    private var whiteReadout: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                Label("HDR Reference White (203 nits)", systemImage: "scope").font(.headline)
                Text("203 nits は目標値です。画面の発光輝度は測色器で確認してください。")
                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                Divider()
                row("調整前の線形設定", model.whiteState.map { String($0.original ?? $0.current) } ?? "—")
                row("現在の線形設定", model.whiteState.map { String($0.current) } ?? "—")
                if manualWhite, let measuredValue, let state = model.whiteState {
                    row("補正案", (try? state.estimate(measured: measuredValue)).map { String($0) } ?? "範囲外")
                }
                Divider()
                if let saved = model.whiteState?.preset {
                    row("保存した線形設定", String(saved.linear))
                    row("保存時の実測値", String(format: "%.2f nits", saved.measured))
                } else {
                    Text("この画面の保存値はありません。").foregroundStyle(.secondary)
                }
            }
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.accentColor.opacity(0.18)))
            VStack(alignment: .leading, spacing: 10) {
                Text("ステータス").font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if !model.whiteNotice.isEmpty { Text(model.whiteNotice) }
                        if model.whiteState?.original != nil {
                            Text("復帰用の設定があります。「元の設定に戻す」で調整前の値を復元できます。")
                        }
                        Text("このアプリでの調整は終了時に復元を試みます。ピーク輝度の解除は別操作です。")
                            .foregroundStyle(.secondary)
                        if model.active { Text("ピーク輝度　" + phaseLabel) }
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
            }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary))
        }
    }

    private var peakStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                step(2, "ピーク輝度を選ぶ")
                Spacer()
                if model.isBMD {
                    Label("登録済み BMD HDMI", systemImage: "checkmark.shield").font(.callout)
                } else {
                    Picker("指定方法", selection: $model.custom) {
                        Text("プリセット").tag(false)
                        Text("カスタム").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 186)
                }
            }
            Group {
                if model.custom && !model.isBMD {
                    customInput
                } else {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                        ForEach(model.isBMD ? DisplaySnapshot.bmdPresets : PeakModel.presets, id: \.self) { nits in
                            presetButton(nits)
                        }
                    }
                }
            }.frame(height: 80)
            Text("指定値以上で最も近い値に切り上げます。発光輝度の実測値ではありません。")
                .font(.callout).foregroundStyle(.secondary)
        }.disabled(model.active)
    }

    private func presetButton(_ nits: Int) -> some View {
        let chosen = model.preset == nits
        let valid = model.original.map { (try? $0.preview(Double(nits), rounding: .atLeast)) != nil } ?? false
        return Button {
            model.preset = nits
        } label: {
            HStack(spacing: 4) {
                if chosen { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.tint) }
                Text(verbatim: "\(nits) nits").monospacedDigit().fontWeight(chosen ? .semibold : .regular)
            }
            .frame(maxWidth: .infinity, minHeight: 36)
            .foregroundStyle(Color.primary)
            .background(chosen ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(chosen ? Color.accentColor : .clear, lineWidth: 1.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!valid).opacity(valid ? 1 : 0.45)
        .accessibilityAddTraits(chosen ? [.isSelected] : [])
        .help(valid ? "\(nits) nits を選択" : "画面の選択と全画面平均輝度の下限を確認してください")
    }

    private var customInput: some View {
        let low = model.original?.averageCode ?? 1
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("希望値")
                TextField("希望値", text: Binding(get: { model.customInput.label },
                    set: { model.customInput = .text($0) }))
                    .textFieldStyle(.roundedBorder).frame(width: 102).monospacedDigit()
                Text("nits")
                Spacer()
                Text(String(format: "%.2f 〜 %.2f nits", EDID.nits(low), EDID.nits(255)))
                    .font(.callout).foregroundStyle(.secondary)
            }
            if low < 255 {
                Slider(value: Binding(
                    get: { Double(max(low, model.preview?.code ?? model.original?.maximumCode ?? low)) },
                    set: { model.customInput = .slider(UInt8($0.rounded())) }
                ), in: Double(low)...255, step: 1)
                .accessibilityLabel("最大輝度コード")
                .accessibilityValue("\(model.customInput.label) nits")
            } else {
                Text("全画面平均が上限に達しているため、変更できません。")
            }
        }
    }

    private var modeStep: some View {
        VStack(alignment: .leading, spacing: 9) {
            step(3, "適用方法を選ぶ")
            if model.isBMD {
                Text("BMD HDMI は一時適用専用です。復帰時の再適用と基準白の調整は行いません。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Picker("適用方法", selection: $model.mode) {
                    Text("一時適用").tag(SessionMode.temporary)
                    Text("復帰時に再適用").tag(SessionMode.persistent)
                }.pickerStyle(.segmented).labelsHidden().disabled(model.active)
                Text(model.mode == .temporary
                     ? "スリープから復帰しても再適用しません。"
                     : "アプリ起動中に限り、スリープ復帰後に一度だけ再適用します。")
                    .font(.callout).foregroundStyle(.secondary)
                Toggle("画面の確認後に基準白も約 203 nits に簡易調整", isOn: $model.autoWithPeak)
                    .disabled(model.active || model.screen == nil)
                    .help("対応する外付け画面の明るさを変更します。基準白の解除は別操作です。")
            }
        }
    }

    private var applyControls: some View {
        HStack(spacing: 10) {
            Button("再適用を停止して解除", action: model.stop)
            Spacer()
            if let challenge = model.status?.confirmation, model.status?.phase == .confirm {
                Button("画面を確認しました（15 秒以内）") { model.confirm(challenge.generation) }
                    .buttonStyle(.borderedProminent)
            } else {
                Button { consent = true } label: {
                    Text(model.active ? phaseLabel : "仮想 EDID を適用").frame(minWidth: 86)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.backupReady || model.preview == nil || model.active || unchanged)
            }
        }.controlSize(.large)
    }

    private func peakLabel(_ edid: EDID?) -> String {
        guard let edid else { return "—" }
        return edid.maximumNits.map { String(format: "%.2f nits", $0) } ?? "未指定"
    }

    private var readout: some View {
        let current = model.screen.flatMap { try? EDID($0.registryEDID) }
        return VStack(alignment: .leading, spacing: 11) {
            Label("ピーク輝度", systemImage: "sun.max").font(.headline)
            row("適用前", peakLabel(model.original))
            row("現在の EDID", peakLabel(current))
            Divider()
            if let preview = model.preview {
                row("希望値", String(format: "%.2f nits", preview.requested))
                Text(peakApplied ? "EDID に設定した値" : "EDID に設定する値").foregroundStyle(.secondary).font(.callout)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(String(format: "%.2f", preview.encoded)).font(.system(size: 30, weight: .semibold, design: .rounded))
                    Text("nits")
                    Spacer()
                    Text("コード \(preview.code)").font(.callout).foregroundStyle(.secondary)
                }.monospacedDigit()
                if unchanged {
                    Text("適用前と同じ値です。").font(.callout)
                } else if model.original?.needsMaximumInsertion == true {
                    Text(peakApplied ? "最大輝度欄を追加しました。" : "最大輝度欄を 1 バイト追加します。").font(.callout)
                } else if let old = preview.originalMinimum, let new = preview.encodedMinimum {
                    Text(String(format: "最低輝度 %.4f → %.4f nits", old, new))
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                } else if let new = preview.encodedMinimum {
                    Text(String(format: "最低輝度 不明 → %.4f nits", new)).font(.callout).monospacedDigit()
                } else { Text("最低輝度は不明です").font(.callout) }
            } else if let original = model.original {
                Text(String(format: "%.2f 〜 %.2f nits の範囲で指定してください。",
                            EDID.nits(original.averageCode ?? 1), EDID.nits(255)))
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("画面を選ぶと設定値を確認できます。").foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.accentColor.opacity(0.18)))
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit().fontWeight(.medium)
        }
    }

    private var activityMessage: String {
        // The GUI already offers a Finder button. Keep display and ICC changes visible.
        guard model.backupReady, peakApplied || model.status?.phase == .confirm,
              model.notice == model.status?.message else { return model.notice }
        return model.notice.components(separatedBy: "\n")
            .filter { !$0.hasPrefix("バックアップ /") && !$0.hasPrefix("Finder で開くには open ") }
            .joined(separator: "\n")
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("ステータス").font(.headline)
                Spacer()
                Text(phaseLabel).font(.callout.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.quaternary, in: Capsule())
            }
            if model.status?.phase == .confirm {
                Text("画面が映ったら、15 秒以内に確認ボタンを押してください。")
                    .fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !peakApplied && !model.whiteResult.isEmpty { Text("基準白　" + model.whiteResult) }
                    if !model.notice.isEmpty { Text(activityMessage) }
                    if model.screen?.virtualMode == .missing {
                        Text("仮想モードが不明のため、適用前後の EDID を比較します。").foregroundStyle(.secondary)
                    }
                    if model.notice.isEmpty && model.screen != nil {
                        Text("適用後、15 秒以内に画面を確認しないと自動で解除を試みます。").foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }.frame(minHeight: 56)
            Divider()
            if model.backupReady {
                Label("元の EDID を保存済み", systemImage: "checkmark.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Button("バックアップを Finder で開く", systemImage: "folder", action: model.openBackups)
                .buttonStyle(.link)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary))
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
        .defaultSize(width: 860, height: 640)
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
