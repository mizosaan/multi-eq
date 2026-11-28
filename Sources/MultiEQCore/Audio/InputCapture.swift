import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// 入力デバイスから音を取り込み、登録された全ての再生用バッファへ配る（ファンアウト）。
///
/// AVAudioEngine の inputNode は macOS では出力と同じ IO ユニットを共有しており、入出力で別デバイスを
/// 選ぶと不安定になる。そのため入力は AVAudioEngine を使わず、AUHAL（kAudioUnitSubType_HALOutput）を
/// 入力専用（出力側を無効化）で直接開く。AUHAL はハードウェアのフォーマットから、ここで指定する
/// non-interleaved Float32 へのフォーマット変換（チャンネル数の調整を含む）を行ってくれる。
///
/// スレッド:
/// - `start` / `stop` / `setSinks` は制御スレッドから呼ぶ。
/// - 入力コールバックは Core Audio のリアルタイムスレッドで呼ばれる。
public final class InputCapture: @unchecked Sendable {
    public let deviceID: AudioDeviceID
    public let sampleRate: Double
    public let channels: Int

    private var unit: AudioUnit?
    /// コールバックで AudioUnitRender の受け皿にするバッファ。リアルタイムスレッドで確保しないよう事前に用意する。
    private let renderBuffers: UnsafeMutableAudioBufferListPointer
    private let maxFrames: Int

    /// 配信先。制御スレッドが差し替え、リアルタイムスレッドが参照する。
    /// RT 側は tryLock で取り、取れなければ（差し替え中なら）そのコールバックは配信を飛ばす。
    /// 差し替えは設定変更時の一瞬だけなので、音切れは実害がない範囲に収まる。
    private let sinks = Mutex<[PlayoutBuffer]>([])

    /// 前回 `takePeakLevel()` してからのピークレベル（0〜1、全チャンネルの最大値）。メーター表示用。
    /// 非負の Float はビット列の大小と値の大小が一致するので、UInt32 のまま max を取れる。
    private let peakBits = Atomic<UInt32>(0)

    /// ピークを読み出してリセットする（表示間隔のあいだの最大値を得るため）
    public func takePeakLevel() -> Float {
        Float(bitPattern: peakBits.exchange(0, ordering: .relaxed))
    }

