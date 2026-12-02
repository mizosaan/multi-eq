import MultiEQCore
import SwiftUI

/// EQ の周波数特性カーブ。横軸は 20 Hz〜20 kHz の対数、縦軸は ±18 dB。
///
/// 合成カーブ（太線）に加えて、選択中のバンドの単体カーブを色付きで重ねる。
/// バンドの点をドラッグすると周波数（横）とゲイン（縦）を同時に変えられる…ようにしたいが、
/// まずは表示に徹し、編集は下の行のスライダーで行う（ドラッグ編集は今後の課題）。
struct EQCurveView: View {
    let bands: [EQBandConfig]
    /// 点を打たずに合成カーブにだけ加える応答（ローカット・ハイカット）。周波数 → dB
    var extraDB: (Double) -> Double = { _ in 0 }
    let globalGainDB: Double
    @Binding var selected: Int?

    private static let minF = 20.0, maxF = 20_000.0, rangeDB = 18.0
    private static let palette: [Color] = [.orange, .green, .blue, .pink, .purple, .teal, .yellow, .red]

    static func color(for index: Int) -> Color { palette[index % palette.count] }

    var body: some View {
        Canvas { context, size in
            drawGrid(context, size)
            let freqs = EQResponse.logFrequencies(count: Int(size.width / 2))

            if let selected, bands.indices.contains(selected) {
                let path = curve(freqs, size) { EQResponse.magnitudeDB(of: bands[selected], at: $0) }
                context.stroke(path, with: .color(Self.color(for: selected).opacity(0.8)), lineWidth: 1.5)
            }
            let total = curve(freqs, size) {
                EQResponse.totalDB(bands: bands, globalGainDB: globalGainDB, at: $0) + extraDB($0)
            }
            context.stroke(total, with: .color(.primary), lineWidth: 2)

            // 各バンドの中心周波数に点を打つ（ゲインを持つ種類はゲインの位置、それ以外は 0 dB 上）
            for (i, band) in bands.enumerated() where !band.bypass {
                let p = CGPoint(x: x(band.frequency, size.width),
                                y: y(band.type.usesGain ? band.gainDB : 0, size.height))
                let r: CGFloat = i == selected ? 6 : 4
                context.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)),
                             with: .color(Self.color(for: i)))
            }
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel("EQ の周波数特性")
    }

    private func drawGrid(_ context: GraphicsContext, _ size: CGSize) {
        var grid = Path()
        for f in [50.0, 100, 200, 500, 1000, 2000, 5000, 10_000] {
            grid.move(to: CGPoint(x: x(f, size.width), y: 0))
            grid.addLine(to: CGPoint(x: x(f, size.width), y: size.height))
        }
        for db in stride(from: -12.0, through: 12, by: 6) {
            grid.move(to: CGPoint(x: 0, y: y(db, size.height)))
            grid.addLine(to: CGPoint(x: size.width, y: y(db, size.height)))
        }
        context.stroke(grid, with: .color(.secondary.opacity(0.2)), lineWidth: 0.5)

        var zero = Path()
        zero.move(to: CGPoint(x: 0, y: y(0, size.height)))
        zero.addLine(to: CGPoint(x: size.width, y: y(0, size.height)))
        context.stroke(zero, with: .color(.secondary.opacity(0.5)), lineWidth: 0.8)

        for (f, label) in [(100.0, "100"), (1000, "1k"), (10_000, "10k")] {
            context.draw(Text(label).font(.caption2).foregroundStyle(.secondary),
                         at: CGPoint(x: x(f, size.width) + 2, y: size.height - 8), anchor: .leading)
        }
        for db in [-12.0, 12] {
            context.draw(Text(String(format: "%+.0f", db)).font(.caption2).foregroundStyle(.secondary),
                         at: CGPoint(x: 4, y: y(db, size.height)), anchor: .leading)
        }
    }

    private func curve(_ freqs: [Double], _ size: CGSize, _ db: (Double) -> Double) -> Path {
        var path = Path()
        for (i, f) in freqs.enumerated() {
            let p = CGPoint(x: x(f, size.width), y: y(db(f), size.height))
            i == 0 ? path.move(to: p) : path.addLine(to: p)
        }
        return path
    }

    private func x(_ f: Double, _ width: CGFloat) -> CGFloat {
        CGFloat(log(f / Self.minF) / log(Self.maxF / Self.minF)) * width
    }

    private func y(_ db: Double, _ height: CGFloat) -> CGFloat {
        let clamped = max(-Self.rangeDB, min(Self.rangeDB, db))
        return CGFloat((Self.rangeDB - clamped) / (2 * Self.rangeDB)) * height
    }
}
