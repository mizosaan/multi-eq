import CoreAudio
import Foundation

/// 入力 1 つと出力 N 個をまとめて管理する、このライブラリの入口。
///
/// すべての制御操作（起動・停止・設定反映・ドリフト補正・デバイス変化への対応）は、内部の直列キュー
/// `queue` の上で行う。オーディオのリアルタイムスレッドとは PlayoutBuffer（ロックフリー）でのみ接する。
///
/// 使い方:
/// ```swift
/// let router = Router(log: { print($0) })
/// try router.start(config)
/// router.apply(newConfig)   // ホットリロード
/// router.stop()
/// ```
public final class Router: @unchecked Sendable {
    /// ログの出力先。重要度とメッセージを受け取る（呼ばれるのは Router の制御キュー上）
    public typealias Logger = @Sendable (LogLevel, String) -> Void

    private let queue = DispatchQueue(label: "ws.kazu.multieq.router", qos: .userInitiated)
    private let log: Logger

    private var config: AppConfig?
    private var tap: SystemAudioTap?
    private var capture: InputCapture?
    /// 出力パイプライン。config.outputs と同じ並び（無効・失敗した出力は nil）
    private var pipelines: [OutputPipeline?] = []
    private var driftTimer: DispatchSourceTimer?
    private var lastTick = DispatchTime.now()

    public init(log: @escaping Logger) {
        self.log = log
    }

    // MARK: - 公開 API（どのスレッドから呼んでもよい）

    /// 設定に従って入力と全出力を起動する。入力の起動に失敗した場合は throw する。
    /// 個々の出力の失敗はログに出して残りの出力で動作を続ける。
    public func start(_ config: AppConfig) throws {
        try queue.sync { try startLocked(config) }
    }

    /// 新しい設定を反映する。入力源・チャンネル数・基本遅延が変わった場合は全体を作り直し、
    /// そうでなければ出力ごとに「パラメータ更新」か「その出力だけ作り直し」を選ぶ。
    public func apply(_ newConfig: AppConfig) {
        queue.async { [self] in
            do { try applyLocked(newConfig) } catch { log(.error, "設定の反映に失敗しました: \(error)") }
        }
    }

    public func stop() {
        queue.sync { stopLocked() }
    }

    /// 現在の状態（表示用）。入力ピークは前回の呼び出しからの最大値で、呼ぶたびにリセットされる。
    public func status() -> RouterStatus {
        queue.sync {
            RouterStatus(
                inputPeak: capture?.takePeakLevel() ?? 0,
                inputSampleRate: capture?.sampleRate ?? 0,
                outputs: pipelines.compactMap { $0?.status }
            )
        }
    }

    // MARK: - 内部（queue 上でのみ呼ぶ）

    private func startLocked(_ config: AppConfig) throws {
        stopLocked()
        let errors = config.validate()
        guard errors.isEmpty else { throw RouterError.invalidConfig(errors) }

        let inputDevice = try openSource(config.source)
        let capture = try InputCapture(deviceID: inputDevice, channels: config.channels)
        self.capture = capture
        self.config = config
        log(.info, "入力: \(describeSource(config.source)) — \(Int(capture.sampleRate)) Hz / \(capture.channels) ch")

        let devices = try AudioDevices.all()
        pipelines = config.outputs.map { makePipeline($0, devices: devices, config: config) }
        capture.setSinks(pipelines.compactMap { $0?.buffer })
        try capture.start()
        startDriftTimer()
    }

    private func applyLocked(_ newConfig: AppConfig) throws {
        guard let current = config else { return try startLocked(newConfig) }
        let errors = newConfig.validate()
        guard errors.isEmpty else { throw RouterError.invalidConfig(errors) }

        // 入力側に関わる変更は全体の作り直しが必要
        if newConfig.source != current.source || newConfig.channels != current.channels
            || newConfig.latencyMs != current.latencyMs {
            log(.info, "入力設定が変わったため全体を再起動します")
            return try startLocked(newConfig)
        }

        let devices = try AudioDevices.all()
        var next: [OutputPipeline?] = []
        var old = pipelines
        for (index, outputConfig) in newConfig.outputs.enumerated() {
            // 同じ位置に同じ構造のパイプラインがあれば、パラメータ更新だけで済ませる（音が途切れない）
            // 止まっている（デバイスが抜かれた等の）パイプラインは再利用せず、作り直して再接続を試みる
            if index < old.count, let existing = old[index], outputConfig.enabled, existing.isRunning,
               existing.update(to: outputConfig) {
                next.append(existing)
                old[index] = nil
                continue
            }
            next.append(makePipeline(outputConfig, devices: devices, config: newConfig))
        }
        // 再利用されなかった古いパイプラインを止める
        for case let p? in old { p.stop() }

        pipelines = next
        config = newConfig
        capture?.setSinks(pipelines.compactMap { $0?.buffer })
        log(.info, "設定を反映しました（出力 \(pipelines.compactMap { $0 }.count) 系統）")
    }

