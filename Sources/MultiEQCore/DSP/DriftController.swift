/// 入力と出力のクロックずれ（ドリフト）を吸収するための再生速度コントローラ。
///
/// 再生用バッファの充填量を一定周期で観測し、目標値との差に応じて Varispeed の rate を
/// 1.0 の周りでわずかに上下させる PI 制御を行う。
///
/// - 充填量が目標より多い → 入力の方が速い → rate を上げて多めに消費する
/// - 充填量が目標より少ない → 出力の方が速い → rate を下げて消費を抑える
///
/// 充填量はコールバック単位（数百フレーム）で鋸歯状に揺れるため、指数移動平均で平滑化してから使う。
/// rate の可動域は既定で ±0.5%（= 約 8.6 セント）。実際のドリフトは数十 ppm 程度なので十分に足り、
/// かつ音程の変化はまず知覚できない。
///
/// 純粋な値型にしてあるので、オーディオ API なしで単体テストできる。
public struct DriftController: Sendable {
    /// 目標の充填量（フレーム数）
    public var targetFrames: Double
    public let sampleRate: Double
    /// rate の 1.0 からの最大偏差（0.005 = ±0.5%）
    public let maxDeviation: Double
    /// 比例ゲイン（誤差 1 秒あたりの rate 偏差）
    public let kp: Double
    /// 積分ゲイン（誤差の時間積分 1 秒² あたりの rate 偏差）
    public let ki: Double
    /// 充填量の指数移動平均の係数（0〜1、大きいほど新しい観測を重視）
    public let smoothing: Double

    public private(set) var smoothedFill: Double?
    public private(set) var integral: Double = 0
    public private(set) var rate: Double = 1.0

    public init(
        targetFrames: Double,
        sampleRate: Double,
        maxDeviation: Double = 0.005,
        kp: Double = 0.05,
        ki: Double = 0.005,
        smoothing: Double = 0.1
    ) {
        self.targetFrames = targetFrames
        self.sampleRate = sampleRate
        self.maxDeviation = maxDeviation
        self.kp = kp
        self.ki = ki
        self.smoothing = smoothing
    }

    /// 観測値を 1 つ与え、新しい rate を返す。
    /// - Parameters:
    ///   - fillFrames: 現在の充填量（フレーム数）
    ///   - dt: 前回の update からの経過秒数
    ///   - active: 再生中か（プライミング中は充填量が意味を持たないので制御を止める）
    public mutating func update(fillFrames: Int, dt: Double, active: Bool = true) -> Double {
        guard active, sampleRate > 0 else {
            // 待機中は積分を捨てて rate を 1.0 に戻す。再開時に古い積分値で暴れないようにするため。
            smoothedFill = nil
            integral = 0
            rate = 1.0
            return rate
        }
        let fill = Double(fillFrames)
        let s = smoothedFill.map { $0 + smoothing * (fill - $0) } ?? fill
        smoothedFill = s

        let errorSeconds = (s - targetFrames) / sampleRate
        // 積分のワインドアップ防止: 積分項だけで可動域を超えないように積分値自体を制限する
        let integralLimit = ki > 0 ? maxDeviation / ki : 0
        integral = clamp(integral + errorSeconds * dt, -integralLimit, integralLimit)

        let deviation = clamp(kp * errorSeconds + ki * integral, -maxDeviation, maxDeviation)
        rate = 1.0 + deviation
        return rate
    }

    /// 目標値の変更（出力ごとの遅延設定の変更時など）。積分はリセットする。
    public mutating func retarget(_ frames: Double) {
        targetFrames = frames
        integral = 0
    }
}

@inline(__always)
func clamp<T: Comparable>(_ value: T, _ lower: T, _ upper: T) -> T {
    min(max(value, lower), upper)
}
