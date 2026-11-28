import Foundation
import MultiEQCore
import Observation
import ServiceManagement

/// GUI 全体の状態。設定の編集・保存・反映と、Router の起動停止を担う。
///
/// 設定（`config`）を書き換えると、
/// - 50 ms 後に Router へ反映する（スライダーを動かしている間の連続更新をまとめる）
/// - 500 ms 後に設定ファイルへ保存する（CLI と同じ ~/.config/multieq/config.json）
/// という 2 段のデバウンスで処理する。保存を遅らせるのは、ドラッグ中に何十回もファイルを書かないため。
@MainActor
@Observable
final class AppModel {
    /// 編集中の設定。didSet で反映と保存を予約する。
    var config: AppConfig {
        didSet {
            guard config != oldValue else { return }
            configDidChange()
        }
    }

    private(set) var isRunning = false
    private(set) var status: RouterStatus?
    private(set) var devices: [AudioDeviceInfo] = []
    /// 直近のエラー（画面上部に表示する）。nil なら問題なし。新しいエラーはログファイルにも残す
    var errorMessage: String? {
        didSet {
            if let errorMessage, errorMessage != oldValue { log.append(.error, errorMessage) }
        }
    }
    let log = LogStore()
    let driver = DriverManager()

    /// 起動時に自動で再生を始めるか
    var startOnLaunch: Bool {
        didSet { UserDefaults.standard.set(startOnLaunch, forKey: "startOnLaunch") }
    }

    let configURL: URL
    private let router: Router
    private var applyTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var statusTimer: Timer?
    private var deviceWatcher: AudioDeviceWatcher?

    init(configURL: URL = AppConfig.defaultURL) {
        self.configURL = configURL
        let log = self.log
        // Router のログは Router の制御キューから来るので、メインアクターへ移してから記録する
        router = Router(log: { level, message in Task { @MainActor in log.append(level, message) } })
        startOnLaunch = UserDefaults.standard.object(forKey: "startOnLaunch") as? Bool ?? true

        // 全プロパティの初期化が済むまで self のメソッドを呼べないので、ここではローカル変数で組み立てる
        let initialDevices = (try? AudioDevices.all()) ?? []
        devices = initialDevices
        knownDevices = Dictionary(initialDevices.filter { !$0.isAggregate }.map { ($0.uid, $0.name) },
                                  uniquingKeysWith: { a, _ in a })
        deviceSignature = initialDevices.filter { !$0.isAggregate }.map(\.uid).sorted().joined(separator: ",")
            + "|" + String((try? AudioDevices.defaultOutputDevice()) ?? 0)
        let fileExists = FileManager.default.fileExists(atPath: configURL.path)
        var loadError: String?
        do {
            guard fileExists else { throw CocoaError(.fileNoSuchFile) }
            config = try AppConfig.load(from: configURL)
        } catch {
            if fileExists {
                // 設定ファイルが壊れている（手で編集して JSON が不正になった等）。黙って雛形で上書きすると
                // ユーザーの設定が失われるので、別名で退避してから雛形で起動し、エラーとして残す
                let backup = configURL.deletingPathExtension()
                    .appendingPathExtension("broken-\(Int(Date.now.timeIntervalSince1970)).json")
                try? FileManager.default.moveItem(at: configURL, to: backup)
                loadError = "設定ファイルを読み込めなかったため、初期設定で起動しました。元のファイルは \(backup.lastPathComponent) に退避しました: \(error)"
            }
            // 初回起動（または読み込み失敗）: 現在のデバイス構成から雛形を作って保存する
            let template = AppConfig.template(devices: initialDevices,
                                              defaultOutputID: try? AudioDevices.defaultOutputDevice())
            config = template
            try? template.save(to: configURL)
        }

        log.append(.info, "MultiEQ \(Diagnostics.appVersion) を起動しました（\(Diagnostics.systemSummary)）")
        if let loadError { errorMessage = loadError }

        deviceWatcher = AudioDeviceWatcher { [weak self] in
            Task { @MainActor in self?.devicesDidChange() }
        }
        driver.refresh(devices: devices)
        if startOnLaunch { start() }
    }

    // MARK: - 起動・停止

    func start() {
        let errors = config.validate()
        guard errors.isEmpty else {
            errorMessage = errors.joined(separator: "\n")
            return
        }
        guard !isStarting else { return }
        isStarting = true
        let router = self.router
        let config = self.config
        let startedAt = Date.now
        // Router.start は Process Tap の作成を含み、初回は「システムオーディオ録音」の許可ダイアログへの
        // 応答を待って長く止まることがある。メインスレッドで待つと UI が固まるので、別スレッドで行う
        Task {
            let result = await Task.detached { Result { try router.start(config) } }.value
            isStarting = false
            let elapsed = Date.now.timeIntervalSince(startedAt)
            if elapsed > 3 {
                log.append(.warning, String(format: "開始に %.1f 秒かかりました（録音許可の確認待ちの可能性があります）", elapsed))
            }
            switch result {
            case .success:
                isRunning = true
                errorMessage = nil
                startStatusTimer()
            case .failure(let error):
                isRunning = false
                errorMessage = "開始できませんでした: \(error)"
            }
        }
    }

    /// 開始処理の実行中か（二重に開始しないため）
    private(set) var isStarting = false

    func stop() {
        router.stop()
        isRunning = false
        status = nil
        statusTimer?.invalidate()
        statusTimer = nil
    }

    func setRunning(_ running: Bool) {
        running ? start() : stop()
    }

    // MARK: - 設定の変更

