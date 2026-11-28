import Foundation

/// エフェクトの種別。
public enum EffectKind: String, Codable, Sendable, CaseIterable {
    case reverb
    case delay
    case distortion
    /// 任意の Audio Unit（サードパーティ製プラグイン含む）
    case audioUnit
}

/// エフェクト 1 つぶんの設定。種別ごとに使うキーが異なるため、全キーを省略可能な 1 つの型にまとめている。
///
/// 例:
/// ```json
/// {"type": "reverb", "preset": "mediumHall", "wetDryMix": 20}
/// {"type": "delay", "time": 0.25, "feedback": 30, "lowPassCutoff": 8000, "wetDryMix": 20}
/// {"type": "distortion", "preset": "multiBrokenSpeaker", "preGain": -6, "wetDryMix": 50}
/// {"type": "audioUnit", "componentType": "aufx", "componentSubType": "dcmp", "componentManufacturer": "appl",
///  "parameters": {"0": -20}}
/// ```
public struct EffectConfig: Codable, Equatable, Sendable {
    public var kind: EffectKind
    public var bypass: Bool
    /// 0〜100（%）。reverb / delay / distortion
    public var wetDryMix: Double?
    /// プリセット名。reverb（smallRoom, mediumHall, cathedral など）/ distortion
    public var preset: String?
    /// 遅延時間（秒、0〜2）。delay
    public var time: Double?
    /// フィードバック（%、-100〜100）。delay
    public var feedback: Double?
    /// フィードバック経路のローパス（Hz）。delay
    public var lowPassCutoff: Double?
    /// 入力ゲイン（dB）。distortion
    public var preGain: Double?
    /// 4 文字コード。audioUnit
    public var componentType: String?
    public var componentSubType: String?
    public var componentManufacturer: String?
    /// AU パラメータのアドレス（10 進文字列）→ 値。audioUnit
    public var parameters: [String: Double]?

    public init(kind: EffectKind, bypass: Bool = false, wetDryMix: Double? = nil, preset: String? = nil,
                time: Double? = nil, feedback: Double? = nil, lowPassCutoff: Double? = nil,
                preGain: Double? = nil, componentType: String? = nil, componentSubType: String? = nil,
                componentManufacturer: String? = nil, parameters: [String: Double]? = nil) {
        self.kind = kind
        self.bypass = bypass
        self.wetDryMix = wetDryMix
        self.preset = preset
        self.time = time
        self.feedback = feedback
        self.lowPassCutoff = lowPassCutoff
        self.preGain = preGain
        self.componentType = componentType
        self.componentSubType = componentSubType
        self.componentManufacturer = componentManufacturer
        self.parameters = parameters
    }

    enum CodingKeys: String, CodingKey {
        case kind = "type"
        case bypass, wetDryMix, preset, time, feedback, lowPassCutoff, preGain
        case componentType, componentSubType, componentManufacturer, parameters
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(EffectKind.self, forKey: .kind)
        bypass = try c.decodeIfPresent(Bool.self, forKey: .bypass) ?? false
        wetDryMix = try c.decodeIfPresent(Double.self, forKey: .wetDryMix)
        preset = try c.decodeIfPresent(String.self, forKey: .preset)
        time = try c.decodeIfPresent(Double.self, forKey: .time)
        feedback = try c.decodeIfPresent(Double.self, forKey: .feedback)
        lowPassCutoff = try c.decodeIfPresent(Double.self, forKey: .lowPassCutoff)
        preGain = try c.decodeIfPresent(Double.self, forKey: .preGain)
        componentType = try c.decodeIfPresent(String.self, forKey: .componentType)
        componentSubType = try c.decodeIfPresent(String.self, forKey: .componentSubType)
        componentManufacturer = try c.decodeIfPresent(String.self, forKey: .componentManufacturer)
        parameters = try c.decodeIfPresent([String: Double].self, forKey: .parameters)
    }

    func validate() -> [String] {
        var errors: [String] = []
        if let w = wetDryMix, !(0...100).contains(w) { errors.append("wetDryMix は 0〜100 で指定してください") }
        switch kind {
        case .reverb:
            if let p = preset, ReverbPresetName(rawValue: p) == nil {
                errors.append("reverb の preset \"\(p)\" は不明です（\(ReverbPresetName.allCases.map(\.rawValue).joined(separator: ", "))）")
            }
        case .delay:
            if let t = time, !(0...2).contains(t) { errors.append("delay の time は 0〜2 秒で指定してください") }
            if let f = feedback, !(-100...100).contains(f) { errors.append("delay の feedback は -100〜100 で指定してください") }
        case .distortion:
            if let p = preset, DistortionPresetName(rawValue: p) == nil {
                errors.append("distortion の preset \"\(p)\" は不明です")
            }
        case .audioUnit:
            for (key, value) in [("componentType", componentType), ("componentSubType", componentSubType),
                                 ("componentManufacturer", componentManufacturer)] {
                if value.flatMap(FourCC.code(from:)) == nil {
                    errors.append("audioUnit には 4 文字の \(key) が必要です")
                }
            }
            for key in (parameters ?? [:]).keys where UInt64(key) == nil {
                errors.append("audioUnit の parameters のキー \"\(key)\" はパラメータのアドレス（整数）である必要があります")
            }
        }
        return errors
    }
}

/// AVAudioUnitReverbPreset に対応する名前。
public enum ReverbPresetName: String, CaseIterable, Sendable {
    case smallRoom, mediumRoom, largeRoom, mediumHall, largeHall, plate
    case mediumChamber, largeChamber, cathedral, largeRoom2, mediumHall2, mediumHall3, largeHall2
}

/// AVAudioUnitDistortionPreset に対応する名前。
public enum DistortionPresetName: String, CaseIterable, Sendable {
    case drumsBitBrush, drumsBufferBeats, drumsLoFi, multiBrokenSpeaker, multiCellphoneConcert
    case multiDecimated1, multiDecimated2, multiDecimated3, multiDecimated4
    case multiDistortedFunk, multiDistortedCubed, multiDistortedSquared, multiEcho1, multiEcho2
    case multiEchoTight1, multiEchoTight2, multiEverythingIsBroken, speechAlienChatter
    case speechCosmicInterference, speechGoldenPi, speechRadioTower, speechWaves
}

/// 4 文字コード（'aufx' など）と OSType の相互変換。
public enum FourCC {
    /// ASCII 4 文字を OSType に変換する。4 文字でない・ASCII でない場合は nil。
    public static func code(from string: String) -> UInt32? {
        let bytes = Array(string.utf8)
        guard bytes.count == 4, bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return nil }
        return bytes.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    public static func string(from code: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> UInt32($0)) & 0xFF) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
