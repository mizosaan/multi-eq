import Foundation

/// アプリ全体の設定（JSON ファイルと 1 対 1 に対応する）。
///
/// どのキーも省略可能で、省略時は既定値を使う。設定を書き換えるとホットリロードされ、
/// 構造（デバイス・エフェクトの種類と並び・EQ のバンド数）が同じであれば、無音にならずにその場で反映される。
public struct AppConfig: Codable, Equatable, Sendable {
    public var source: SourceConfig
    /// 内部で扱うチャンネル数（既定 2 = ステレオ）
    public var channels: Int
    /// 入力から出力までの基本遅延（ミリ秒）。小さいほど遅延は減るが、途切れやすくなる。
    public var latencyMs: Double
    public var outputs: [OutputConfig]

    public init(
        source: SourceConfig = .systemTap(SystemTapConfig()),
        channels: Int = 2,
        latencyMs: Double = 40,
        outputs: [OutputConfig] = []
    ) {
        self.source = source
        self.channels = channels
        self.latencyMs = latencyMs
        self.outputs = outputs
    }

    enum CodingKeys: String, CodingKey { case source, channels, latencyMs, outputs }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decodeIfPresent(SourceConfig.self, forKey: .source) ?? .systemTap(SystemTapConfig())
        channels = try c.decodeIfPresent(Int.self, forKey: .channels) ?? 2
        latencyMs = try c.decodeIfPresent(Double.self, forKey: .latencyMs) ?? 40
        outputs = try c.decodeIfPresent([OutputConfig].self, forKey: .outputs) ?? []
    }

    /// 値の範囲を検査する。問題があれば人間が読めるメッセージの配列を返す（空なら妥当）。
    public func validate() -> [String] {
        var errors: [String] = []
        // 3 チャンネル以上はチャンネルレイアウトの指定が要るため、現状はステレオまでに限る
        if !(1...2).contains(channels) { errors.append("channels は 1 または 2 で指定してください（現在 \(channels)）") }
        if !(5...1000).contains(latencyMs) { errors.append("latencyMs は 5〜1000 で指定してください（現在 \(latencyMs)）") }
        if outputs.isEmpty { errors.append("outputs が空です。少なくとも 1 つの出力先を指定してください") }
        for (i, o) in outputs.enumerated() {
            errors += o.validate().map { "outputs[\(i)] (\(o.displayName)): \($0)" }
        }
        // 同じデバイスへの二重出力は、同じ AUHAL を 2 つのエンジンが取り合うことになり不安定になるので禁止する
        let devices = outputs.filter(\.enabled).map { $0.device.lowercased() }
        for d in Set(devices) where devices.filter({ $0 == d }).count > 1 {
            errors.append("同じ出力デバイス \"\(d)\" が複数の outputs に指定されています")
        }
        return errors
    }

    /// JSON ファイルから読み込む。
    public static func load(from url: URL) throws -> AppConfig {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(AppConfig.self, from: data)
    }

    /// 整形済み JSON として書き出す。
    public func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

// MARK: - 入力源

/// 音の入力源。
public enum SourceConfig: Codable, Equatable, Sendable {
    /// Core Audio Process Tap でシステムの再生音を取り込む（ドライバ不要、macOS 14.2+）。
    case systemTap(SystemTapConfig)
    /// 入力デバイス（BlackHole などの仮想デバイス）から取り込む。
    case device(name: String)

    enum CodingKeys: String, CodingKey { case type, device, includeBundleIDs, excludeBundleIDs, muteOriginal }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decodeIfPresent(String.self, forKey: .type) ?? "systemTap"
        switch type {
        case "systemTap":
            self = .systemTap(SystemTapConfig(
                includeBundleIDs: try c.decodeIfPresent([String].self, forKey: .includeBundleIDs) ?? [],
                excludeBundleIDs: try c.decodeIfPresent([String].self, forKey: .excludeBundleIDs) ?? [],
                muteOriginal: try c.decodeIfPresent(Bool.self, forKey: .muteOriginal) ?? true
            ))
        case "device":
            self = .device(name: try c.decode(String.self, forKey: .device))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c,
                debugDescription: "source.type は \"systemTap\" または \"device\" です（指定値: \(type)）"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .systemTap(let t):
            try c.encode("systemTap", forKey: .type)
            try c.encode(t.includeBundleIDs, forKey: .includeBundleIDs)
            try c.encode(t.excludeBundleIDs, forKey: .excludeBundleIDs)
            try c.encode(t.muteOriginal, forKey: .muteOriginal)
        case .device(let name):
            try c.encode("device", forKey: .type)
            try c.encode(name, forKey: .device)
        }
    }
}

