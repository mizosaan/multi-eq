import AudioToolbox
import Foundation
import Synchronization

/// 2 次 IIR（biquad）の係数（a0 で正規化済み）。
public struct BiquadCoefficients: Equatable, Sendable {
    public var b0, b1, b2, a1, a2: Double

    /// 素通し（何もしない）係数
    public static let identity = BiquadCoefficients(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    /// 周波数 f での振幅応答（dB）
    public func magnitudeDB(at f: Double, sampleRate fs: Double) -> Double {
        let w = 2 * Double.pi * f / fs
        let (c1, s1, c2, s2) = (cos(w), sin(w), cos(2 * w), sin(2 * w))
        let numRe = b0 + b1 * c1 + b2 * c2, numIm = -(b1 * s1 + b2 * s2)
        let denRe = 1 + a1 * c1 + a2 * c2, denIm = -(a1 * s1 + a2 * s2)
        let mag2 = (numRe * numRe + numIm * numIm) / max(denRe * denRe + denIm * denIm, 1e-300)
        return 10 * log10(max(mag2, 1e-300))
    }
}

/// ローカット／ハイカットの設計（Butterworth 型）。
///
/// 傾き S dB/oct は N = S / 6 次の Butterworth フィルターに当たり、N/2 段の 2 次セクションに分解する。
/// 各段の Q は Q_k = 1 / (2 cos(π(2k − 1) / (2N)))（k = 1 … N/2）。同じ Q のフィルターを単純に重ねるのと違い、
/// どの次数でもカットオフでの減衰が −3 dB で、通過域が平坦になる。
///
/// 係数は RBJ Audio EQ Cookbook の HPF / LPF の式（双一次変換・周波数プリワープ付き）で求める。
public enum CutFilterDesign {
    public enum Kind: Sendable { case lowCut, highCut }

    /// N 次 Butterworth の各 2 次セクションの Q
    public static func butterworthQs(order n: Int) -> [Double] {
        (1...(n / 2)).map { k in 1 / (2 * cos(Double.pi * Double(2 * k - 1) / Double(2 * n))) }
    }

    /// 設定から 2 次セクションの係数列を作る（無効・未設定・ナイキスト以上なら空）
    public static func sections(_ cut: CutFilterConfig?, kind: Kind, sampleRate fs: Double) -> [BiquadCoefficients] {
        guard let cut, cut.enabled, cut.frequency > 0, cut.frequency < fs / 2 else { return [] }
        let order = cut.sections * 2
        let w0 = 2 * Double.pi * cut.frequency / fs
        let cw = cos(w0), sw = sin(w0)
        return butterworthQs(order: order).map { q in
            let alpha = sw / (2 * q)
            let a0 = 1 + alpha
            switch kind {
            case .lowCut:  // ハイパス
                return BiquadCoefficients(b0: (1 + cw) / 2 / a0, b1: -(1 + cw) / a0, b2: (1 + cw) / 2 / a0,
                                          a1: -2 * cw / a0, a2: (1 - alpha) / a0)
            case .highCut:  // ローパス
                return BiquadCoefficients(b0: (1 - cw) / 2 / a0, b1: (1 - cw) / a0, b2: (1 - cw) / 2 / a0,
                                          a1: -2 * cw / a0, a2: (1 - alpha) / a0)
            }
        }
    }
}

extension OutputConfig {
    /// ローカットとハイカットを合わせた振幅応答（dB）。EQ カーブの表示に使う
    public func cutResponseDB(at f: Double, sampleRate fs: Double = 48_000) -> Double {
        (CutFilterDesign.sections(lowCut, kind: .lowCut, sampleRate: fs)
            + CutFilterDesign.sections(highCut, kind: .highCut, sampleRate: fs))
            .reduce(0) { $0 + $1.magnitudeDB(at: f, sampleRate: fs) }
    }
}

/// ローカット・ハイカットを実際に掛ける処理器（出力ごとに 1 つ、レンダリングスレッドで使う）。
///
/// AVAudioUnitEQ の highPass を重ねても、内部が単精度のためか −50 dB 前後で減衰が頭打ちになった
/// （実測: 80 Hz・4 段で 20 Hz が −49.7 dB、理論値は −97 dB）。「完全にカット」するため、
/// 倍精度の転置直接形 II（TDF-II）で自前に計算する。
///
/// スレッド:
/// - `configure` は制御スレッドから呼ぶ。新しい係数を Mutex の中に置き、更新ありの印を立てる。
/// - `process` はレンダリングスレッドから呼ぶ。Mutex は tryLock（`withLockIfAvailable`）でしか取らないので
///   ブロックしない。取れなかったときは前回の係数のまま処理し、次のコールバックで取り込む。
public final class CutFilterProcessor: @unchecked Sendable {
    public static let maxSections = 2 * CutFilterConfig.maxSections
    public static let maxChannels = 8

