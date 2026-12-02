import AVFAudio
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// 出力先 1 つぶんの処理系。
///
/// ```
/// PlayoutBuffer ─▶ AVAudioSourceNode ─▶ Varispeed ─▶ EQ ─▶ エフェクト… ─▶ mainMixer ─▶ 出力デバイス
///   (リング)      (チャンネル処理)    (ドリフト補正)                         (レート変換・音量)
/// ```
///
/// 出力ごとに独立した AVAudioEngine を持つ。1 つのエンジンは 1 つの出力デバイスにしか繋げないためと、
/// あるデバイスが抜かれても他の出力に影響させないため。
/// 入力と出力のサンプルレートが異なる場合（例: 入力 48 kHz、Bluetooth 出力 44.1 kHz）は、
/// mainMixer → outputNode の接続で AVAudioEngine がレート変換を行う。
///
/// 制御系のメソッドは Router の制御キューからのみ呼ぶこと。
final class OutputPipeline: @unchecked Sendable {
    let device: AudioDeviceInfo
    private(set) var config: OutputConfig
    let buffer: PlayoutBuffer

    private let engine = AVAudioEngine()
    private let sourceNode: AVAudioSourceNode
    private let varispeed = AVAudioUnitVarispeed()
    private let eq: AVAudioUnitEQ
    private var effects: [AVAudioUnit] = []
    private let inputFormat: AVAudioFormat
    private var drift: DriftController
    private let baseLatencyFrames: Int
    /// レンダリングスレッドと共有する状態。Atomic はコピーできない型でクロージャに直接キャプチャできないため、
    /// クラスに包んで参照で渡す。
    private let renderState: RenderState
    private var configObserver: NSObjectProtocol?

    /// エンジンの構成変更（デバイスの抜き差し・レート変更など）で止まったときに呼ばれる。
    var onConfigurationChange: (@Sendable (OutputPipeline) -> Void)?

    init(config: OutputConfig, device: AudioDeviceInfo, inputSampleRate: Double, channels: Int,
         baseLatencyMs: Double) throws {
        self.config = config
        self.device = device
        self.baseLatencyFrames = Int(baseLatencyMs / 1000 * inputSampleRate)

        guard let format = AVAudioFormat(standardFormatWithSampleRate: inputSampleRate,
                                         channels: AVAudioChannelCount(max(channels, 2))) else {
            throw PipelineError.invalidFormat
        }
        inputFormat = format

        let target = baseLatencyFrames + Self.delayFrames(config.delayMs, rate: inputSampleRate)
        // 容量は 2 秒の遅延設定 + 余裕ぶん。目標 + 許容超過が収まる必要がある
        buffer = PlayoutBuffer(channels: Int(format.channelCount),
                               capacity: Int(inputSampleRate * 3),
                               targetFrames: target,
                               maxExcessFrames: Self.maxExcessFrames(rate: inputSampleRate))
        drift = DriftController(targetFrames: Double(target), sampleRate: inputSampleRate)
        renderState = RenderState(mode: config.channelMode)

        // レンダリングスレッドでのキャプチャ用にローカルへ取り出す（self を強参照で捕まえないため）
        let playout = buffer
        let state = renderState
        sourceNode = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList in
            let frames = Int(frameCount)
            playout.read(into: audioBufferList, frames: frames)
            state.channelMode.apply(to: audioBufferList, frames: frames)
            // ローカット・ハイカット（倍精度の Butterworth）。EQ・エフェクトより前に掛けて、不要な帯域を先に落とす
            state.cutFilter.process(audioBufferList, frames: frames)
            return noErr
        }

