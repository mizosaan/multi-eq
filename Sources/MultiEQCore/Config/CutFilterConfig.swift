import Foundation

/// ローカット（ハイパス）／ハイカット（ローパス）の設定。
///
/// 「80 Hz より下を完全に切りたい」のように、ある周波数より外側を強く落とすためのフィルター。
/// 1 段の 2 次フィルター（12 dB/oct）では 40 Hz でも −12 dB 程度しか下がらず「完全に」とは言えないので、
/// `slope / 6` 次の Butterworth フィルター（2 次セクション `slope / 12` 段）で急峻にする。
/// 実際の計算は `CutFilterProcessor`（倍精度）、設計式は `CutFilterDesign` にある。
///
/// | slope | 次数 | 80 Hz カット時の 80 Hz | 40 Hz | 20 Hz |
/// |------:|----:|------:|---------:|---------:|
/// | 12    | 2   | −3 dB | 約 −12 dB | 約 −24 dB |
/// | 24    | 4   | −3 dB | 約 −24 dB | 約 −48 dB |
/// | 36    | 6   | −3 dB | 約 −36 dB | 約 −72 dB |
/// | 48    | 8   | −3 dB | 約 −48 dB | 約 −96 dB |
public struct CutFilterConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// カットオフ周波数（Hz）
    public var frequency: Double
    /// 減衰の傾き（dB/oct）。12 / 24 / 36 / 48 のいずれか
    public var slope: Int

    public static let slopes = [12, 24, 36, 48]
    /// 1 つのカットフィルターが使う 2 次フィルターの最大段数
    public static let maxSections = slopes.max()! / 12

    public init(enabled: Bool = true, frequency: Double, slope: Int = 24) {
        self.enabled = enabled
        self.frequency = frequency
        self.slope = slope
    }

    enum CodingKeys: String, CodingKey { case enabled, frequency, slope }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        frequency = try c.decode(Double.self, forKey: .frequency)
        slope = try c.decodeIfPresent(Int.self, forKey: .slope) ?? 24
    }

    /// 重ねる 2 次フィルターの段数（無効なら 0）
    public var sections: Int {
        enabled ? max(1, min(Self.maxSections, slope / 12)) : 0
    }

    func validate(name: String) -> [String] {
        var errors: [String] = []
        if !(10...20_000).contains(frequency) { errors.append("\(name) の frequency は 10〜20000 Hz で指定してください") }
        if !Self.slopes.contains(slope) {
            errors.append("\(name) の slope は \(Self.slopes.map(String.init).joined(separator: " / ")) のいずれかで指定してください")
        }
        return errors
    }
}
