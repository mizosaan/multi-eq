import Foundation
import MultiEQCore

/// multieq の CLI。
///
///   multieq devices                 デバイス一覧（UID・チャンネル数・サンプルレート）
///   multieq init [path]             現在のデバイス構成から設定ファイルの雛形を作る
///   multieq check [path]            設定ファイルを検査する
///   multieq run [path] [--quiet]    起動する。設定ファイルを保存し直すと自動で反映する
///
/// path の既定値は ~/.config/multieq/config.json。

let defaultConfigURL = FileManager.default.homeDirectoryForCurrentUser
    .appending(path: ".config/multieq/config.json")

/// 標準エラーへ出す（標準出力は status 表示に使うため分ける）
func logError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func configURL(_ args: ArraySlice<String>) -> URL {
    guard let path = args.first(where: { !$0.hasPrefix("-") }) else { return defaultConfigURL }
    return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
}

func usage() -> Never {
    print("""
    使い方:
      multieq devices                 オーディオデバイスの一覧を表示
      multieq init [path]             設定ファイルの雛形を作成（既定: ~/.config/multieq/config.json）
      multieq check [path]            設定ファイルを検査
      multieq run [path] [--quiet]    起動（設定ファイルの変更を自動で反映）
    """)
    exit(2)
}

// MARK: - devices

func listDevices() throws {
    let devices = try AudioDevices.all()
    let defaultOutput = try? AudioDevices.defaultOutputDevice()
    print("入力 / 出力 / レート / 名前 / UID")
    for d in devices {
        let mark = d.id == defaultOutput ? " (既定の出力)" : ""
        let kind = d.isVirtual ? " [仮想]" : d.isAggregate ? " [集約]" : ""
        print(String(format: "%3d in / %3d out / %6.0f Hz / ", d.inputChannels, d.outputChannels, d.nominalSampleRate)
              + "\(d.name)\(kind)\(mark)\n    UID: \(d.uid)")
    }
}

// MARK: - init

func writeTemplate(to url: URL) throws {
    guard !FileManager.default.fileExists(atPath: url.path) else {
        logError("既に存在します: \(url.path)（上書きしません）")
        exit(1)
    }
    let devices = try AudioDevices.all()
    let defaultOutput = try? AudioDevices.defaultOutputDevice()
    // 集約デバイスや仮想デバイスは出力先の候補から外す（BlackHole へ出力すると入力に戻ってループするため）
    let outputs = devices
        .filter { $0.outputChannels > 0 && !$0.isAggregate && !$0.isVirtual }
        .sorted { ($0.id == defaultOutput ? 0 : 1) < ($1.id == defaultOutput ? 0 : 1) }
        .enumerated()
        .map { index, d in
            OutputConfig(
                name: d.name, device: d.uid,
                // 既定の出力だけ有効にしておき、他は enabled を true にして使う
                enabled: index == 0,
                eq: [
                    EQBandConfig(type: .lowShelf, frequency: 105, gainDB: 0, q: 0.7),
                    EQBandConfig(type: .parametric, frequency: 1000, gainDB: 0, q: 1.0),
                    EQBandConfig(type: .highShelf, frequency: 8000, gainDB: 0, q: 0.7),
                ]
            )
        }
    let config = AppConfig(source: .systemTap(SystemTapConfig()), outputs: outputs)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try config.encodedJSON().write(to: url)
    print("作成しました: \(url.path)")
    print("出力先 \(outputs.count) 件のうち、既定の出力だけを有効にしています。使う出力の enabled を true にしてください。")
}

// MARK: - check

func checkConfig(at url: URL) throws -> AppConfig {
    let config = try AppConfig.load(from: url)
    let errors = config.validate()
    guard errors.isEmpty else { throw RouterError.invalidConfig(errors) }
    // デバイス名の解決まで確かめる（実行時に初めて気づくのを避ける）
    let devices = try AudioDevices.all()
    if case .device(let name) = config.source {
        _ = try AudioDevices.find(name, direction: .input, in: devices)
    }
    for o in config.outputs where o.enabled {
        _ = try AudioDevices.find(o.device, direction: .output, in: devices)
    }
    return config
}

// MARK: - run

/// 設定ファイルの変更監視。エディタによっては「別名で保存 → 置き換え」をするため、
/// ファイルディスクリプタの監視ではなく更新日時のポーリング（1 秒間隔）で検出する。
final class ConfigWatcher: @unchecked Sendable {
    private let url: URL
    private var lastModified: Date?
    private var timer: DispatchSourceTimer?

    init(url: URL) {
        self.url = url
        lastModified = Self.modificationDate(url)
    }

    func start(onChange: @escaping @Sendable () -> Void) {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let m = Self.modificationDate(self.url)
            if m != self.lastModified {
                self.lastModified = m
                onChange()
            }
        }
        t.resume()
        timer = t
    }

    private static func modificationDate(_ url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }
}

func formatStatus(_ s: RouterStatus) -> String {
    let meterWidth = 20
    let db = s.inputPeak > 0 ? 20 * log10(s.inputPeak) : -120
    // -60 dB〜0 dB を棒の長さに対応させる
    let filled = Int((max(-60, min(0, db)) + 60) / 60 * Float(meterWidth))
    var lines = [String(format: "入力 %@ %6.1f dBFS", String(repeating: "#", count: filled)
                        + String(repeating: ".", count: meterWidth - filled), db)]
    for o in s.outputs {
        lines.append(String(format: "  %@ %@  buf %5.1f/%5.1f ms  rate %.5f  underrun %d  resync %d",
                            o.running ? "ON " : "OFF", o.name, o.fillMs, o.targetMs, o.rate, o.underruns, o.resyncs))
    }
    return lines.joined(separator: "\n")
}

func run(configAt url: URL, quiet: Bool) throws -> Never {
    let router = Router(log: { logError($0) })
    try router.start(checkConfig(at: url))
    logError("起動しました。設定ファイル \(url.path) を保存すると自動で反映します。Ctrl-C で終了します。")

    let watcher = ConfigWatcher(url: url)
    watcher.start {
        do {
            router.apply(try checkConfig(at: url))
        } catch {
            logError("設定ファイルを読み込めませんでした（前の設定のまま動作します）: \(error)")
        }
    }

    // Ctrl-C / kill でタップと集約デバイスを確実に片付けてから終了する
    var signalSources: [DispatchSourceSignal] = []
    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            router.stop()
            logError("終了しました")
            exit(0)
        }
        source.resume()
        signalSources.append(source)
    }

    var statusTimer: DispatchSourceTimer?
    if !quiet {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler {
            print(formatStatus(router.status()) + "\n")
        }
        t.resume()
        statusTimer = t
    }
    withExtendedLifetime((watcher, signalSources, statusTimer)) {
        dispatchMain()
    }
}

// MARK: - エントリポイント

let args = CommandLine.arguments.dropFirst()
do {
    switch args.first {
    case "devices": try listDevices()
    case "init": try writeTemplate(to: configURL(args.dropFirst()))
    case "check":
        let url = configURL(args.dropFirst())
        let c = try checkConfig(at: url)
        print("OK: \(url.path)（有効な出力 \(c.outputs.filter(\.enabled).count) 件）")
    case "run": try run(configAt: configURL(args.dropFirst()), quiet: args.contains("--quiet"))
    default: usage()
    }
} catch {
    logError("エラー: \(error)")
    exit(1)
}