    public init(deviceID: AudioDeviceID, channels: Int) throws {
        self.deviceID = deviceID
        let deviceInputChannels = AudioDevices.channelCount(deviceID, scope: kAudioObjectPropertyScopeInput)
        guard deviceInputChannels > 0 else { throw CaptureError.noInputChannels }
        // デバイスより多いチャンネルは AUHAL が埋めてくれないので、少ない方に合わせる。
        // リングバッファ側で不足チャンネルは複製される（モノラル入力 → ステレオ出力）。
        self.channels = min(channels, deviceInputChannels)
        self.sampleRate = try AudioObject.get(deviceID, AudioObject.address(kAudioDevicePropertyNominalSampleRate),
                                              default: Float64(48_000))
        self.maxFrames = 4096
        self.renderBuffers = AudioBufferList.allocate(maximumBuffers: self.channels)
        for i in 0..<self.channels {
            let bytes = maxFrames * MemoryLayout<Float>.size
            renderBuffers[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes),
                                           mData: UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16))
        }
        try setUpUnit()
    }

    deinit {
        stop()
        if let unit {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        for buffer in renderBuffers { buffer.mData?.deallocate() }
        free(renderBuffers.unsafeMutablePointer)
    }

    /// 取り込みのフォーマット（各出力パイプラインの入力フォーマットになる）
    public var format: (sampleRate: Double, channels: Int) { (sampleRate, channels) }

    public func setSinks(_ newSinks: [PlayoutBuffer]) {
        sinks.withLock { $0 = newSinks }
    }

    public func start() throws {
        guard let unit else { return }
        try check(AudioOutputUnitStart(unit), "入力の開始")
    }

    public func stop() {
        guard let unit else { return }
        AudioOutputUnitStop(unit)
    }

    // MARK: - AUHAL の構成

    private func setUpUnit() throws {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else { throw CaptureError.halUnitUnavailable }
        var newUnit: AudioUnit?
        try check(AudioComponentInstanceNew(component, &newUnit), "AUHAL の生成")
        guard let unit = newUnit else { throw CaptureError.halUnitUnavailable }
        self.unit = unit

        // AUHAL の要素番号: 1 = 入力（ハードウェア → アプリ）、0 = 出力（アプリ → ハードウェア）
        var enable: UInt32 = 1
        var disable: UInt32 = 0
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                       &enable, UInt32(MemoryLayout<UInt32>.size)), "入力の有効化")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                       &disable, UInt32(MemoryLayout<UInt32>.size)), "出力の無効化")

        // デバイスの割り当ては EnableIO の後でないと反映されない
        var device = deviceID
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &device, UInt32(MemoryLayout<AudioDeviceID>.size)), "入力デバイスの割り当て")

        // アプリ側（要素 1 の出力スコープ）に受け取りたいフォーマットを指定する。
        // サンプルレートはデバイスの実レートに合わせる（AUHAL の入力側はレート変換をしないため）。
        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                       &clientFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
                  "入力フォーマットの設定")

        var frames = UInt32(maxFrames)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                       &frames, UInt32(MemoryLayout<UInt32>.size)), "最大フレーム数の設定")

        var callback = AURenderCallbackStruct(
            inputProc: { refCon, flags, timeStamp, bus, frameCount, _ in
                // C の関数ポインタなのでキャプチャはできない。refCon から自分自身を取り出す。
                let capture = Unmanaged<InputCapture>.fromOpaque(refCon).takeUnretainedValue()
                return capture.handleInput(flags: flags, timeStamp: timeStamp, bus: bus, frames: frameCount)
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
                  "入力コールバックの設定")

        try check(AudioUnitInitialize(unit), "AUHAL の初期化")
    }

    /// リアルタイムスレッドで呼ばれる。ロック・確保・ログ出力はしない。
    private func handleInput(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timeStamp: UnsafePointer<AudioTimeStamp>,
        bus: UInt32,
        frames: UInt32
    ) -> OSStatus {
        guard let unit, Int(frames) <= maxFrames else { return kAudioUnitErr_TooManyFramesToProcess }
        // AudioUnitRender は mDataByteSize を書き換えるので、毎回元に戻す
        let bytes = UInt32(Int(frames) * MemoryLayout<Float>.size)
        for i in 0..<renderBuffers.count { renderBuffers[i].mDataByteSize = bytes }

        let status = AudioUnitRender(unit, flags, timeStamp, bus, frames, renderBuffers.unsafeMutablePointer)
        guard status == noErr else { return status }

        updatePeak(frames: Int(frames))
        let n = Int(frames)
        let list = UnsafePointer(renderBuffers.unsafeMutablePointer)
        // 配信先の差し替え中なら今回は配信しない（RT スレッドでブロックしないため）
        _ = sinks.withLockIfAvailable { targets in
            for target in targets { target.write(from: list, frames: n) }
        }
        return noErr
    }

    private func updatePeak(frames: Int) {
        var peak: Float = 0
        for buffer in renderBuffers {
            guard let p = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            for i in 0..<frames { peak = max(peak, abs(p[i])) }
        }
        peakBits.max(peak.bitPattern, ordering: .relaxed)
    }

    public enum CaptureError: Error, CustomStringConvertible {
        case noInputChannels
        case halUnitUnavailable

        public var description: String {
            switch self {
            case .noInputChannels: "入力デバイスに入力チャンネルがありません"
            case .halUnitUnavailable: "AUHAL（HALOutput Audio Unit）を生成できません"
            }
        }
    }
}
