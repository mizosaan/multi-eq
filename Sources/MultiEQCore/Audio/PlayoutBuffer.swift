import AudioToolbox
import Synchronization

/// 出力 1 系統ぶんの「再生用バッファ」。リングバッファに、目標遅延までの充填（プライミング）と
/// 溜まりすぎ時の読み飛ばしを加えたもの。
///
/// 入力デバイスと出力デバイスはそれぞれ別の水晶発振器で動いているため、同じ 48 kHz でも
/// 長時間では数十 ppm 程度ずれる。ずれは `DriftController` が Varispeed の再生速度で吸収するが、
/// 起動直後やデバイスの抜き差し直後のように大きく崩れた場合は、ここで次のように立て直す。
///
/// - 充填不足（アンダーラン）: 一度無音を出してプライミング状態へ戻り、目標量まで溜まるのを待つ。
///   こうしないと、読み出し側が溜まった端から消費してしまい、バッファが常に空のまま途切れ続ける。
/// - 過充填: 目標 + `maxExcessFrames` を超えたら、目標量まで一気に読み飛ばす。
public final class PlayoutBuffer: @unchecked Sendable {
    public let ring: AudioRingBuffer

    /// 目標の充填量（フレーム数）。基本遅延と出力ごとの追加遅延の和。制御スレッドから更新される。
    private let target = Atomic<Int>(0)
    /// 目標をこれだけ超えたら読み飛ばす（フレーム数）
    private let maxExcess = Atomic<Int>(0)
    /// プライミング中か。読み出しスレッドからのみ更新する。
    private let priming = Atomic<Bool>(true)
    /// アンダーラン（データ不足で無音を挿入した）回数（診断用）
    private let underrunCount = Atomic<Int>(0)
    /// 再同期のための読み飛ばし回数（診断用）
    private let resyncCount = Atomic<Int>(0)

    public init(channels: Int, capacity: Int, targetFrames: Int, maxExcessFrames: Int) {
        ring = AudioRingBuffer(channels: channels, capacity: capacity)
        setTarget(frames: targetFrames, maxExcessFrames: maxExcessFrames)
    }

    /// 目標遅延を変更する。容量を超えないよう切り詰める。
    public func setTarget(frames: Int, maxExcessFrames: Int) {
        // 目標 + 許容超過が容量に収まらないと、書き込み側が常に溢れてしまう
        let clampedTarget = max(0, min(frames, ring.capacity / 2))
        target.store(clampedTarget, ordering: .relaxed)
        maxExcess.store(max(1, min(maxExcessFrames, ring.capacity - clampedTarget - 1)), ordering: .relaxed)
    }

    public var targetFrames: Int { target.load(ordering: .relaxed) }
    public var availableFrames: Int { ring.availableFrames }
    public var isPriming: Bool { priming.load(ordering: .relaxed) }
    public var underruns: Int { underrunCount.load(ordering: .relaxed) }
    public var resyncs: Int { resyncCount.load(ordering: .relaxed) }

    /// 書き込み（入力キャプチャのスレッドから）
    @discardableResult
    public func write(from bufferList: UnsafePointer<AudioBufferList>, frames: Int) -> Int {
        ring.write(from: bufferList, frames: frames)
    }

    /// 読み出し（出力エンジンのレンダリングスレッドから）。必ず frames ぶん埋める（不足は無音）。
    /// - Returns: 実データを読み出せたフレーム数
    @discardableResult
    public func read(into bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) -> Int {
        let available = ring.availableFrames
        let targetNow = target.load(ordering: .relaxed)

        if priming.load(ordering: .relaxed) {
            // 目標量（と今回の要求量）が溜まるまでは無音を出し続ける。
            // 要求量も条件に含めるのは、目標が 1 コールバック分より小さい設定でも即アンダーランしないため。
            guard available >= max(targetNow, frames) else {
                fillSilence(bufferList, frames: frames)
                return 0
            }
            priming.store(false, ordering: .relaxed)
        }

        // 溜まりすぎ: 目標量まで読み飛ばして遅延を戻す
        if available > targetNow + maxExcess.load(ordering: .relaxed) {
            ring.skip(frames: available - targetNow)
            resyncCount.add(1, ordering: .relaxed)
        }

        let got = ring.read(into: bufferList, frames: frames)
        if got < frames {
            // データが尽きた。足りない部分は ring.read が無音で埋めている。再プライミングして溜め直す。
            underrunCount.add(1, ordering: .relaxed)
            priming.store(true, ordering: .relaxed)
        }
        return got
    }

    private func fillSilence(_ bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        for buffer in UnsafeMutableAudioBufferListPointer(bufferList) {
            guard let p = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            p.update(repeating: 0, count: frames)
        }
    }
}
