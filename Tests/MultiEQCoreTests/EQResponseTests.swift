import Foundation
import Testing
@testable import MultiEQCore

@Suite("EQResponse")
struct EQResponseTests {
    @Test("ピーキングは中心周波数で指定ゲインになり、遠く離れると 0 dB に近づく", arguments: [6.0, -9.0])
    func peaking(gain: Double) {
        let band = EQBandConfig(type: .parametric, frequency: 1000, gainDB: gain, q: 1.4)
        #expect(abs(EQResponse.magnitudeDB(of: band, at: 1000) - gain) < 0.01)
        #expect(abs(EQResponse.magnitudeDB(of: band, at: 20)) < 0.1)
        #expect(abs(EQResponse.magnitudeDB(of: band, at: 20_000)) < 0.3)
    }

    @Test("ローシェルフは低域で指定ゲイン、高域で 0 dB")
    func lowShelf() {
        let band = EQBandConfig(type: .lowShelf, frequency: 200, gainDB: 6, q: 0.7)
        #expect(abs(EQResponse.magnitudeDB(of: band, at: 20) - 6) < 0.2)
        #expect(abs(EQResponse.magnitudeDB(of: band, at: 10_000)) < 0.05)
    }

    @Test("ハイシェルフは高域で指定ゲイン、低域で 0 dB")
    func highShelf() {
        let band = EQBandConfig(type: .highShelf, frequency: 4000, gainDB: -4, q: 0.7)
        #expect(abs(EQResponse.magnitudeDB(of: band, at: 20_000) - -4) < 0.3)
        #expect(abs(EQResponse.magnitudeDB(of: band, at: 50)) < 0.05)
    }

    @Test("ハイパスはカットオフで約 -3 dB、十分低い周波数で大きく減衰する")
    func highPass() {
        let band = EQBandConfig(type: .highPass, frequency: 100)
        #expect(abs(EQResponse.magnitudeDB(of: band, at: 100) - -3.01) < 0.1)
        #expect(EQResponse.magnitudeDB(of: band, at: 10) < -35)  // 2 次なので 1 デケードで約 -40 dB
        #expect(abs(EQResponse.magnitudeDB(of: band, at: 5000)) < 0.05)
    }

    @Test("bypass のバンドとナイキスト以上のバンドは 0 dB")
    func ignored() {
        #expect(EQResponse.magnitudeDB(of: EQBandConfig(frequency: 1000, gainDB: 6, bypass: true), at: 1000) == 0)
        #expect(EQResponse.magnitudeDB(of: EQBandConfig(frequency: 30_000, gainDB: 6), at: 1000) == 0)
    }

    @Test("合成応答は各バンドと全体ゲインの和")
    func total() {
        let bands = [EQBandConfig(frequency: 100, gainDB: 3, q: 1), EQBandConfig(frequency: 5000, gainDB: -2, q: 1)]
        let f = 800.0
        let expected = -1.5 + bands.map { EQResponse.magnitudeDB(of: $0, at: f) }.reduce(0, +)
        #expect(abs(EQResponse.totalDB(bands: bands, globalGainDB: -1.5, at: f) - expected) < 1e-12)
    }

    @Test("対数周波数列は両端を含み単調増加")
    func logFrequencies() {
        let f = EQResponse.logFrequencies(count: 5)
        #expect(f.count == 5)
        #expect(abs(f.first! - 20) < 1e-9 && abs(f.last! - 20_000) < 1e-6)
        #expect(zip(f, f.dropFirst()).allSatisfy { $0 < $1 })
    }
}

@Suite("AppConfig.template")
struct TemplateTests {
    @Test("仮想・集約デバイスを除き、既定の出力だけを有効にして先頭に置く")
    func template() {
        let devices = [
            AudioDeviceInfo(id: 1, uid: "usb", name: "USB", inputChannels: 0, outputChannels: 2,
                            nominalSampleRate: 48_000, transportType: 0),
            AudioDeviceInfo(id: 2, uid: "builtin", name: "Speakers", inputChannels: 0, outputChannels: 2,
                            nominalSampleRate: 48_000, transportType: 0),
            AudioDeviceInfo(id: 3, uid: "bh", name: "BlackHole", inputChannels: 2, outputChannels: 2,
                            nominalSampleRate: 48_000, transportType: 0x7669_7274),  // 'virt'
        ]
        let c = AppConfig.template(devices: devices, defaultOutputID: 2)
        #expect(c.outputs.map(\.device) == ["builtin", "usb"])
        #expect(c.outputs.map(\.enabled) == [true, false])
        #expect(c.validate().isEmpty)
    }
}
