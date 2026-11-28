import MultiEQCore
import SwiftUI

/// メニューバーから開く簡易パネル。オン／オフ、入力源、出力ごとのオン／オフ・音量・ミュートを操作する。
struct MenuPanelView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("MultiEQ").font(.headline)
                Spacer()
                Toggle("", isOn: Binding(get: { model.isRunning }, set: { model.setRunning($0) }))
                    .toggleStyle(.switch)
                    .labelsHidden()
            }

            SourcePicker()

            LevelMeter(level: model.status?.inputPeak ?? 0)
                .frame(height: 6)

            if let error = model.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            if model.config.outputs.isEmpty {
                Text("出力がありません。詳細設定で追加してください").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.config.outputs.indices, id: \.self) { index in
                OutputQuickRow(output: $model.config.outputs[index],
                               status: model.status?.outputs.first { $0.name == model.config.outputs[index].displayName })
            }

            Divider()

            HStack {
                Button("詳細設定…") {
                    AppDelegate.shared?.showEditor()
                }
                Spacer()
                Button("問題を報告…") { Diagnostics.sendReport(model: model) }
                    .help("ログと環境情報をまとめて開発者に送ります")
                Button("終了") {
                    model.stop()
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear { model.refreshDevices() }
    }
}

/// 入力源の選択（システム全体 / 入力デバイス）
struct SourcePicker: View {
    @Environment(AppModel.self) private var model

    /// Picker の選択値。"systemTap" かデバイス名
    private var selection: Binding<String> {
        Binding(
            get: {
                switch model.config.source {
                case .systemTap: "systemTap"
                case .device(let name): name
                }
            },
            set: { value in
                model.config.source = value == "systemTap" ? .systemTap(SystemTapConfig()) : .device(name: value)
            }
        )
    }

    var body: some View {
        Picker("入力", selection: selection) {
            Text("システム全体の再生音").tag("systemTap")
            if !model.inputCandidates.isEmpty { Divider() }
            ForEach(model.inputCandidates, id: \.uid) { d in
                Text(d.name).tag(d.name)
            }
            // 設定にあるが今は接続されていないデバイスも選択肢に残す（選択が空にならないように）
            if case .device(let name) = model.config.source, !model.inputCandidates.contains(where: { $0.name == name }) {
                Text("\(name)（未接続）").tag(name)
            }
        }
    }
}

/// パネル内の 1 出力ぶんの行
struct OutputQuickRow: View {
    @Binding var output: OutputConfig
    let status: OutputStatus?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle(isOn: $output.enabled) {
                    Text(output.displayName).lineLimit(1)
                }
                Spacer()
                StatusDot(enabled: output.enabled, status: status)
                Button {
                    output.mute.toggle()
                } label: {
                    Image(systemName: output.mute ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                .buttonStyle(.borderless)
                .help(output.mute ? "ミュート解除" : "ミュート")
            }
            HStack {
                Slider(value: $output.gainDB, in: -40...12)
                Text(String(format: "%+.1f dB", output.gainDB))
                    .font(.caption.monospacedDigit())
                    .frame(width: 60, alignment: .trailing)
            }
            .disabled(!output.enabled)
        }
    }
}

/// 出力の状態を示す小さな丸（緑: 再生中、橙: 途切れあり、灰: 停止）
struct StatusDot: View {
    let enabled: Bool
    let status: OutputStatus?

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .help(help)
    }

    private var color: Color {
        guard enabled, let status, status.running else { return .gray.opacity(0.5) }
        return status.underruns > 0 ? .orange : .green
    }

    private var help: String {
        guard let status else { return enabled ? "停止中" : "無効" }
        return String(format: "バッファ %.0f / %.0f ms、途切れ %d 回", status.fillMs, status.targetMs, status.underruns)
    }
}

/// 入力レベルの横棒メーター（-60〜0 dBFS）
struct LevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { geo in
            let db = level > 0 ? 20 * log10(level) : -120
            let ratio = CGFloat((max(-60, min(0, db)) + 60) / 60)
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(db > -3 ? Color.red : db > -12 ? Color.yellow : Color.green)
                    .frame(width: geo.size.width * ratio)
                    .animation(.linear(duration: 0.08), value: ratio)
            }
        }
    }
}
