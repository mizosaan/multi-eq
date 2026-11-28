import Foundation

/// EQ の周波数特性（振幅応答）を計算する。GUI で EQ カーブを描くために使う。
///
/// 各バンドを RBJ Audio EQ Cookbook の 2 次 IIR（biquad）とみなし、z = e^{jω} での |H| を評価する。
/// AVAudioUnitEQ の内部実装は公開されていないため、ここで描くカーブは近似である。
/// ただし parametric / shelf / pass 系の形とおおよその量は一致するので、調整の目安としては十分に使える。
public enum EQResponse {
    /// biquad の係数（a0 で正規化済み）
    struct Coefficients {
        let b0, b1, b2, a1, a2: Double
    }

    /// 1 バンドぶんの振幅応答（dB）を周波数 f で求める。bypass のバンドは 0 dB。
    public static func magnitudeDB(of band: EQBandConfig, at f: Double, sampleRate fs: Double = 48_000) -> Double {
        guard !band.bypass, let c = coefficients(for: band, sampleRate: fs) else { return 0 }
        let w = 2 * Double.pi * f / fs
        // H(e^{jω}) = (b0 + b1 e^{-jω} + b2 e^{-2jω}) / (1 + a1 e^{-jω} + a2 e^{-2jω})
        let (c1, s1, c2, s2) = (cos(w), sin(w), cos(2 * w), sin(2 * w))
        let numRe = c.b0 + c.b1 * c1 + c.b2 * c2
        let numIm = -(c.b1 * s1 + c.b2 * s2)
        let denRe = 1 + c.a1 * c1 + c.a2 * c2
        let denIm = -(c.a1 * s1 + c.a2 * s2)
        let mag2 = (numRe * numRe + numIm * numIm) / max(denRe * denRe + denIm * denIm, 1e-30)
        return 10 * log10(max(mag2, 1e-30))
    }

    /// 全バンドと全体ゲインを合成した応答（dB）。
    public static func totalDB(bands: [EQBandConfig], globalGainDB: Double, at f: Double,
                               sampleRate fs: Double = 48_000) -> Double {
        bands.reduce(globalGainDB) { $0 + magnitudeDB(of: $1, at: f, sampleRate: fs) }
    }

    static func coefficients(for band: EQBandConfig, sampleRate fs: Double) -> Coefficients? {
        // ナイキスト周波数を超えるバンドは計算できない（AVAudioUnitEQ 側でも実質無効になる）
        guard band.frequency > 0, band.frequency < fs / 2 else { return nil }
        let w0 = 2 * Double.pi * band.frequency / fs
        let cw = cos(w0)
        let q = EQMath.q(fromBandwidthOctaves: max(band.resolvedBandwidth, 0.01))
        let alpha = sin(w0) / (2 * q)
        let a = pow(10, band.gainDB / 40)  // シェルフ・ピーキング用の振幅（dB/40 であることに注意）

        let raw: (b0: Double, b1: Double, b2: Double, a0: Double, a1: Double, a2: Double)
        switch band.type {
        case .parametric:
            raw = (1 + alpha * a, -2 * cw, 1 - alpha * a, 1 + alpha / a, -2 * cw, 1 - alpha / a)
        case .lowShelf, .resonantLowShelf:
            let s = 2 * sqrt(a) * alpha
            raw = (a * ((a + 1) - (a - 1) * cw + s), 2 * a * ((a - 1) - (a + 1) * cw), a * ((a + 1) - (a - 1) * cw - s),
                   (a + 1) + (a - 1) * cw + s, -2 * ((a - 1) + (a + 1) * cw), (a + 1) + (a - 1) * cw - s)
        case .highShelf, .resonantHighShelf:
            let s = 2 * sqrt(a) * alpha
            raw = (a * ((a + 1) + (a - 1) * cw + s), -2 * a * ((a - 1) + (a + 1) * cw), a * ((a + 1) + (a - 1) * cw - s),
                   (a + 1) - (a - 1) * cw + s, 2 * ((a - 1) - (a + 1) * cw), (a + 1) - (a - 1) * cw - s)
        case .lowPass, .resonantLowPass:
            // 共振なしの lowPass は Butterworth（Q = 1/√2）とみなす
            let al = band.type == .lowPass ? sin(w0) / (2 * 0.7071) : alpha
            raw = ((1 - cw) / 2, 1 - cw, (1 - cw) / 2, 1 + al, -2 * cw, 1 - al)
        case .highPass, .resonantHighPass:
            let al = band.type == .highPass ? sin(w0) / (2 * 0.7071) : alpha
            raw = ((1 + cw) / 2, -(1 + cw), (1 + cw) / 2, 1 + al, -2 * cw, 1 - al)
        case .bandPass:
            raw = (alpha, 0, -alpha, 1 + alpha, -2 * cw, 1 - alpha)
        case .bandStop:
            raw = (1, -2 * cw, 1, 1 + alpha, -2 * cw, 1 - alpha)
        }
        return Coefficients(b0: raw.b0 / raw.a0, b1: raw.b1 / raw.a0, b2: raw.b2 / raw.a0,
                            a1: raw.a1 / raw.a0, a2: raw.a2 / raw.a0)
    }

    /// 対数軸で等間隔な周波数列（カーブ描画用）。
    public static func logFrequencies(count: Int, from low: Double = 20, to high: Double = 20_000) -> [Double] {
        guard count > 1 else { return [low] }
        let ratio = log(high / low)
        return (0..<count).map { low * exp(ratio * Double($0) / Double(count - 1)) }
    }
}