    private func stopLocked() {
        driftTimer?.cancel()
        driftTimer = nil
        capture?.setSinks([])
        capture?.stop()
        capture = nil
        pipelines.forEach { $0?.stop() }
        pipelines = []
        // タップは入力を止めてから壊す（逆順だと IO 中のデバイスが消える）
        tap?.invalidate()
        tap = nil
        config = nil
    }

    /// 入力源を開き、AUHAL で開くべき入力デバイス ID を返す。
    private func openSource(_ source: SourceConfig) throws -> AudioDeviceID {
        switch source {
        case .systemTap(let tapConfig):
            let tap = try SystemAudioTap(config: tapConfig)
            self.tap = tap
            return tap.aggregateDeviceID
        case .device(let name):
            return try AudioDevices.find(name, direction: .input).id
        }
    }

    private func describeSource(_ source: SourceConfig) -> String {
        switch source {
        case .systemTap(let t):
            if !t.includeBundleIDs.isEmpty { return "systemTap（\(t.includeBundleIDs.joined(separator: ", ")) のみ）" }
            return "systemTap（システム全体\(t.muteOriginal ? "、元の出力はミュート" : "")）"
        case .device(let name):
            return "device \"\(name)\""
        }
    }

    /// 出力パイプラインを 1 つ作って起動する。失敗した場合はログを出して nil を返す（他の出力は続行）。
    private func makePipeline(_ output: OutputConfig, devices: [AudioDeviceInfo], config: AppConfig) -> OutputPipeline? {
        guard output.enabled else { return nil }
        guard let capture else { return nil }
        do {
            let device = try AudioDevices.find(output.device, direction: .output, in: devices)
            let pipeline = try OutputPipeline(config: output, device: device, inputSampleRate: capture.sampleRate,
                                              channels: capture.channels, baseLatencyMs: config.latencyMs)
            pipeline.onConfigurationChange = { [weak self] p in
                guard let router = self else { return }
                router.queue.async { router.handleConfigurationChange(p) }
            }
            try pipeline.start()
            log(.info, "出力: \(output.displayName) → \(device.name)（\(Int(device.nominalSampleRate)) Hz）")
            return pipeline
        } catch {
            log(.error, "出力 \(output.displayName) を開始できませんでした: \(error)")
            return nil
        }
    }

    /// 出力デバイスの構成変化（抜き差し、サンプルレート変更など）。少し待ってから再起動を試みる。
    private func handleConfigurationChange(_ pipeline: OutputPipeline) {
        guard pipelines.contains(where: { $0 === pipeline }) else { return }
        log(.warning, "出力 \(pipeline.config.displayName) の構成が変わりました。再起動します")
        do {
            try pipeline.restart()
        } catch {
            log(.error, "出力 \(pipeline.config.displayName) の再起動に失敗しました: \(error)（設定ファイルを保存し直すと再試行します）")
        }
    }

    private func startDriftTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        lastTick = .now()
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = DispatchTime.now()
            let dt = Double(now.uptimeNanoseconds - self.lastTick.uptimeNanoseconds) / 1e9
            self.lastTick = now
            self.pipelines.forEach { $0?.tickDrift(dt: dt) }
        }
        timer.resume()
        driftTimer = timer
    }
}

public struct RouterStatus: Sendable {
    public let inputPeak: Float
    public let inputSampleRate: Double
    public let outputs: [OutputStatus]
}

public enum RouterError: Error, CustomStringConvertible {
    case invalidConfig([String])

    public var description: String {
        switch self {
        case .invalidConfig(let errors): "設定に誤りがあります:\n  - " + errors.joined(separator: "\n  - ")
        }
    }
}