public struct SystemTapConfig: Equatable, Sendable {
    /// 空でなければ、これらのアプリだけを取り込む（例: ["com.spotify.client"]）。macOS 26+。
    public var includeBundleIDs: [String]
    /// 取り込みから除外するアプリ（自分自身は常に除外する）。macOS 26+。
    public var excludeBundleIDs: [String]
    /// 取り込んだ元の音をミュートするか。false にすると元の出力先からも鳴り続ける。
    public var muteOriginal: Bool

    public init(includeBundleIDs: [String] = [], excludeBundleIDs: [String] = [], muteOriginal: Bool = true) {
        self.includeBundleIDs = includeBundleIDs
        self.excludeBundleIDs = excludeBundleIDs
        self.muteOriginal = muteOriginal
    }
}

// MARK: - 出力

/// 出力先 1 つぶんの設定。
public struct OutputConfig: Codable, Equatable, Sendable {
    /// 表示用の名前（省略時はデバイス名）
    public var name: String?
    /// 出力デバイスの UID または名前（完全一致 → 大文字小文字を無視した部分一致の順で探す）
    public var device: String
    public var enabled: Bool
    public var mute: Bool
    /// 全体のゲイン（dB、-96〜24）
    public var gainDB: Double
    /// 追加の遅延（ミリ秒）。スピーカーまでの距離やデバイスごとの遅延差を揃えるのに使う。
    public var delayMs: Double
    public var channelMode: ChannelMode
    public var eq: [EQBandConfig]
    public var effects: [EffectConfig]
    /// ローカット（この周波数より下を強く落とす）。nil なら使わない
    public var lowCut: CutFilterConfig?
    /// ハイカット（この周波数より上を強く落とす）。nil なら使わない
    public var highCut: CutFilterConfig?

    public init(
        name: String? = nil, device: String, enabled: Bool = true, mute: Bool = false,
        gainDB: Double = 0, delayMs: Double = 0, channelMode: ChannelMode = .stereo,
        eq: [EQBandConfig] = [], effects: [EffectConfig] = [],
        lowCut: CutFilterConfig? = nil, highCut: CutFilterConfig? = nil
    ) {
        self.name = name
        self.device = device
        self.enabled = enabled
        self.mute = mute
        self.gainDB = gainDB
        self.delayMs = delayMs
        self.channelMode = channelMode
        self.eq = eq
        self.effects = effects
        self.lowCut = lowCut
        self.highCut = highCut
    }

    public var displayName: String { name ?? device }