    private func configDidChange() {
        let errors = config.validate()
        errorMessage = errors.isEmpty ? nil : errors.joined(separator: "\n")

        applyTask?.cancel()
        applyTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, !Task.isCancelled, self.isRunning, errors.isEmpty else { return }
            self.router.apply(self.config)
        }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled else { return }
            do { try self.config.save(to: self.configURL) } catch {
                self.errorMessage = "設定を保存できませんでした: \(error.localizedDescription)"
            }
        }
    }

    /// 出力を追加する（既に使っているデバイスは呼び出し側で除外する）
    func addOutput(device: AudioDeviceInfo) {
        config.outputs.append(OutputConfig(name: device.name, device: device.uid, eq: OutputConfig.defaultEQ))
    }

    func removeOutput(at index: Int) {
        guard config.outputs.indices.contains(index) else { return }
        config.outputs.remove(at: index)
    }

    // MARK: - デバイス

    func refreshDevices() {
        devices = (try? AudioDevices.all()) ?? []
    }

    /// 出力先として選べるデバイス（集約デバイスと自分の仮想デバイスは除く。入力に戻ってループするため）
    var outputCandidates: [AudioDeviceInfo] {
        devices.filter { $0.outputChannels > 0 && !$0.isAggregate && !DriverManager.isOwnVirtualDevice($0) }
    }

    /// 入力源として選べるデバイス（入力チャンネルを持つもの。仮想デバイスを先頭に並べる）
    var inputCandidates: [AudioDeviceInfo] {
        devices.filter { $0.inputChannels > 0 && !$0.isAggregate }
            .sorted { ($0.isVirtual ? 0 : 1) < ($1.isVirtual ? 0 : 1) }
    }

    func deviceName(for query: String) -> String? {
        devices.first { $0.uid == query || $0.name == query }?.name
    }

    /// 直近のデバイス構成の指紋（集約デバイスを除いた UID の集合と既定の出力）
    private var deviceSignature: String?
    /// 直近のデバイス一覧（変化の内容をログに残すため）
    private var knownDevices: [String: String] = [:]

    /// デバイスの抜き差しがあったとき: 一覧を更新し、止まっている出力の再接続を試みる
    private func devicesDidChange() {
        refreshDevices()
        // systemTap は起動時にプライベートな集約デバイスを作るので、それ自体でも変更通知が来る。
        // 集約デバイスを除いた構成が変わっていなければ、何もしない（無駄な再接続とログを避ける）
        let signature = devices.filter { !$0.isAggregate }.map(\.uid).sorted().joined(separator: ",")
            + "|" + String((try? AudioDevices.defaultOutputDevice()) ?? 0)
        guard signature != deviceSignature else { return }
        deviceSignature = signature
        driver.refresh(devices: devices)

        // 何が変わったかを記録する（抜き差しに伴う不具合の調査用）
        let current = Dictionary(devices.filter { !$0.isAggregate }.map { ($0.uid, $0.name) },
                                 uniquingKeysWith: { a, _ in a })
        let added = current.keys.filter { knownDevices[$0] == nil }.compactMap { current[$0] }
        let removed = knownDevices.keys.filter { current[$0] == nil }.compactMap { knownDevices[$0] }
        knownDevices = current
        var detail: [String] = []
        if !added.isEmpty { detail.append("追加: " + added.sorted().joined(separator: ", ")) }
        if !removed.isEmpty { detail.append("削除: " + removed.sorted().joined(separator: ", ")) }
        if detail.isEmpty { detail.append("既定の出力が変わりました") }
        log.append(.info, "デバイス構成が変わりました（\(detail.joined(separator: " / "))）")
        if isRunning {
            router.apply(config)
        }
    }

    // MARK: - 状態表示

    private func startStatusTimer() {
        statusTimer?.invalidate()
        // メーター表示用に 10 Hz で状態を取る。Router.status() は軽量（カウンタを読むだけ）
        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                let status = self.router.status()
                self.status = status
                self.recordUnderruns(status)
            }
        }
    }

    /// 出力ごとの途切れ回数の前回値と、最後に警告を記録した時刻
    private var underrunHistory: [String: (count: Int, loggedAt: Date)] = [:]

    /// 音の途切れ（アンダーラン）が増えた出力を警告として記録する。
    /// 途切れは連続して起きやすいので、同じ出力については 30 秒に 1 回までにまとめて記録する
    private func recordUnderruns(_ status: RouterStatus) {
        let now = Date.now
        for output in status.outputs {
            let previous = underrunHistory[output.name] ?? (0, .distantPast)
            guard output.underruns > previous.count else { continue }
            guard now.timeIntervalSince(previous.loggedAt) >= 30 else { continue }
            log.append(.warning, String(
                format: "出力 %@ で音の途切れが %d 回ありました（累計 %d 回、バッファ %.1f / %.1f ms）。基本遅延を大きくすると改善することがあります",
                output.name, output.underruns - previous.count, output.underruns, output.fillMs, output.targetMs))
            underrunHistory[output.name] = (output.underruns, now)
        }
    }

    // MARK: - ログイン時に起動

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                errorMessage = "ログイン項目を変更できませんでした: \(error.localizedDescription)"
            }
        }
    }
}

/// アプリ内に表示するログ（新しいものを末尾に、最大 200 行）。
/// 同じ内容をログファイル（~/Library/Logs/MultiEQ/MultiEQ.log）にも書き出す。
@MainActor
@Observable
final class LogStore {
    private(set) var lines: [String] = []
    private let file: FileLogger

    init(file: FileLogger = .shared) {
        self.file = file
    }

    func append(_ level: LogLevel, _ message: String) {
        file.log(level, message)
        let time = Date.now.formatted(date: .omitted, time: .standard)
        let mark = level == .info ? "" : "[\(level.rawValue)] "
        lines.append("\(time)  \(mark)\(message)")
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
    }
}
