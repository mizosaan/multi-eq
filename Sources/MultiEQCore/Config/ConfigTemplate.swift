import Foundation

extension AppConfig {
    /// 既定の設定ファイルの場所（CLI と GUI で共用する）
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/multieq/config.json")
    }

    /// 現在のデバイス構成から雛形を作る。
    ///
    /// 出力先の候補から集約デバイスと仮想デバイスを外す。BlackHole などへ出力すると、
    /// その音が入力に戻ってループするためである。既定の出力だけを有効にし、残りは無効のまま並べておく。
    public static func template(devices: [AudioDeviceInfo], defaultOutputID: AudioDeviceIDValue?) -> AppConfig {
        let outputs = devices
            .filter { $0.outputChannels > 0 && !$0.isAggregate && !$0.isVirtual }
            .sorted { ($0.id == defaultOutputID ? 0 : 1) < ($1.id == defaultOutputID ? 0 : 1) }
            .enumerated()
            .map { index, d in
                OutputConfig(name: d.name, device: d.uid, enabled: index == 0, eq: OutputConfig.defaultEQ)
            }
        return AppConfig(source: .systemTap(SystemTapConfig()), outputs: outputs)
    }

    /// 書き出し（親ディレクトリがなければ作る）
    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // 書きかけのファイルを CLI 側のウォッチャが読まないよう、atomic に置き換える
        try encodedJSON().write(to: url, options: .atomic)
    }
}

/// AudioDeviceID を Core Audio を import せずに扱うための別名（UInt32）
public typealias AudioDeviceIDValue = UInt32

extension OutputConfig {
    /// 新しい出力に入れておく 3 バンドのフラットな EQ（低域シェルフ・中域・高域シェルフ）
    public static var defaultEQ: [EQBandConfig] {
        [
            EQBandConfig(type: .lowShelf, frequency: 105, gainDB: 0, q: 0.7),
            EQBandConfig(type: .parametric, frequency: 1000, gainDB: 0, q: 1.0),
            EQBandConfig(type: .highShelf, frequency: 8000, gainDB: 0, q: 0.7),
        ]
    }
}