    enum CodingKeys: String, CodingKey { case name, device, enabled, mute, gainDB, delayMs, channelMode, eq, effects, lowCut, highCut }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        device = try c.decode(String.self, forKey: .device)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        mute = try c.decodeIfPresent(Bool.self, forKey: .mute) ?? false
        gainDB = try c.decodeIfPresent(Double.self, forKey: .gainDB) ?? 0
        delayMs = try c.decodeIfPresent(Double.self, forKey: .delayMs) ?? 0
        channelMode = try c.decodeIfPresent(ChannelMode.self, forKey: .channelMode) ?? .stereo
        eq = try c.decodeIfPresent([EQBandConfig].self, forKey: .eq) ?? []
        effects = try c.decodeIfPresent([EffectConfig].self, forKey: .effects) ?? []
        lowCut = try c.decodeIfPresent(CutFilterConfig.self, forKey: .lowCut)
        highCut = try c.decodeIfPresent(CutFilterConfig.self, forKey: .highCut)
    }

    func validate() -> [String] {
        var errors: [String] = []
        if device.isEmpty { errors.append("device が空です") }
        if !(-96...24).contains(gainDB) { errors.append("gainDB は -96〜24 で指定してください") }
        if !(0...2000).contains(delayMs) { errors.append("delayMs は 0〜2000 で指定してください") }
        // AVAudioUnitEQ のバンド数の上限は実装依存だが、実用上 32 で十分
        if eq.count > 32 { errors.append("eq のバンドは 32 個までです") }
        for (i, b) in eq.enumerated() { errors += b.validate().map { "eq[\(i)]: \($0)" } }
        for (i, e) in effects.enumerated() { errors += e.validate().map { "effects[\(i)]: \($0)" } }
        errors += lowCut?.validate(name: "lowCut") ?? []
        errors += highCut?.validate(name: "highCut") ?? []
        // ローカットがハイカットより上だと、全帯域が消えて無音になる
        if let low = lowCut, let high = highCut, low.enabled, high.enabled, low.frequency >= high.frequency {
            errors.append("lowCut の周波数（\(Int(low.frequency)) Hz）は highCut（\(Int(high.frequency)) Hz）より低くしてください")
        }
        return errors
    }

    /// 稼働中のパイプラインに対して「作り直さずにパラメータだけ更新」できるかの判定用キー。
    /// デバイス・エフェクトの種類と並び・EQ バンド数が同じなら、AVAudioUnit の差し替えは要らない。
    public var structureKey: String {
        let fx = effects.map(\.kind.rawValue).joined(separator: ",")
        return "\(device.lowercased())|eq:\(eq.count)|fx:\(fx)"
    }
}

/// EQ のフィルタ種別（AVAudioUnitEQFilterType と対応）。
public enum EQFilterKind: String, Codable, Sendable, CaseIterable {
    case parametric, lowPass, highPass, resonantLowPass, resonantHighPass
    case bandPass, bandStop, lowShelf, highShelf, resonantLowShelf, resonantHighShelf
}

/// EQ のバンド 1 つ。
public struct EQBandConfig: Codable, Equatable, Sendable {
    public var type: EQFilterKind
    /// 中心（またはカットオフ）周波数（Hz）
    public var frequency: Double
    /// ゲイン（dB）。parametric / shelf 系でのみ意味を持つ
    public var gainDB: Double
    /// Q 値。`bandwidth` と両方あれば `bandwidth` を優先する
    public var q: Double?
    /// 帯域幅（オクターブ）
    public var bandwidth: Double?
    public var bypass: Bool

    public init(type: EQFilterKind = .parametric, frequency: Double, gainDB: Double = 0,
                q: Double? = nil, bandwidth: Double? = nil, bypass: Bool = false) {
        self.type = type
        self.frequency = frequency
        self.gainDB = gainDB
        self.q = q
        self.bandwidth = bandwidth
        self.bypass = bypass
    }

    enum CodingKeys: String, CodingKey { case type, frequency, gainDB, q, bandwidth, bypass }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decodeIfPresent(EQFilterKind.self, forKey: .type) ?? .parametric
        frequency = try c.decode(Double.self, forKey: .frequency)
        gainDB = try c.decodeIfPresent(Double.self, forKey: .gainDB) ?? 0
        q = try c.decodeIfPresent(Double.self, forKey: .q)
        bandwidth = try c.decodeIfPresent(Double.self, forKey: .bandwidth)
        bypass = try c.decodeIfPresent(Bool.self, forKey: .bypass) ?? false
    }

    /// AVAudioUnitEQ に渡す帯域幅（オクターブ）。未指定時は Q = 1.0 相当（約 1.39 oct）。
    public var resolvedBandwidth: Double {
        if let bandwidth { return bandwidth }
        return EQMath.bandwidthOctaves(fromQ: q ?? 1.0)
    }

    func validate() -> [String] {
        var errors: [String] = []
        if !(10...24_000).contains(frequency) { errors.append("frequency は 10〜24000 Hz で指定してください") }
        if !(-96...24).contains(gainDB) { errors.append("gainDB は -96〜24 で指定してください") }
        if let q, q <= 0 { errors.append("q は正の値で指定してください") }
        if let bandwidth, !(0.05...5).contains(bandwidth) { errors.append("bandwidth は 0.05〜5 oct で指定してください") }
        return errors
    }
}
