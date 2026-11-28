import MultiEQCore
import SwiftUI

/// 詳細設定ウィンドウ。サイドバーで「全般」「仮想デバイス」と各出力を選び、右側で編集する。
struct EditorView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: SidebarItem? = .general

    enum SidebarItem: Hashable {
        case general
        case driver
        case output(Int)
    }

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $selection) {
                Section {
                    Label("全般", systemImage: "gearshape").tag(SidebarItem.general)
                    Label("仮想デバイス", systemImage: "point.3.connected.trianglepath.dotted").tag(SidebarItem.driver)
                }
                Section("出力") {
                    ForEach(model.config.outputs.indices, id: \.self) { index in
                        let output = model.config.outputs[index]
                        HStack {
                            Label(output.displayName, systemImage: "hifispeaker")
                                .foregroundStyle(output.enabled ? .primary : .secondary)
                            Spacer()
                            StatusDot(enabled: output.enabled,
                                      status: model.status?.outputs.first { $0.name == output.displayName })
                        }
                        .tag(SidebarItem.output(index))
                        .contextMenu {
                            Button("削除", role: .destructive) { remove(index) }
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
            .safeAreaInset(edge: .bottom) { addOutputMenu.padding(10) }
        } detail: {
            VStack(spacing: 0) {
                if let error = model.errorMessage {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(.red.opacity(0.85))
                }
                detail
            }
        }
        .toolbar {
            ToolbarItem {
                Button {
                    model.setRunning(!model.isRunning)
                } label: {
                    Label(model.isRunning ? "再生中" : "停止中",
                          systemImage: model.isRunning ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(model.isRunning ? .green : .secondary)
                }
                .help(model.isRunning ? "クリックで停止" : "クリックで開始")
            }
        }
        .onAppear { model.refreshDevices() }
    }

    @ViewBuilder
    private var detail: some View {
        @Bindable var model = model
        switch selection {
        case .general, .none:
            GeneralSettingsView()
        case .driver:
            DriverSettingsView()
        case .output(let index) where model.config.outputs.indices.contains(index):
            OutputDetailView(output: $model.config.outputs[index], onDelete: { remove(index) })
                .id(index)  // 出力を切り替えたときに内部状態（選択中のバンドなど）を作り直す
        case .output:
            ContentUnavailableView("出力を選択してください", systemImage: "hifispeaker")
        }
    }

    /// 未使用の出力デバイスから出力を追加するメニュー
    private var addOutputMenu: some View {
        let used = Set(model.config.outputs.map(\.device))
        let candidates = model.outputCandidates.filter { !used.contains($0.uid) && !used.contains($0.name) }
        return Menu {
            if candidates.isEmpty { Text("追加できるデバイスがありません") }
            ForEach(candidates, id: \.uid) { d in
                Button(d.name) {
                    model.addOutput(device: d)
                    selection = .output(model.config.outputs.count - 1)
                }
            }
        } label: {
            Label("出力を追加", systemImage: "plus")
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func remove(_ index: Int) {
        selection = .general
        model.removeOutput(at: index)
    }
}

/// 全般設定: 入力源、基本遅延、起動時の動作、ログ
struct GeneralSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("入力") {
                SourcePicker()
                if case .systemTap(let tap) = model.config.source {
                    Toggle("元の出力をミュートする", isOn: Binding(
                        get: { tap.muteOriginal },
                        set: { var t = tap; t.muteOriginal = $0; model.config.source = .systemTap(t) }))
                    Text("システム全体の再生音を取り込みます。初回は「画面収録とシステムオーディオ録音」の許可が必要です。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("アプリやシステムの出力先を、この入力デバイスに設定してください。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                LabeledContent("入力レベル") {
                    LevelMeter(level: model.status?.inputPeak ?? 0).frame(width: 220, height: 6)
                }
            }
            Section("遅延") {
                LabeledContent("基本遅延") {
                    HStack {
                        // step を付けると目盛りが 38 本並んで見づらいので、値を 5 ms 単位に丸めて代入する
                        Slider(value: Binding(get: { model.config.latencyMs },
                                              set: { model.config.latencyMs = ($0 / 5).rounded() * 5 }),
                               in: 10...200)
                        Text("\(Int(model.config.latencyMs)) ms").monospacedDigit().frame(width: 60, alignment: .trailing)
                    }
                }
                Text("小さくすると遅延は減りますが、途切れやすくなります。Bluetooth を含む場合は 60 ms 以上を推奨します。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("起動") {
                Toggle("アプリの起動時に再生を開始する", isOn: $model.startOnLaunch)
                Toggle("ログイン時にアプリを起動する", isOn: Binding(
                    get: { model.launchAtLogin }, set: { model.launchAtLogin = $0 }))
                LabeledContent("設定ファイル") {
                    Button(model.configURL.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")) {
                        NSWorkspace.shared.activateFileViewerSelecting([model.configURL])
                    }
                    .buttonStyle(.link)
                }
            }
            Section {
                LabeledContent("ログファイル") {
                    Button("~/Library/Logs/MultiEQ を開く") { Diagnostics.revealLogs() }
                        .buttonStyle(.link)
                }
                LabeledContent("問題が起きたとき") {
                    Button("問題を報告…") { Diagnostics.sendReport(model: model) }
                }
                Text(reportNote).font(.caption).foregroundStyle(.secondary)
            } header: {
                Text("トラブルシューティング")
            }
            Section("ログ") {
                ScrollView {
                    Text(model.log.lines.suffix(80).joined(separator: "\n"))
                        .font(.caption.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(height: 140)
            }
        }
        .formStyle(.grouped)
    }
}

private extension GeneralSettingsView {
    var reportNote: String {
        let destination = Diagnostics.supportEmail.map { "\($0) 宛てのメールの作成画面を開きます" }
            ?? "Finder で示します（そのファイルを MultiEQ をくれた人に送ってください）"
        return "エラーは自動でログファイルに記録されます。「問題を報告…」を押すと、ログ・設定・環境情報（OS、機種、"
            + "オーディオデバイス名）を 1 つの zip にまとめてデスクトップに保存し、\(destination)。"
            + "送る前に zip の中身を確認できます。アプリが自動で送信することはありません。"
    }
}

/// 仮想デバイス（自前ドライバ）の導入・削除と個数の選択
struct DriverSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var driver = model.driver
        Form {
            Section {
                Text("""
                仮想オーディオデバイス「MultiEQ Virtual 1…N」を追加します。Spotify などの出力先をこのデバイスにして、\
                MultiEQ の入力に同じデバイスを選ぶと、アプリごとに音を分けて取り込めます。\
                システム全体の再生音を取り込むだけであれば、仮想デバイスは要りません。
                """)
                .font(.callout).foregroundStyle(.secondary)
            }
            Section("状態") {
                LabeledContent("インストール") {
                    Text(driver.installedCount.map { "済み（\($0) 個）" } ?? "未インストール")
                }
                LabeledContent("認識されているデバイス") {
                    Text(driver.activeDevices.isEmpty ? "なし" : driver.activeDevices.map(\.name).joined(separator: "、"))
                        .multilineTextAlignment(.trailing)
                }
            }
            Section("インストール") {
                Stepper(value: $driver.requestedCount, in: DriverManager.countRange) {
                    LabeledContent("作成するデバイスの数", value: "\(driver.requestedCount) 個")
                }
                HStack {
                    Button(driver.isInstalled ? "この数でインストールし直す" : "インストール") {
                        Task { await driver.install() }
                    }
                    .disabled(driver.isBusy || !driver.canInstall)
                    if driver.isInstalled {
                        Button("アンインストール", role: .destructive) {
                            Task { await driver.uninstall() }
                        }
                        .disabled(driver.isBusy || !driver.canInstall)
                    }
                    if driver.isBusy { ProgressView().controlSize(.small) }
                }
                Text("管理者パスワードを求められます。インストール時に Core Audio を再起動するため、再生中の音が一瞬途切れます。")
                    .font(.caption).foregroundStyle(.secondary)
                if !driver.canInstall {
                    Text("このビルドにはドライバが同梱されていません。scripts/build-app.sh で作った MultiEQ.app から実行してください。")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let result = driver.lastResult {
                    Text(result).font(.callout)
                }
            }
        }
        .formStyle(.grouped)
    }
}
