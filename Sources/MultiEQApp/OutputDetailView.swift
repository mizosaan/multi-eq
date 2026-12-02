import MultiEQCore
import SwiftUI

/// 出力 1 つぶんの詳細編集（基本設定・EQ・エフェクト）
struct OutputDetailView: View {
    @Environment(AppModel.self) private var model
    @Binding var output: OutputConfig
    let onDelete: () -> Void
    @State private var selectedBand: Int?

    var body: some View {
        Form {
            Section("基本") {
                TextField("名前", text: Binding(get: { output.name ?? "" },
                                               set: { output.name = $0.isEmpty ? nil : $0 }))
                devicePicker
                Toggle("有効", isOn: $output.enabled)
                Toggle("ミュート", isOn: $output.mute)
                SliderRow(title: "ゲイン", value: $output.gainDB, range: -40...12, format: "%+.1f dB")
                SliderRow(title: "遅延", value: $output.delayMs, range: 0...500, step: 1, format: "%.0f ms")
                Picker("チャンネル", selection: $output.channelMode) {
                    Text("ステレオ").tag(ChannelMode.stereo)
                    Text("モノラル").tag(ChannelMode.mono)
                    Text("左右入れ替え").tag(ChannelMode.swap)
                    Text("左のみ").tag(ChannelMode.left)
                    Text("右のみ").tag(ChannelMode.right)
                }
            }

            Section {
                EQCurveView(bands: output.eq, extraDB: { [output] f in output.cutResponseDB(at: f) }, globalGainDB: output.gainDB,
                            selected: $selectedBand)
                    .frame(height: 200)
                ForEach(output.eq.indices, id: \.self) { index in
                    EQBandRow(band: $output.eq[index], index: index, isSelected: selectedBand == index) {
                        output.eq.remove(at: index)
                        selectedBand = nil
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { selectedBand = index }
                }
            } header: {
                HStack {
                    Text("EQ")
                    Spacer()
                    Button("フラットにする") {
                        for i in output.eq.indices { output.eq[i].gainDB = 0 }
                    }
                    .disabled(output.eq.isEmpty)
                    Button {
                        output.eq.append(EQBandConfig(type: .parametric, frequency: 1000, gainDB: 0, q: 1.0))
                        selectedBand = output.eq.count - 1
                    } label: { Label("バンドを追加", systemImage: "plus") }
                    .disabled(output.eq.count >= 32)
                }
            }

            Section {
                CutFilterRow(title: "ローカット", help: "この周波数より下を落とします（例: 80 Hz 以下をカット）",
                             cut: $output.lowCut, defaultFrequency: 80)
                CutFilterRow(title: "ハイカット", help: "この周波数より上を落とします",
                             cut: $output.highCut, defaultFrequency: 16_000)
            } header: {
                Text("ローカット / ハイカット")
            } footer: {
                Text("傾きを大きくするほど急峻に切れます。48 dB/oct なら、カット周波数の 1 オクターブ下（80 Hz なら 40 Hz）で約 -48 dB、2 オクターブ下（20 Hz）で約 -96 dB です。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                ForEach(output.effects.indices, id: \.self) { index in
                    EffectEditor(effect: $output.effects[index]) {
                        output.effects.remove(at: index)
                    }
                }
                if output.effects.isEmpty {
                    Text("エフェクトはありません").foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("エフェクト（上から順に適用）")
                    Spacer()
                    Menu {
                        Button("リバーブ") { output.effects.append(EffectConfig(kind: .reverb, wetDryMix: 20, preset: "mediumRoom")) }
                        Button("ディレイ") { output.effects.append(EffectConfig(kind: .delay, wetDryMix: 20, time: 0.25, feedback: 30)) }
                        Button("ディストーション") { output.effects.append(EffectConfig(kind: .distortion, wetDryMix: 30, preset: "multiBrokenSpeaker")) }
                        Button("コンプレッサ（Apple）") {
                            output.effects.append(EffectConfig(kind: .audioUnit, componentType: "aufx",
                                                               componentSubType: "dcmp", componentManufacturer: "appl"))
                        }
                    } label: { Label("追加", systemImage: "plus") }
                    .fixedSize()
                }
            }

            Section {
                Button("この出力を削除", role: .destructive, action: onDelete)
            }
        }
        .formStyle(.grouped)
    }

    private var devicePicker: some View {
        Picker("出力デバイス", selection: $output.device) {
            ForEach(model.outputCandidates, id: \.uid) { d in
                Text("\(d.name)（\(Int(d.nominalSampleRate)) Hz）").tag(d.uid)
            }
            // 未接続のデバイス（または名前で指定されたデバイス）も選択肢に残す
            if !model.outputCandidates.contains(where: { $0.uid == output.device }) {
                Text("\(model.deviceName(for: output.device) ?? output.device)（未接続）").tag(output.device)
            }
        }
    }
}

/// ラベル・スライダー・数値表示を並べた 1 行
struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    let format: String

