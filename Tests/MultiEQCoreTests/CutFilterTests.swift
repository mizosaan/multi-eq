import Foundation
import Testing
@testable import MultiEQCore

@Suite("CutFilter")
struct CutFilterTests {
    private func output(low: CutFilterConfig? = nil, high: CutFilterConfig? = nil) -> OutputConfig {
        OutputConfig(device: "X", lowCut: low, highCut: high)
    }

    /// 正弦波を処理器に通し、後半（過渡応答が収まった部分）の減衰量を dB で返す
    private func measuredDB(_ processor: CutFilterProcessor, frequency: Double, sampleRate fs: Double = 48_000) -> Double {
        let n = Int(fs * 2)
        var samples = (0..<n).map { Float(0.5 * sin(2 * .pi * frequency * Double($0) / fs)) }
        samples.withUnsafeMutableBufferPointer { buf in
            // 実際のレンダリングと同じく 512 フレームずつ処理する（ブロック間で状態が正しく引き継がれるかも確かめる）
            for start in stride(from: 0, to: n, by: 512) {
                processor.process(buf.baseAddress! + start, frames: min(512, n - start), channel: 0)
            }
        }
        let tail = samples[(n / 2)...]
        let rms = sqrt(tail.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(tail.count))
        return 20 * log10(max(rms, 1e-15) / (0.5 / sqrt(2)))
    }

    @Test("傾きに応じて 2 次セクションの段数が決まる", arguments: [(12, 1), (24, 2), (36, 3), (48, 4)])
    func sections(slope: Int, expected: Int) {
        #expect(CutFilterConfig(frequency: 80, slope: slope).sections == expected)
        #expect(CutFilterConfig(enabled: false, frequency: 80, slope: slope).sections == 0)
        #expect(CutFilterDesign.sections(.init(frequency: 80, slope: slope), kind: .lowCut, sampleRate: 48_000).count == expected)
    }

    @Test("Butterworth の Q（4 次: 0.541 / 1.307）")
    func butterworthQ() {
        let q = CutFilterDesign.butterworthQs(order: 4)
        #expect(abs(q[0] - 0.5412) < 1e-3 && abs(q[1] - 1.3066) < 1e-3)
        #expect(abs(CutFilterDesign.butterworthQs(order: 2)[0] - 0.7071) < 1e-3)
    }

    @Test("どの傾きでもカット周波数で -3 dB、1 オクターブ下で約 -傾き dB、通過域は平坦",
          arguments: CutFilterConfig.slopes)
    func response(slope: Int) {
        let o = output(low: .init(frequency: 80, slope: slope))
        #expect(abs(o.cutResponseDB(at: 80) - -3.01) < 0.05)
        #expect(abs(o.cutResponseDB(at: 40) - -Double(slope)) < 1.0)
        #expect(abs(o.cutResponseDB(at: 1000)) < 0.01)
    }

    @Test("処理器の実測: 48 dB/oct・80 Hz で 40 Hz は約 -48 dB、20 Hz は -90 dB 以下、1 kHz は素通し")
    func processorSteep() {
        let p = CutFilterProcessor()
        p.configure(lowCut: .init(frequency: 80, slope: 48), highCut: nil, sampleRate: 48_000)
        #expect(abs(measuredDB(p, frequency: 40) - -48.2) < 1.0)
        let p20 = CutFilterProcessor()
        p20.configure(lowCut: .init(frequency: 80, slope: 48), highCut: nil, sampleRate: 48_000)
        #expect(measuredDB(p20, frequency: 20) < -90)
        let p1k = CutFilterProcessor()
        p1k.configure(lowCut: .init(frequency: 80, slope: 48), highCut: nil, sampleRate: 48_000)
        #expect(abs(measuredDB(p1k, frequency: 1000)) < 0.05)
    }

    @Test("処理器の実測: ハイカット 8 kHz・24 dB/oct で 16 kHz は約 -24 dB 以下")
    func processorHighCut() {
        let p = CutFilterProcessor()
        p.configure(lowCut: nil, highCut: .init(frequency: 8000, slope: 24), sampleRate: 48_000)
        #expect(measuredDB(p, frequency: 16_000) < -23)
    }

    @Test("無効化すると素通しに戻る")
    func disable() {
        let p = CutFilterProcessor()
        p.configure(lowCut: .init(frequency: 80, slope: 48), highCut: nil, sampleRate: 48_000)
        _ = measuredDB(p, frequency: 40)
        p.configure(lowCut: .init(enabled: false, frequency: 80, slope: 48), highCut: nil, sampleRate: 48_000)
        #expect(abs(measuredDB(p, frequency: 40)) < 0.01)
    }

    @Test("JSON: 省略時は nil、slope 省略時は 24、往復で同じ値に戻る")
    func codable() throws {
        let plain = try JSONDecoder().decode(OutputConfig.self, from: Data(#"{"device":"X"}"#.utf8))
        #expect(plain.lowCut == nil && plain.highCut == nil)
        let withCut = try JSONDecoder().decode(OutputConfig.self,
                                               from: Data(#"{"device":"X","lowCut":{"frequency":80}}"#.utf8))
        #expect(withCut.lowCut == CutFilterConfig(enabled: true, frequency: 80, slope: 24))
        let original = output(low: .init(frequency: 80, slope: 48), high: .init(enabled: false, frequency: 12_000, slope: 12))
        #expect(try JSONDecoder().decode(OutputConfig.self, from: JSONEncoder().encode(original)) == original)
    }

    @Test("不正な傾き・周波数の逆転を検出する")
    func validation() {
        let bad = AppConfig(outputs: [output(low: .init(frequency: 5000, slope: 30), high: .init(frequency: 1000))])
        let errors = bad.validate()
        #expect(errors.contains { $0.contains("slope") })
        #expect(errors.contains { $0.contains("highCut") && $0.contains("低く") })
        #expect(AppConfig(outputs: [output(low: .init(frequency: 80, slope: 48))]).validate().isEmpty)
    }

    @Test("カットの変更は構造キーを変えない（音を止めずに反映できる）")
    func structureKeyStable() {
        #expect(output().structureKey == output(low: .init(frequency: 80, slope: 48)).structureKey)
    }
}