    private struct Pending {
        var coefficients: [BiquadCoefficients] = []
        var dirty = false
    }

    private let pending = Mutex(Pending())
    // 以下はレンダリングスレッドだけが触る
    private var active: [BiquadCoefficients]
    private var activeCount = 0
    /// 各セクション・各チャンネルの状態（z1, z2）。固定長で確保し、RT スレッドでは確保しない
    private var z1: [Double]
    private var z2: [Double]

    public init() {
        active = Array(repeating: .identity, count: Self.maxSections)
        z1 = Array(repeating: 0, count: Self.maxSections * Self.maxChannels)
        z2 = Array(repeating: 0, count: Self.maxSections * Self.maxChannels)
    }

    /// 設定を反映する（制御スレッドから）
    public func configure(lowCut: CutFilterConfig?, highCut: CutFilterConfig?, sampleRate: Double) {
        let coefficients = CutFilterDesign.sections(lowCut, kind: .lowCut, sampleRate: sampleRate)
            + CutFilterDesign.sections(highCut, kind: .highCut, sampleRate: sampleRate)
        pending.withLock {
            $0.coefficients = Array(coefficients.prefix(Self.maxSections))
            $0.dirty = true
        }
    }

    /// non-interleaved Float32 のバッファをその場で処理する（レンダリングスレッドから）
    public func process(_ bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        takePending()
        guard activeCount > 0 else { return }
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        for ch in 0..<min(abl.count, Self.maxChannels) {
            guard let p = abl[ch].mData?.assumingMemoryBound(to: Float.self) else { continue }
            process(p, frames: frames, channel: ch)
        }
    }

    /// 1 チャンネル分を処理する（テストからも使う）
    public func process(_ samples: UnsafeMutablePointer<Float>, frames: Int, channel ch: Int) {
        takePending()
        for s in 0..<activeCount {
            let c = active[s]
            let idx = s * Self.maxChannels + ch
            var s1 = z1[idx], s2 = z2[idx]
            for i in 0..<frames {
                let x = Double(samples[i])
                let y = c.b0 * x + s1
                s1 = c.b1 * x - c.a1 * y + s2
                s2 = c.b2 * x - c.a2 * y
                samples[i] = Float(y)
            }
            // 非常に小さい値（非正規化数）が残り続けると CPU 負荷が跳ね上がることがあるので 0 に丸める
            z1[idx] = abs(s1) < 1e-30 ? 0 : s1
            z2[idx] = abs(s2) < 1e-30 ? 0 : s2
        }
    }

    /// 更新があれば係数を取り込む。段数が変わったときは状態を消す（古い状態で発散・クリックするのを防ぐ）
    private func takePending() {
        _ = pending.withLockIfAvailable { p in
            guard p.dirty else { return }
            p.dirty = false
            let newCount = p.coefficients.count
            if newCount != activeCount {
                for i in z1.indices { z1[i] = 0; z2[i] = 0 }
            }
            for (i, c) in p.coefficients.enumerated() { active[i] = c }
            activeCount = newCount
        }
    }
}