    var body: some View {
        LabeledContent(title) {
            HStack {
                // Slider の step を使うと刻みごとに目盛りが描かれて見づらいので、代入時に丸める
                Slider(value: Binding(get: { value },
                                      set: { v in value = step.map { s in (v / s).rounded() * s } ?? v }),
                       in: range)
                Text(String(format: format, value)).monospacedDigit().frame(width: 72, alignment: .trailing)
            }
        }
    }
}

/// EQ バンド 1 つぶんの編集行
struct EQBandRow: View {
    @Binding var band: EQBandConfig
    let index: Int
    let isSelected: Bool
    let onDelete: () -> Void

    /// 周波数は対数スケールで操作したいので、スライダーには log10(f) を渡す
    private var logFrequency: Binding<Double> {
        Binding(get: { log10(band.frequency) }, set: { band.frequency = (pow(10, $0)).rounded() })
    }

    /// Q を直接操作する（bandwidth 指定だった場合も Q に変換して扱う）
    private var q: Binding<Double> {
        Binding(get: { band.q ?? EQMath.q(fromBandwidthOctaves: band.resolvedBandwidth) },
                set: { band.q = ($0 * 100).rounded() / 100; band.bandwidth = nil })
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(EQCurveView.color(for: index)).frame(width: 10, height: 10)
            Picker("", selection: $band.type) {
                Text("ピーキング").tag(EQFilterKind.parametric)
                Text("ローシェルフ").tag(EQFilterKind.lowShelf)
                Text("ハイシェルフ").tag(EQFilterKind.highShelf)
                Text("ハイパス").tag(EQFilterKind.highPass)
                Text("ローパス").tag(EQFilterKind.lowPass)
                Text("バンドパス").tag(EQFilterKind.bandPass)
                Text("ノッチ").tag(EQFilterKind.bandStop)
            }
            .labelsHidden()
            .frame(width: 110)

            VStack(alignment: .leading, spacing: 0) {
                Slider(value: logFrequency, in: log10(20)...log10(20_000))
                Text(formatFrequency(band.frequency)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 0) {
                Slider(value: $band.gainDB, in: -18...18)
                Text(String(format: "%+.1f dB", band.gainDB)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .disabled(!band.type.usesGain)
            VStack(alignment: .leading, spacing: 0) {
                Slider(value: q, in: 0.1...10)
                Text(String(format: "Q %.2f", q.wrappedValue)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .frame(width: 110)

            Toggle("", isOn: Binding(get: { !band.bypass }, set: { band.bypass = !$0 }))
                .labelsHidden()
                .help("このバンドを有効にする")
            Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
        }
        .padding(.vertical, 2)
        .background(isSelected ? Color.accentColor.opacity(0.08) : .clear)
    }

    private func formatFrequency(_ f: Double) -> String {
        f >= 1000 ? String(format: "%.2f kHz", f / 1000) : String(format: "%.0f Hz", f)
    }
}

extension EQFilterKind {
    /// ゲインが意味を持つ種類か（パス系・ノッチはゲインを使わない）
    var usesGain: Bool {
        switch self {
        case .parametric, .lowShelf, .highShelf, .resonantLowShelf, .resonantHighShelf: true
        default: false
        }
    }
}

/// ローカット／ハイカット 1 つぶんの行（オン／オフ・周波数・傾き）
struct CutFilterRow: View {
    let title: String
    let help: String
    @Binding var cut: CutFilterConfig?
    let defaultFrequency: Double

    /// 未設定（nil）のときも、オンにした瞬間に既定値で使い始められるようにする
    private var value: CutFilterConfig {
        cut ?? CutFilterConfig(enabled: false, frequency: defaultFrequency, slope: 24)
    }

    private func update(_ change: (inout CutFilterConfig) -> Void) {
        var v = value
        change(&v)
        cut = v
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { value.enabled }, set: { on in update { $0.enabled = on } })) {
                Text(title)
            }
            .help(help)
            HStack {
                // 周波数は対数スケールで操作する（低域を細かく合わせられるように）
                Slider(value: Binding(get: { log10(value.frequency) },
                                      set: { v in update { $0.frequency = pow(10, v).rounded() } }),
                       in: log10(20)...log10(20_000))
                Text(value.frequency >= 1000 ? String(format: "%.1f kHz", value.frequency / 1000)
                                             : String(format: "%.0f Hz", value.frequency))
                    .monospacedDigit().frame(width: 72, alignment: .trailing)
                Picker("", selection: Binding(get: { value.slope }, set: { s in update { $0.slope = s } })) {
                    ForEach(CutFilterConfig.slopes, id: \.self) { Text("\($0) dB/oct").tag($0) }
                }
                .labelsHidden()
                .frame(width: 110)
            }
            .disabled(!value.enabled)
        }
    }
}
