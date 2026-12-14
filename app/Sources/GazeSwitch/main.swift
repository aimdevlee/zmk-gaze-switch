import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let tracker = GazeTracker()
    private let link = KeyboardLink()
    private var classifier = GazeClassifier()
    private var reconnectTimer: Timer?

    private var lastPose: HeadPose?
    private var keyboardState: KeyboardLink.State?
    private var controlledOverBluetooth = false
    private var cameraError: String?
    /// The camera was running and went quiet; `cameraError` then says so.
    private var cameraStalled = false
    /// Why the keyboard refused the last switch to the other computer, shown in the menu.
    private var rejection: String?
    private var calibration: CalibrationSession?

    private let defaults = UserDefaults.standard

    /// Menu rows that change while the menu is open. NSMenu doesn't rebuild
    /// itself while visible, so these get their titles updated in place.
    private weak var keyboardRow: NSMenuItem?
    private weak var faceRow: NSMenuItem?
    private weak var eyeRow: NSMenuItem?
    private weak var scoreRow: NSMenuItem?
    private var menuOpen = false
    private var shownSymbol: String?

    private var enabled: Bool {
        get { defaults.object(forKey: "enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "enabled") }
    }

    /// Add pupil position to head pose when deciding where the user looks.
    private var useEyes: Bool {
        get { defaults.object(forKey: "useEyes") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "useEyes"); classifier.useEyes = newValue }
    }

    /// Seconds the gaze must stay on the other side before the keyboard follows.
    private static let dwellChoices: [TimeInterval] = [0.4, 0.8, 1.2]
    private var dwell: TimeInterval {
        get { defaults.object(forKey: "dwell") as? Double ?? 0.8 }
        set { defaults.set(newValue, forKey: "dwell"); classifier.dwell = newValue }
    }

    /// Half-width of the zone between the two screens where nothing switches.
    private static let bandChoices: [Double] = [0.08, 0.15, 0.25]
    private var band: Double {
        get { defaults.object(forKey: "band") as? Double ?? 0.15 }
        set { defaults.set(newValue, forKey: "band"); classifier.band = newValue }
    }

    /// Keep the keyboard here while keys are being typed on this Mac.
    private var waitForTyping: Bool {
        get { defaults.object(forKey: "waitForTyping") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "waitForTyping") }
    }
    private static let typingPause: TimeInterval = 1

    /// Only the time since the last key press is read, never which key. Keys
    /// reach this Mac only while the keyboard is on it, so this can hold back a
    /// switch away from the Mac and nothing else.
    private var typing: Bool {
        waitForTyping && classifier.current == .mac
            && CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) < Self.typingPause
    }

    /// BLE profile the other computer is paired on (the keymap's BT_SEL index).
    private var profile: Int {
        get { defaults.object(forKey: "profile") as? Int ?? 1 }
        set { defaults.set(newValue, forKey: "profile") }
    }

    /// Per-target calibration statistics; the model needs both.
    private var macStats: TargetStats? { didSet { rebuildModel() } }
    private var otherStats: TargetStats? { didSet { rebuildModel() } }

    /// The frames last recorded for each posture. Kept so that one posture can
    /// be recorded again without redoing the others. Numbers only, no images.
    private var postureSamples: [Posture: [HeadPose]] = [:]

    private func rebuildModel() {
        if let macStats, let otherStats {
            classifier.model = GazeModel(mac: macStats, other: otherStats)
        } else {
            classifier.model = nil
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        migrateFromZenGaze()
        // v2 keys: earlier formats can't train the current model.
        macStats = loadStats("macStats3")
        otherStats = loadStats("otherStats3")
        postureSamples = loadSamples()
        classifier.useEyes = useEyes
        classifier.dwell = dwell
        classifier.band = band

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        tracker.onPose = { [weak self] pose in self?.handle(pose) }
        link.onChange = { [weak self] connected, state, overBluetooth in
            self?.keyboardState = connected ? state : nil
            self?.controlledOverBluetooth = overBluetooth
            self?.refreshIcon()
            self?.refreshLiveRows()
        }
        // Adopt whatever the keyboard is doing now; gaze + dwell make the next change.
        link.onConnect = { [weak self] state in
            self?.classifier.force(state.onThisMac ? .mac : .other)
            self?.refreshIcon()
        }
        // Not an alert: gaze sends this command again at every glance, and a
        // window that takes the focus each time is worse than the refusal.
        link.onError = { [weak self] message in
            self?.rejection = message
            self?.refreshIcon()
        }

        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.link.connectInBackground()
            self?.checkCamera()
        }
        link.connectInBackground()
        applyEnabled()
        refreshIcon()
    }

    // MARK: - Flow

    private var calibrated: Bool { classifier.model != nil }

    /// Auto-switching only runs once calibrated: without it, looking down at
    /// the keyboard could read as "looking away".
    private var autoSwitching: Bool { enabled && calibrated }

    private func applyEnabled() {
        guard autoSwitching || calibration != nil else {
            tracker.stop()
            lastPose = nil
            refreshIcon()
            return
        }
        GazeTracker.requestAccess { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.cameraError = tr("카메라 권한이 없어요 (시스템 설정 > 개인정보 보호 및 보안 > 카메라)",
                                      "No camera access (System Settings > Privacy & Security > Camera)",
                                      "カメラの許可がありません(システム設定 > プライバシーとセキュリティ > カメラ)")
                self.refreshIcon()
                return
            }
            do {
                try self.tracker.start()
                self.cameraError = nil
            } catch {
                self.cameraError = error.localizedDescription
            }
            self.refreshIcon()
        }
    }

    /// Nothing tells us when the camera stops delivering (another app took
    /// it, the Mac slept), so look for the silence and start it again.
    private func checkCamera() {
        guard autoSwitching || calibration != nil else { return }
        if let silence = tracker.silence {
            guard silence > 3 else { return }
            cameraStalled = true
            cameraError = tr("카메라에서 영상이 오지 않아요 — 다시 시도하는 중", "No video from the camera — trying again", "カメラから映像が届きません — 再試行中")
            lastPose = nil
            tracker.restart()
            refreshIcon()
        } else if cameraError != nil {
            applyEnabled()  // it never started: try again
        }
    }

    private func handle(_ pose: HeadPose?) {
        lastPose = pose
        if cameraStalled {
            cameraStalled = false
            cameraError = nil
        }

        if let calibration {
            calibration.ingest(pose)
            return
        }
        guard autoSwitching else { return }

        if let target = classifier.feed(pose, busy: typing) {
            send(target)
        }
        refreshIcon()
        refreshLiveRows()
    }

    private func send(_ target: Target) {
        switch target {
        case .mac: link.selectThisMac()
        case .other:
            rejection = nil  // asked again: the answer to this one is what counts
            link.selectProfile(profile)
        }
    }

    private func switchManually(to target: Target) {
        classifier.hold(target)
        send(target)
        refreshIcon()
    }

    // MARK: - Calibration

    /// `only`: record just that posture again and keep the rest as they are.
    private func startCalibration(only: Posture? = nil) {
        guard calibration == nil else { return }
        GazeTracker.requestAccess { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.alert(tr("카메라 권한이 필요해요. 시스템 설정 > 개인정보 보호 및 보안 > 카메라에서 GazeSwitch를 허용해 주세요.",
                              "Camera access is needed. Allow GazeSwitch in System Settings > Privacy & Security > Camera.",
                              "カメラの許可が必要です。システム設定 > プライバシーとセキュリティ > カメラで GazeSwitch を許可してください。"))
                return
            }
            let session = CalibrationSession(only: only)
            session.onFinish = { [weak self] result in self?.finishCalibration(result, only: only) }
            // Diagnostics: keep eye snapshots of this run only.
            if let dir = GazeTracker.debugDirectory { try? FileManager.default.removeItem(at: dir) }
            // Diagnostic eye crops are off unless asked for:
            //   defaults write io.github.aimdevlee.GazeSwitch debugEyeImages -bool true
            if defaults.bool(forKey: "debugEyeImages") {
                session.onRecording = { [weak self] label in self?.tracker.setDebugLabel(label) }
            }
            self.calibration = session
            self.applyEnabled()  // camera on
            self.refreshIcon()
            session.start()
        }
    }

    private func finishCalibration(_ result: CalibrationSession.Result?, only: Posture?) {
        calibration = nil
        defer { applyEnabled(); refreshIcon() }
        guard let result else { return }  // cancelled: keep the previous calibration

        let notSaved = tr("얼굴을 충분히 인식하지 못해서 보정을 저장하지 않았어요. 밝은 곳에서 다시 해 주세요.",
                          "The face was not detected well enough, so the calibration was not saved. Please try again somewhere brighter.",
                          "顔を十分に検出できなかったため、キャリブレーションを保存しませんでした。明るい場所でもう一度お試しください。")
        var samples = only == nil ? [:] : postureSamples
        for group in result.groups {
            // Redoing one posture must not replace a good recording with an empty one.
            if only != nil && group.samples.count < TargetStats.minimumSamples { return alert(notSaved) }
            samples[group.posture] = group.samples
        }
        func pooled(_ target: Target) -> [HeadPose] {
            Posture.allCases.filter { $0.target == target }.flatMap { samples[$0] ?? [] }
        }
        guard let mac = TargetStats(samples: pooled(.mac)), let other = TargetStats(samples: pooled(.other)) else {
            return alert(notSaved)
        }
        postureSamples = samples
        saveSamples()
        macStats = mac
        otherStats = other
        saveStats(mac, "macStats3")
        saveStats(other, "otherStats3")
        classifier.force(.mac)  // the overlay just closed, so they're at the Mac

        var lines: [String] = []
        if let model = classifier.model {
            let total = model.totalSeparation(useEyes: useEyes)
            lines.append(String(format: tr("구분력 %.1f — %@", "Separation %.1f — %@", "分離度 %.1f — %@"), total,
                                total >= 3 ? tr("충분해요.", "plenty.", "十分です。")
                                : total >= 2 ? tr("쓸 만해요.", "good enough.", "使える範囲です。")
                                : tr("낮아요. 전환이 불안정할 수 있어요.", "low. Switching may be unreliable.", "低いです。切り替えが不安定になるかもしれません。")))
            if useEyes && !model.hasEyes {
                lines.append(tr("눈 위치를 믿을 수 있게 잡지 못해서 고개 방향만 사용합니다. 마스크를 쓰고 있거나 얼굴 일부가 가려져 있으면 이렇게 돼요.",
                                "The eyes could not be located reliably, so only head direction is used. This happens with a mask on or when part of the face is covered.",
                                "目の位置を確実に検出できなかったため、頭の向きだけを使います。マスクを着けているときや顔の一部が隠れているときにこうなります。"))
            }
        }
        if let model = classifier.model {
            // How often each posture's own frames land on the right side.
            let report = Posture.allCases.compactMap { posture -> String? in
                accuracy(of: posture, with: model).map { String(format: "%@  %d%%", posture.name, $0) }
            }
            lines.append(tr("자세별 정확도", "Accuracy by posture", "姿勢ごとの正解率") + "\n" + report.joined(separator: "\n"))
        }
        writeLog()
        if !result.weakSteps.isEmpty {
            lines.append(tr("얼굴이 잘 안 잡힌 단계: ", "Steps where the face was mostly lost: ", "顔をうまく検出できなかったステップ: ")
                         + result.weakSteps.map(\.name).joined(separator: ", ")
                         + tr(". 그 자세에서는 판단이 덜 정확할 수 있어요.", ". Decisions may be less accurate in those postures.", "。その姿勢では判定の精度が下がるかもしれません。"))
        }
        alert(tr("보정을 마쳤어요.", "Calibration finished.", "キャリブレーションが終わりました。") + "\n\n" + lines.joined(separator: "\n\n"))
    }

    /// Raw frames of the last calibration, for tuning. Numbers only, no images.
    private func writeLog() {
        let groups = Posture.allCases.compactMap { posture -> [String: Any]? in
            guard let samples = postureSamples[posture] else { return nil }
            return ["name": posture.name, "target": posture.target.rawValue,
                    "features": Feature.allCases.map { "\($0)" },
                    "frames": samples.map { pose in Feature.allCases.map { $0.value(of: pose) as Any? ?? NSNull() } }]
        }
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("GazeSwitch"),
              let data = try? JSONSerialization.data(withJSONObject: groups) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: dir.appendingPathComponent("last-calibration.json"))
    }

    /// The app was called ZenGaze while it lived in the ZEN firmware repo.
    /// Carry its settings and calibration over once.
    private func migrateFromZenGaze() {
        guard !defaults.bool(forKey: "migratedFromZenGaze") else { return }
        defaults.set(true, forKey: "migratedFromZenGaze")
        guard let old = UserDefaults.standard.persistentDomain(forName: "local.zen-firmware.zengaze") else { return }
        for key in ["enabled", "useEyes", "profile", "macStats3", "otherStats3"] {
            if defaults.object(forKey: key) == nil, let value = old[key] { defaults.set(value, forKey: key) }
        }
    }

    private func saveStats(_ stats: TargetStats, _ key: String) {
        if let data = try? JSONEncoder().encode(stats) { defaults.set(data, forKey: key) }
    }

    private func loadStats(_ key: String) -> TargetStats? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(TargetStats.self, from: $0) }
    }

    private func saveSamples() {
        let byName = Dictionary(uniqueKeysWithValues: postureSamples.map { ($0.key.rawValue, $0.value) })
        if let data = try? JSONEncoder().encode(byName) { defaults.set(data, forKey: "postureSamples1") }
    }

    private func loadSamples() -> [Posture: [HeadPose]] {
        guard let data = defaults.data(forKey: "postureSamples1"),
              let byName = try? JSONDecoder().decode([String: [HeadPose]].self, from: data) else { return [:] }
        return Dictionary(uniqueKeysWithValues: byName.compactMap { name, samples in
            Posture(rawValue: name).map { ($0, samples) }
        })
    }

    /// How often the frames recorded for a posture land on the right side, in percent.
    private func accuracy(of posture: Posture, with model: GazeModel) -> Int? {
        let scores = (postureSamples[posture] ?? []).compactMap { model.score($0, useEyes: useEyes) }
        guard !scores.isEmpty else { return nil }
        let right = scores.filter { ($0 > 0) == (posture.target == .other) }.count
        return right * 100 / scores.count
    }

    // MARK: - Live menu rows

    private var keyboardText: String {
        guard let state = keyboardState else {
            return tr("키보드: 찾는 중… (USB로 연결하거나 블루투스로 페어링하세요)",
                      "Keyboard: searching… (plug it in over USB, or pair it over Bluetooth)",
                      "キーボード: 検索中…(USB で接続するか Bluetooth でペアリングしてください)")
        }
        let thisMac = state.onThisMac ? tr(" (이 맥)", " (this Mac)", "(この Mac)") : ""
        let out = state.usb
            ? "USB" + thisMac
            : tr("BLE 프로필 \(state.profile)", "BLE profile \(state.profile)", "BLE プロファイル \(state.profile)")
                + thisMac
                + (state.bleConnected ? "" : tr(" · 연결 안 됨", " · not connected", " · 未接続"))
        let via = controlledOverBluetooth ? tr(" · 블루투스로 제어", " · controlled over Bluetooth", " · Bluetooth で制御") : ""
        return tr("키보드: ", "Keyboard: ", "キーボード: ") + out + via
    }

    private var faceText: String {
        lastPose.map { String(format: tr("얼굴: 좌우 %.0f° · 상하 %.0f°", "Face: L/R %.0f° · U/D %.0f°", "顔: 左右 %.0f° · 上下 %.0f°"),
                                 $0.yaw, $0.pitch) }
            ?? tr("얼굴: 인식 안 됨 (현재 상태 유지)", "Face: not detected (keeping the current output)", "顔: 検出なし(現在の出力を維持)")
    }

    private var eyeText: String {
        guard let pose = lastPose else { return tr("눈동자: –", "Eyes: –", "瞳: –") }
        return pose.irisX.map { String(format: tr("눈동자: 좌우 %+.2f · 상하 %+.2f", "Eyes: L/R %+.2f · U/D %+.2f", "瞳: 左右 %+.2f · 上下 %+.2f"),
                                       $0, pose.irisY ?? 0) }
            ?? tr("눈동자: 인식 안 됨 — 마스크 등으로 얼굴이 가려졌을 수 있어요 (고개 방향만 사용)",
                  "Eyes: not detected — the face may be covered, e.g. by a mask (using head direction only)",
                  "瞳: 検出なし — マスクなどで顔が隠れているかもしれません(頭の向きだけを使用)")
    }

    /// The model's verdict for the latest frame, drawn as a little gauge. The
    /// shaded stretch in the middle is the undecided zone: the dot has to leave
    /// it, on the far side, for the keyboard to move.
    private var scoreText: String {
        guard let score = classifier.lastScore else { return tr("판단: –", "Verdict: –", "判定: –") }
        let slots = 21
        let reach = 0.75
        let step = 2 * reach / Double(slots - 1)
        let clamped = min(max(score, -reach), reach)
        let pos = Int(((clamped + reach) / step).rounded())
        let gauge = (0..<slots).map { slot -> String in
            if slot == pos { return "●" }
            let value = -reach + Double(slot) * step
            return abs(value) <= classifier.band + step / 4 ? "░" : "─"
        }.joined()
        return String(format: tr("판단: 맥 %@ 다른  (%+.2f, 전환 ±%.2f)", "Verdict: Mac %@ other  (%+.2f, switches at ±%.2f)", "判定: Mac %@ もう一台  (%+.2f、切り替え ±%.2f)"),
                      gauge, score, classifier.band)
    }

    /// Updates the live rows of an open menu; menu tracking runs the main
    /// queue in a mode GCD still services, so this shows up immediately.
    private func refreshLiveRows() {
        guard menuOpen else { return }
        keyboardRow?.title = keyboardText
        faceRow?.title = faceText
        eyeRow?.title = eyeText
        scoreRow?.title = scoreText
    }

    func menuWillOpen(_ menu: NSMenu) { menuOpen = true }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    // MARK: - UI

    private func refreshIcon() {
        let symbol: String
        if calibration != nil { symbol = "scope" }
        else if keyboardState == nil { symbol = "keyboard.badge.exclamationmark" }
        else if cameraError != nil && autoSwitching { symbol = "video.slash" }
        else if rejection != nil { symbol = "exclamationmark.triangle" }
        else if !autoSwitching { symbol = "pause.circle" }
        else { symbol = classifier.current == .mac ? "laptopcomputer" : "desktopcomputer" }

        // Called for every camera frame; only touch the status item on a change.
        guard symbol != shownSymbol else { return }
        shownSymbol = symbol
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "GazeSwitch")
            ?? NSImage(systemSymbolName: "keyboard", accessibilityDescription: "GazeSwitch")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        @discardableResult
        func info(_ text: String) -> NSMenuItem {
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            return item
        }
        @discardableResult
        func action(_ title: String, _ key: String = "", _ block: @escaping () -> Void) -> NSMenuItem {
            let item = ClosureMenuItem(title: title, keyEquivalent: key, block)
            menu.addItem(item)
            return item
        }

        keyboardRow = info(keyboardText)
        if let rejection { info(rejection) }
        faceRow = nil
        eyeRow = nil
        scoreRow = nil
        if let cameraError {
            info(cameraError)
        } else if enabled && !calibrated {
            info(tr("자동 전환은 보정을 마친 뒤 켜져요", "Automatic switching turns on after calibration", "自動切り替えはキャリブレーション後に有効になります"))
        } else if autoSwitching {
            scoreRow = info(scoreText)
            faceRow = info(faceText)
            if useEyes { eyeRow = info(eyeText) }
        }
        menu.addItem(.separator())

        action(tr("시선으로 자동 전환", "Switch automatically by gaze", "視線で自動切り替え")) { [weak self] in
            guard let self else { return }
            self.enabled.toggle()
            self.applyEnabled()
        }.state = enabled ? .on : .off
        action(tr("눈동자 방향도 사용", "Also use eye direction", "瞳の向きも使う")) { [weak self] in self?.useEyes.toggle() }.state = useEyes ? .on : .off
        action(tr("타이핑 중에는 전환하지 않기", "Don't switch while typing", "入力中は切り替えない")) { [weak self] in self?.waitForTyping.toggle() }.state = waitForTyping ? .on : .off
        let dwellItem = NSMenuItem(title: tr("전환까지 바라보는 시간", "Look this long to switch", "切り替えまで見つめる時間"), action: nil, keyEquivalent: "")
        let dwells = NSMenu()
        for seconds in Self.dwellChoices {
            let text = String(format: "%.1f", seconds)
            let item = ClosureMenuItem(title: tr("\(text)초", "\(text) s", "\(text) 秒"), keyEquivalent: "") { [weak self] in self?.dwell = seconds }
            item.state = seconds == dwell ? .on : .off
            dwells.addItem(item)
        }
        dwellItem.submenu = dwells
        menu.addItem(dwellItem)
        let bandItem = NSMenuItem(title: tr("애매한 중간 구간", "Undecided zone in between", "あいまいな中間の範囲"), action: nil, keyEquivalent: "")
        let bands = NSMenu()
        let bandNames = [tr("좁게", "Narrow", "狭く"), tr("보통", "Medium", "ふつう"), tr("넓게 (눈만 움직이면 안 바뀔 수 있어요)", "Wide (moving only your eyes may not switch)", "広く(目だけ動かすと切り替わらないことがあります)")]
        for (width, name) in zip(Self.bandChoices, bandNames) {
            let item = ClosureMenuItem(title: name, keyEquivalent: "") { [weak self] in self?.band = width }
            item.state = width == band ? .on : .off
            bands.addItem(item)
        }
        bandItem.submenu = bands
        menu.addItem(bandItem)
        action(tr("지금 이 맥으로", "Switch to this Mac now", "今すぐこの Mac へ")) { [weak self] in self?.switchManually(to: .mac) }
        action(tr("지금 다른 컴퓨터로", "Switch to the other computer now", "今すぐもう一台へ")) { [weak self] in self?.switchManually(to: .other) }
        menu.addItem(.separator())

        if let model = classifier.model {
            info(String(format: tr("보정됨 · 구분력 %.1f (2 이상이면 안정적)", "Calibrated · separation %.1f (2 or more is reliable)", "キャリブレーション済み · 分離度 %.1f(2 以上なら安定)"), model.totalSeparation(useEyes: useEyes)))
            // Each signal on its own; the total above uses them in combination.
            let parts = Feature.allCases.compactMap { f -> String? in
                guard !f.isEye || useEyes, let sep = model.separation(f) else { return nil }
                return String(format: "%@ %.1f", f.label, sep)
            }
            info(tr("신호별: ", "Per signal: ", "信号ごと: ") + parts.joined(separator: " · "))
            if useEyes && !model.hasEyes {
                info(tr("눈동자가 보정 중에 잘 안 잡혀서 고개 방향만 쓰고 있어요", "Eyes were not detected well during calibration; using head direction only", "キャリブレーション中に瞳をうまく検出できなかったため、頭の向きだけを使っています"))
            }
        } else {
            info(tr("보정 안 됨", "Not calibrated", "未キャリブレーション"))
        }
        action(calibrated ? tr("다시 보정 (화면 안내, 약 1분)", "Recalibrate (on-screen guide, about 1 minute)", "再キャリブレーション(画面の案内、約 1 分)")
                          : tr("보정 시작 (화면 안내, 약 1분)", "Start calibration (on-screen guide, about 1 minute)", "キャリブレーション開始(画面の案内、約 1 分)")) { [weak self] in
            self?.startCalibration()
        }
        if let model = classifier.model {
            let redo = NSMenuItem(title: tr("한 자세만 다시 보정", "Recalibrate one posture", "一つの姿勢だけ再キャリブレーション"), action: nil, keyEquivalent: "")
            let postures = NSMenu()
            if postureSamples.isEmpty {
                // Calibrated by an earlier version, which kept only the totals.
                let hint = NSMenuItem(title: tr("전체 보정을 한 번 다시 하면 쓸 수 있어요", "Available after one more full calibration", "全体のキャリブレーションをもう一度行うと使えます"), action: nil, keyEquivalent: "")
                hint.isEnabled = false
                postures.addItem(hint)
            }
            for posture in Posture.allCases where !postureSamples.isEmpty {
                let title = accuracy(of: posture, with: model).map { String(format: "%@  %d%%", posture.name, $0) } ?? posture.name
                postures.addItem(ClosureMenuItem(title: title, keyEquivalent: "") { [weak self] in self?.startCalibration(only: posture) })
            }
            redo.submenu = postures
            menu.addItem(redo)
        }
        if calibrated {
            action(tr("보정 초기화", "Reset calibration", "キャリブレーションをリセット")) { [weak self] in
                guard let self else { return }
                self.macStats = nil
                self.otherStats = nil
                self.defaults.removeObject(forKey: "macStats3")
                self.defaults.removeObject(forKey: "otherStats3")
                self.postureSamples = [:]
                self.defaults.removeObject(forKey: "postureSamples1")
                self.applyEnabled()
                self.refreshIcon()
            }
        }
        menu.addItem(.separator())

        let profileItem = NSMenuItem(title: tr("다른 컴퓨터의 BLE 프로필", "BLE profile of the other computer", "もう一台の BLE プロファイル"), action: nil, keyEquivalent: "")
        let sub = NSMenu()
        // ZMK's default of five BLE profiles. A split central may have fewer;
        // the keyboard answers ERR for one it doesn't have.
        for n in 0..<5 {
            let item = ClosureMenuItem(title: tr("프로필 \(n)", "Profile \(n)", "プロファイル \(n)"), keyEquivalent: "") { [weak self] in
                self?.profile = n
                self?.rejection = nil
                self?.refreshIcon()
                if self?.classifier.current == .other { self?.send(.other) }
            }
            item.state = n == profile ? .on : .off
            sub.addItem(item)
        }
        profileItem.submenu = sub
        menu.addItem(profileItem)

        let languageItem = NSMenuItem(title: tr("언어", "Language", "言語"), action: nil, keyEquivalent: "")
        let languages = NSMenu()
        let automatic = ClosureMenuItem(title: tr("시스템 설정 따르기", "Follow the system", "システム設定に合わせる"),
                                        keyEquivalent: "") { Language.chosen = nil }
        automatic.state = Language.chosen == nil ? .on : .off
        languages.addItem(automatic)
        languages.addItem(.separator())
        for language in Language.allCases {
            let item = ClosureMenuItem(title: language.displayName, keyEquivalent: "") { Language.chosen = language }
            item.state = Language.chosen == language ? .on : .off
            languages.addItem(item)
        }
        languageItem.submenu = languages
        menu.addItem(languageItem)
        menu.addItem(.separator())

        action(tr("종료", "Quit", "終了"), "q") { NSApp.terminate(nil) }
    }

    private func alert(_ text: String) {
        let alert = NSAlert()
        alert.messageText = "GazeSwitch"
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

final class ClosureMenuItem: NSMenuItem {
    private let block: () -> Void

    init(title: String, keyEquivalent: String, _ block: @escaping () -> Void) {
        self.block = block
        super.init(title: title, action: #selector(fire), keyEquivalent: keyEquivalent)
        target = self
    }

    required init(coder: NSCoder) { fatalError("unused") }

    @objc private func fire() { block() }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