        eq = AVAudioUnitEQ(numberOfBands: config.eq.count)
        try build()
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        engine.stop()
    }

    // MARK: - 構築

    private func build() throws {
        // 出力デバイスの割り当ては、ノードの接続前（エンジンがフォーマットを確定する前）に行う
        guard let outputUnit = engine.outputNode.audioUnit else { throw PipelineError.noOutputUnit }
        var deviceID = device.id
        try check(AudioUnitSetProperty(outputUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)),
                  "出力デバイス \(device.name) の割り当て")

        effects = try config.effects.map(EffectFactory.make)

        let chain: [AVAudioNode] = [sourceNode, varispeed, eq] + effects
        chain.forEach(engine.attach)
        for (from, to) in zip(chain, chain.dropFirst()) {
            engine.connect(from, to: to, format: inputFormat)
        }
        engine.connect(chain.last!, to: engine.mainMixerNode, format: inputFormat)

        applyParameters()

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.onConfigurationChange?(self)
        }
        engine.prepare()
    }

    func start() throws {
        try engine.start()
    }

    func stop() {
        engine.stop()
    }

    /// 構成変更通知のあとに再起動する。デバイスが消えていれば失敗する。
    func restart() throws {
        engine.stop()
        guard let outputUnit = engine.outputNode.audioUnit else { throw PipelineError.noOutputUnit }
        var deviceID = device.id
        try check(AudioUnitSetProperty(outputUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)),
                  "出力デバイス \(device.name) の再割り当て")
        engine.prepare()
        try engine.start()
    }

    var isRunning: Bool { engine.isRunning }

    // MARK: - パラメータ更新

    /// 構造が同じ設定であれば、作り直さずにパラメータだけを更新する。
    /// - Returns: 反映できたら true。構造が違う（作り直しが必要）なら false。
    func update(to newConfig: OutputConfig) -> Bool {
        guard newConfig.structureKey == config.structureKey else { return false }
        config = newConfig
        applyParameters()
        return true
    }

    private func applyParameters() {
        // 全体ゲインは EQ の globalGain で掛ける（範囲 -96〜24 dB）
        eq.globalGain = Float(config.gainDB)
        for (band, c) in zip(eq.bands, config.eq) {
            band.filterType = c.type.avType
            band.frequency = Float(c.frequency)
            band.gain = Float(c.gainDB)
            band.bandwidth = Float(c.resolvedBandwidth)
            band.bypass = c.bypass
        }
        for (unit, c) in zip(effects, config.effects) {
            EffectFactory.apply(c, to: unit)
        }
        engine.mainMixerNode.outputVolume = config.mute ? 0 : 1
        renderState.channelMode = config.channelMode
        renderState.cutFilter.configure(lowCut: config.lowCut, highCut: config.highCut,
                                        sampleRate: inputFormat.sampleRate)

        let rate = inputFormat.sampleRate
        let target = baseLatencyFrames + Self.delayFrames(config.delayMs, rate: rate)
        if target != buffer.targetFrames {
            buffer.setTarget(frames: target, maxExcessFrames: Self.maxExcessFrames(rate: rate))
            drift.retarget(Double(target))
        }
    }

    /// ドリフト補正の 1 ステップ。制御キューから一定周期で呼ぶ。
    func tickDrift(dt: Double) {
        let rate = drift.update(fillFrames: buffer.availableFrames, dt: dt, active: !buffer.isPriming)
        varispeed.rate = Float(rate)
    }

    var status: OutputStatus {
        OutputStatus(
            name: config.displayName,
            deviceName: device.name,
            running: engine.isRunning,
            fillMs: Double(buffer.availableFrames) / inputFormat.sampleRate * 1000,
            targetMs: Double(buffer.targetFrames) / inputFormat.sampleRate * 1000,
            rate: drift.rate,
            underruns: buffer.underruns,
            resyncs: buffer.resyncs,
            overflows: buffer.ring.overflowedFrames
        )
    }

    // MARK: - 補助

    private static func delayFrames(_ ms: Double, rate: Double) -> Int { Int(ms / 1000 * rate) }
    /// 目標をこれ以上超えたら読み飛ばす量: 150 ms。Varispeed で追いつくには大きすぎるずれの閾値。
    private static func maxExcessFrames(rate: Double) -> Int { Int(rate * 0.15) }

    enum PipelineError: Error, CustomStringConvertible {
        case invalidFormat
        case noOutputUnit

        var description: String {
            switch self {
            case .invalidFormat: "オーディオフォーマットを作成できません"
            case .noOutputUnit: "出力ノードの Audio Unit を取得できません"
            }
        }
    }
}

/// レンダリングスレッドから読む出力ごとの状態。制御スレッドが書き、RT スレッドが読む。
final class RenderState: @unchecked Sendable {
    /// ローカット・ハイカットの処理器（係数の受け渡しは内部で RT 安全に行う）
    let cutFilter = CutFilterProcessor()

    private let modeIndex: Atomic<Int>

    init(mode: ChannelMode) {
        modeIndex = Atomic(ChannelMode.allCases.firstIndex(of: mode) ?? 0)
    }

    var channelMode: ChannelMode {
        get { ChannelMode.allCases[modeIndex.load(ordering: .relaxed)] }
        set { modeIndex.store(ChannelMode.allCases.firstIndex(of: newValue) ?? 0, ordering: .relaxed) }
    }
}

/// 出力の状態（表示用）。
public struct OutputStatus: Sendable {
    public let name: String
    public let deviceName: String
    public let running: Bool
    public let fillMs: Double
    public let targetMs: Double
    public let rate: Double
    public let underruns: Int
    public let resyncs: Int
    public let overflows: Int
}
