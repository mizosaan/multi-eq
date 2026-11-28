import AppKit
import Foundation
import MultiEQCore

/// 不具合報告用の診断情報をまとめ、開発者へ送る。
///
/// 「問題を報告…」で次のものを 1 つの zip にまとめてデスクトップに保存し、メールの作成画面を開く。
/// - ログファイル（~/Library/Logs/MultiEQ/MultiEQ*.log）
/// - 設定ファイル（~/.config/multieq/config.json）
/// - 環境情報（アプリ・OS・機種、オーディオデバイス一覧、仮想デバイスの状態、各出力の状態）
/// - MultiEQ のクラッシュレポート（~/Library/Logs/DiagnosticReports、直近 30 日）
///
/// 送信は利用者がメールの画面で行う（アプリが自動で外部へ送ることはない）。
/// 宛先は配布ビルド時に Info.plist の `MultiEQSupportEmail` へ埋め込む（scripts/build-app.sh の SUPPORT_EMAIL）。
@MainActor
enum Diagnostics {
    static var appVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info["CFBundleVersion"] as? String ?? "-"
        return "\(version) (\(build))"
    }

    /// 宛先のメールアドレス（未設定なら nil。その場合は zip を Finder で示すだけにする）
    static var supportEmail: String? {
        (Bundle.main.object(forInfoDictionaryKey: "MultiEQSupportEmail") as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 1 行の環境概要（ログの起動行に使う）
    static var systemSummary: String {
        "macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(hardwareModel), \(architecture)"
    }

    private static var hardwareModel: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &buffer, &size, nil, 0)
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static var architecture: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }

    // MARK: - レポートの作成

    /// 診断情報の zip をデスクトップに作り、その URL を返す。
    static func makeReport(model: AppModel) throws -> URL {
        FileLogger.shared.info("不具合報告用の診断情報を作成します")
        FileLogger.shared.flush()  // 書き込み待ちのログを確実にファイルへ出してから集める

        let fm = FileManager.default
        let stamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)
            .dateTimeSeparator(.standard).timeSeparator(.omitted))
            .replacingOccurrences(of: " ", with: "-")
        let name = "MultiEQ-report-\(stamp)"
        let work = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let folder = work.appending(path: name)
        try fm.createDirectory(at: folder.appending(path: "logs"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        for log in FileLogger.shared.allFiles {
            try fm.copyItem(at: log, to: folder.appending(path: "logs/\(log.lastPathComponent)"))
        }
        if fm.fileExists(atPath: model.configURL.path) {
            try fm.copyItem(at: model.configURL, to: folder.appending(path: "config.json"))
        }
        try systemReport(model: model).write(to: folder.appending(path: "system.txt"), atomically: true, encoding: .utf8)
        try copyCrashReports(to: folder.appending(path: "crash"))

        let desktop = fm.urls(for: .desktopDirectory, in: .userDomainMask).first ?? fm.homeDirectoryForCurrentUser
        let zip = desktop.appending(path: "\(name).zip")
        try zipFolder(folder, to: zip)
        FileLogger.shared.info("診断情報を作成しました: \(zip.path)")
        return zip
    }

    /// 環境情報のテキスト
    private static func systemReport(model: AppModel) -> String {
        var lines: [String] = []
        lines.append("MultiEQ \(appVersion)")
        lines.append("作成日時: \(Date.now.formatted(.iso8601))")
        lines.append("OS: macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("機種: \(hardwareModel) / \(architecture)")
        lines.append("")
        lines.append("== 状態 ==")
        lines.append("再生中: \(model.isRunning ? "はい" : "いいえ")")
        lines.append("直近のエラー: \(model.errorMessage ?? "なし")")
        if let status = model.status {
            lines.append(String(format: "入力: %.0f Hz", status.inputSampleRate))
            for o in status.outputs {
                lines.append(String(format: "出力 %@ → %@: %@, バッファ %.1f/%.1f ms, rate %.5f, 途切れ %d, 再同期 %d, 溢れ %d",
                                    o.name, o.deviceName, o.running ? "動作中" : "停止", o.fillMs, o.targetMs,
                                    o.rate, o.underruns, o.resyncs, o.overflows))
            }
        }
        lines.append("")
        lines.append("== 仮想デバイス ==")
        lines.append("インストール: \(model.driver.installedCount.map { "\($0) 個" } ?? "なし")")
        lines.append("認識: \(model.driver.activeDevices.map(\.name).joined(separator: ", "))")
        lines.append("")
        lines.append("== オーディオデバイス ==")
        let defaultOutput = try? AudioDevices.defaultOutputDevice()
        for d in model.devices {
            lines.append(String(format: "%@%@ [in %d / out %d / %.0f Hz]%@ UID=%@",
                                d.id == defaultOutput ? "* " : "  ", d.name, d.inputChannels, d.outputChannels,
                                d.nominalSampleRate, d.isVirtual ? " virtual" : d.isAggregate ? " aggregate" : "", d.uid))
        }
        lines.append("（* は既定の出力）")
        return lines.joined(separator: "\n") + "\n"
    }

    /// MultiEQ のクラッシュレポート（直近 30 日）をコピーする
    private static func copyCrashReports(to dir: URL) throws {
        let fm = FileManager.default
        let source = fm.homeDirectoryForCurrentUser.appending(path: "Library/Logs/DiagnosticReports")
        guard let items = try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        let since = Date.now.addingTimeInterval(-30 * 24 * 3600)
        let reports = items.filter { url in
            let name = url.lastPathComponent
            guard name.hasPrefix("MultiEQ"), ["ips", "crash", "diag"].contains(url.pathExtension) else { return false }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return (modified ?? .distantPast) > since
        }
        guard !reports.isEmpty else { return }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for r in reports { try? fm.copyItem(at: r, to: dir.appending(path: r.lastPathComponent)) }
    }

    /// ditto で zip にする（日本語のファイル名も崩れない）。拡張属性（__MACOSX/._*）は含めない。
    /// 受け取った側が Windows や他のツールで開いたときに余計なファイルが見えないようにするため
    private static func zipFolder(_ folder: URL, to zip: URL) throws {
        try? FileManager.default.removeItem(at: zip)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--norsrc", "--noextattr", "--keepParent", folder.path, zip.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "zip の作成に失敗しました"])
        }
    }

    // MARK: - 送付

    /// レポートを作り、メールの作成画面を開く。メールを使えない場合は Finder で zip を示す。
    static func sendReport(model: AppModel) {
        let zip: URL
        do {
            zip = try makeReport(model: model)
        } catch {
            model.errorMessage = "診断情報を作成できませんでした: \(error.localizedDescription)"
            return
        }
        // zip の場所は常に Finder で示す（Gmail など Web メールで送る場合は、ここから添付してもらう）
        NSWorkspace.shared.activateFileViewerSelecting([zip])

        guard let email = supportEmail else {
            // 宛先を埋め込んでいない配布ビルド: 保存場所と送り方を案内する（送付手段は LINE・メール等なんでもよい）
            let alert = NSAlert()
            alert.messageText = "診断情報をデスクトップに保存しました"
            alert.informativeText = """
            \(zip.lastPathComponent) を、MultiEQ をくれた人に（メールや LINE などで）送ってください。
            どのような操作をしたときに何が起きたかも、一緒に書いてもらえると原因を調べやすくなります。

            中身はログ・設定・環境情報（OS、機種、オーディオデバイス名）です。送る前に開いて確認できます。
            """
            alert.addButton(withTitle: "OK")
            NSApplication.bringToFront()
            alert.runModal()
            return
        }
        let subject = "MultiEQ 不具合報告（\(appVersion)）"
        let body = """
        どのような操作をしたときに、何が起きたかを書いてください:


        ----
        MultiEQ \(appVersion) / \(systemSummary)
        診断情報: \(zip.lastPathComponent)（添付）
        """
        if let service = NSSharingService(named: .composeEmail), service.canPerform(withItems: [body, zip]) {
            service.recipients = [email]
            service.subject = subject
            service.perform(withItems: [body, zip])
        } else {
            // 既定のメールアプリが共有に対応していない場合: mailto で開く（添付は手動）
            var components = URLComponents()
            components.scheme = "mailto"
            components.path = email
            components.queryItems = [
                URLQueryItem(name: "subject", value: subject),
                URLQueryItem(name: "body", value: body + "\n（デスクトップの \(zip.lastPathComponent) を添付してください）"),
            ]
            if let url = components.url { NSWorkspace.shared.open(url) }
        }
    }

    /// ログフォルダを Finder で開く
    static func revealLogs() {
        FileLogger.shared.flush()
        let dir = FileLogger.shared.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([FileLogger.shared.currentFile])
    }
}
