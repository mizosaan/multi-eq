import Foundation
import MultiEQCore
import Observation

/// 自前の仮想オーディオドライバ（MultiEQDriver.driver）のインストール状態の確認と、導入・削除。
///
/// ドライバは /Library/Audio/Plug-Ins/HAL に置く必要があり、置いたあとに coreaudiod を再起動して
/// 読み込ませる。どちらも管理者権限が要るため、アプリに同梱した install-driver.sh を
/// AppleScript の `do shell script … with administrator privileges` で実行する
/// （パスワードの入力ダイアログは OS が出す。アプリがパスワードを扱うことはない）。
///
/// 作られる仮想デバイスの数は、ドライバの Info.plist の `MultiEQDeviceCount` で決まる。
/// 数を変えるには、その台数用に署名済みのドライバでインストールし直す（coreaudiod の再起動を伴う）。
@MainActor
@Observable
final class DriverManager {
    static let installedURL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/MultiEQDriver.driver")
    static let virtualUIDPrefix = "ws.kazu.multieq.virtual."
    static let countRange = 1...16

    /// インストールされているドライバの設定上のデバイス数（未インストールなら nil）
    private(set) var installedCount: Int?
    /// 実際に Core Audio に現れている仮想デバイス（coreaudiod が読み込めていれば installedCount と一致する）
    private(set) var activeDevices: [AudioDeviceInfo] = []
    /// インストール・削除の実行中か
    private(set) var isBusy = false
    private(set) var lastResult: String?
    /// インストールするときのデバイス数（UI で選ぶ）
    var requestedCount = 2

    static func isOwnVirtualDevice(_ d: AudioDeviceInfo) -> Bool {
        d.uid.hasPrefix(virtualUIDPrefix)
    }

    var isInstalled: Bool { installedCount != nil }

    /// アプリに同梱した、台数 count 用のドライバ。台数ごとに Developer ID で署名・公証済みのものを
    /// 同梱しており、インストール時に再署名しない（配布時の署名を保つ）。`swift run` で起動した場合は存在しない
    private func bundledDriverURL(count: Int) -> URL? {
        Bundle.main.resourceURL?.appending(path: "Drivers/MultiEQDriver-\(count).driver")
            .nilIfMissing
    }
    private var bundledScriptURL: URL? {
        Bundle.main.url(forResource: "install-driver", withExtension: "sh")
    }
    var canInstall: Bool { bundledDriverURL(count: 1) != nil && bundledScriptURL != nil }

    func refresh(devices: [AudioDeviceInfo]) {
        let plist = Self.installedURL.appending(path: "Contents/Info.plist")
        if let dict = NSDictionary(contentsOf: plist) {
            installedCount = (dict["MultiEQDeviceCount"] as? NSNumber)?.intValue ?? 2
        } else {
            installedCount = nil
        }
        activeDevices = devices.filter(Self.isOwnVirtualDevice).sorted { $0.name < $1.name }
        if let installedCount, !isBusy { requestedCount = installedCount }
    }

    func install() async {
        let count = min(max(requestedCount, Self.countRange.lowerBound), Self.countRange.upperBound)
        guard let driver = bundledDriverURL(count: count), let script = bundledScriptURL else {
            lastResult = "アプリにドライバが同梱されていません（scripts/build-app.sh でビルドした .app から実行してください）"
            return
        }
        await runPrivileged(
            command: "\(shellQuote(script.path)) --count \(count) --driver \(shellQuote(driver.path))",
            success: "仮想デバイスを \(count) 個インストールしました"
        )
    }

    func uninstall() async {
        guard let script = bundledScriptURL else {
            lastResult = "アプリにアンインストール用スクリプトが同梱されていません"
            return
        }
        await runPrivileged(command: "\(shellQuote(script.path)) --uninstall", success: "仮想デバイスを削除しました")
    }

    /// 管理者権限でコマンドを実行する。ユーザーがパスワード入力を取り消した場合もエラーとして表示する。
    private func runPrivileged(command: String, success: String) async {
        isBusy = true
        defer { isBusy = false }
        // AppleScript の文字列リテラルの中に入れるので、\ と " をエスケープする
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with administrator privileges"

        let result = await Task.detached { () -> (Int32, String) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", source]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                return (-1, error.localizedDescription)
            }
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return (process.terminationStatus, output)
        }.value

        // スクリプトの出力は成否にかかわらずログファイルに残す（インストール失敗の原因調査に使う）
        let output = result.1.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.0 == 0 {
            lastResult = success
            FileLogger.shared.info("仮想デバイス: \(success)\n\(output)")
        } else if output.contains("-128") {
            lastResult = "キャンセルしました"
            FileLogger.shared.info("仮想デバイス: 管理者認証がキャンセルされました")
        } else {
            lastResult = "失敗しました: \(output)"
            FileLogger.shared.error("仮想デバイスのインストール／削除に失敗しました（終了コード \(result.0)）\n\(output)")
        }
        // coreaudiod の再起動後、デバイスが現れるまで少し時間がかかる。一覧の更新は AudioDeviceWatcher が行う
    }

    private func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

private extension URL {
    /// ファイルが存在しなければ nil
    var nilIfMissing: URL? { FileManager.default.fileExists(atPath: path) ? self : nil }
}
