import MultiEQCore
import SwiftUI

/// エフェクト 1 つぶんの編集 UI。種類ごとに必要なパラメータだけを出す。
struct EffectEditor: View {
    @Binding var effect: EffectConfig
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Toggle("有効", isOn: Binding(get: { !effect.bypass }, set: { effect.bypass = !$0 }))
                Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
            }
            switch effect.kind {
            case .reverb:
                Picker("プリセット", selection: optional(\.preset, default: "mediumHall")) {
                    ForEach(ReverbPresetName.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
                }
                SliderRow(title: "ミックス", value: optional(\.wetDryMix, default: 20), range: 0...100, format: "%.0f %%")
            case .delay:
                SliderRow(title: "時間", value: optional(\.time, default: 0.25), range: 0...2, format: "%.2f s")
                SliderRow(title: "フィードバック", value: optional(\.feedback, default: 30), range: 0...95, format: "%.0f %%")
                SliderRow(title: "ローパス", value: optional(\.lowPassCutoff, default: 15_000), range: 500...20_000,
                          format: "%.0f Hz")
                SliderRow(title: "ミックス", value: optional(\.wetDryMix, default: 20), range: 0...100, format: "%.0f %%")
            case .distortion:
                Picker("プリセット", selection: optional(\.preset, default: "multiBrokenSpeaker")) {
                    ForEach(DistortionPresetName.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
                }
                SliderRow(title: "入力ゲイン", value: optional(\.preGain, default: -6), range: -40...40, format: "%+.0f dB")
                SliderRow(title: "ミックス", value: optional(\.wetDryMix, default: 50), range: 0...100, format: "%.0f %%")
            case .audioUnit:
                Text("\(effect.componentType ?? "?") / \(effect.componentSubType ?? "?") / \(effect.componentManufacturer ?? "?")")
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                Text("パラメータは設定ファイルの parameters（アドレス → 値）で指定します。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private var title: String {
        switch effect.kind {
        case .reverb: "リバーブ"
        case .delay: "ディレイ"
        case .distortion: "ディストーション"
        case .audioUnit: effect.componentSubType == "dcmp" ? "コンプレッサ" : "Audio Unit"
        }
    }

    /// 省略可能なパラメータを、既定値付きの非 optional な Binding として扱う
    private func optional<T>(_ keyPath: WritableKeyPath<EffectConfig, T?>, default value: T) -> Binding<T> {
        Binding(get: { effect[keyPath: keyPath] ?? value }, set: { effect[keyPath: keyPath] = $0 })
    }
}
