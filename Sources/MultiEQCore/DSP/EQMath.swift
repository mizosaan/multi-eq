import Foundation

/// EQ 関連の換算式。
public enum EQMath {
    /// Q 値をオクターブ単位の帯域幅に換算する。
    ///
    /// `AVAudioUnitEQ` のバンドは帯域幅をオクターブで受け取るが、一般的な EQ（REW や AutoEQ の出力など）は
    /// Q で表記されることが多いので相互変換を用意する。RBJ Audio EQ Cookbook の関係式
    ///   1/Q = 2 sinh( ln2/2 · BW )
    /// を BW について解いた
    ///   BW = (2 / ln2) · asinh( 1 / (2Q) )
    /// を用いる。例: Q = 1.41 → 約 1.0 oct、Q = 0.707 → 約 1.9 oct。
    public static func bandwidthOctaves(fromQ q: Double) -> Double {
        precondition(q > 0, "Q は正の値が必要")
        return (2.0 / log(2.0)) * asinh(1.0 / (2.0 * q))
    }

    /// オクターブ単位の帯域幅を Q 値に換算する（`bandwidthOctaves(fromQ:)` の逆関数）。
    public static func q(fromBandwidthOctaves bw: Double) -> Double {
        precondition(bw > 0, "帯域幅は正の値が必要")
        return 1.0 / (2.0 * sinh(log(2.0) / 2.0 * bw))
    }

    /// dB をリニアの振幅倍率に換算する。
    public static func linearGain(fromDecibels db: Double) -> Double {
        pow(10.0, db / 20.0)
    }
}
