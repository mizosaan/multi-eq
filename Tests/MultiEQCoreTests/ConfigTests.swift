import Foundation
import Testing
@testable import MultiEQCore

@Suite("AppConfig")
struct ConfigTests {
    private func decode(_ json: String) throws -> AppConfig {
        try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
    }

    @Test("最小構成では既定値が入る")
    func defaults() throws {
        let c = try decode(#"{"outputs": [{"device": "Speakers"}]}"#)
        #expect(c.source == .systemTap(SystemTapConfig()))
        #expect(c.channels == 2)
        #expect(c.latencyMs == 40)
        let o = try #require(c.outputs.first)
        #expect(o.enabled && !o.mute && o.gainDB == 0 && o.delayMs == 0 && o.channelMode == .stereo)
        #expect(c.validate().isEmpty)
    }

    @Test("device ソースと EQ・エフェクトを読み込める")
    func fullConfig() throws {
        let c = try decode("""
        {
          "source": {"type": "device", "device": "BlackHole 2ch"},
          "outputs": [{
            "device": "Speakers", "gainDB": -3, "delayMs": 12, "channelMode": "mono",
            "eq": [{"type": "lowShelf", "frequency": 100, "gainDB": 4, "q": 0.7},
                   {"frequency": 3000, "gainDB": -2, "bandwidth": 1.0}],
            "effects": [{"type": "reverb", "preset": "largeHall", "wetDryMix": 15},
                        {"type": "delay", "time": 0.3}]
          }]
        }
        """)
        #expect(c.source == .device(name: "BlackHole 2ch"))
        let o = c.outputs[0]
        #expect(o.channelMode == .mono)
        #expect(o.eq[1].type == .parametric)
        #expect(o.eq[1].resolvedBandwidth == 1.0)
        #expect(abs(o.eq[0].resolvedBandwidth - EQMath.bandwidthOctaves(fromQ: 0.7)) < 1e-12)
        #expect(o.effects.map(\.kind) == [.reverb, .delay])
        #expect(c.validate().isEmpty)
    }

    @Test("不明な source.type はデコードエラー")
    func unknownSource() {
        #expect(throws: DecodingError.self) {
            try decode(#"{"source": {"type": "magic"}, "outputs": []}"#)
        }
    }

    @Test("範囲外の値・重複デバイス・不明なプリセットを検出する")
    func validation() throws {
        let c = try decode("""
        {"latencyMs": 1, "outputs": [
          {"device": "A", "gainDB": 50, "eq": [{"frequency": 5}]},
          {"device": "a", "effects": [{"type": "reverb", "preset": "nope"},
                                      {"type": "audioUnit", "componentType": "aufx"}]}
        ]}
        """)
        let errors = c.validate()
        #expect(errors.contains { $0.contains("latencyMs") })
        #expect(errors.contains { $0.contains("gainDB") })
        #expect(errors.contains { $0.contains("frequency") })
        #expect(errors.contains { $0.contains("複数の outputs") })
        #expect(errors.contains { $0.contains("preset") })
        #expect(errors.contains { $0.contains("componentSubType") })
    }

    @Test("出力が空ならエラー")
    func emptyOutputs() throws {
        #expect(!(try decode("{}")).validate().isEmpty)
    }

    @Test("エンコード → デコードで同じ値に戻る")
    func roundTrip() throws {
        let original = AppConfig(
            source: .systemTap(SystemTapConfig(includeBundleIDs: ["com.spotify.client"])),
            outputs: [OutputConfig(device: "X", delayMs: 5, channelMode: .swap,
                                   eq: [EQBandConfig(type: .highShelf, frequency: 8000, gainDB: 2, q: 0.7)],
                                   effects: [EffectConfig(kind: .delay, time: 0.2)])]
        )
        let decoded = try JSONDecoder().decode(AppConfig.self, from: original.encodedJSON())
        #expect(decoded == original)
    }

    @Test("構造キーはパラメータ変更では変わらず、エフェクト構成の変更で変わる")
    func structureKey() {
        let base = OutputConfig(device: "X", eq: [EQBandConfig(frequency: 100)], effects: [EffectConfig(kind: .reverb)])
        var tweaked = base
        tweaked.gainDB = -5
        tweaked.eq[0].gainDB = 3
        #expect(tweaked.structureKey == base.structureKey)
        var restructured = base
        restructured.effects.append(EffectConfig(kind: .delay))
        #expect(restructured.structureKey != base.structureKey)
    }

    @Test("4 文字コードの相互変換")
    func fourCC() {
        #expect(FourCC.code(from: "aufx") == 0x6175_6678)
        #expect(FourCC.string(from: 0x6175_6678) == "aufx")
        #expect(FourCC.code(from: "toolong") == nil)
    }
}

@Suite("AudioDevices.find")
struct DeviceLookupTests {
    private let devices = [
        AudioDeviceInfo(id: 1, uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers",
                        inputChannels: 0, outputChannels: 2, nominalSampleRate: 48_000, transportType: 0),
        AudioDeviceInfo(id: 2, uid: "usb-1", name: "USB Speakers",
                        inputChannels: 0, outputChannels: 2, nominalSampleRate: 44_100, transportType: 0),
        AudioDeviceInfo(id: 3, uid: "mic", name: "MacBook Pro Microphone",
                        inputChannels: 1, outputChannels: 0, nominalSampleRate: 48_000, transportType: 0),
    ]

    @Test("UID・名前・部分一致の順で探す")
    func lookupOrder() throws {
        #expect(try AudioDevices.find("usb-1", direction: .output, in: devices).id == 2)
        #expect(try AudioDevices.find("USB Speakers", direction: .output, in: devices).id == 2)
        #expect(try AudioDevices.find("macbook", direction: .output, in: devices).id == 1)
    }

    @Test("方向が違うデバイスは候補にしない")
    func directionFilter() throws {
        #expect(try AudioDevices.find("macbook", direction: .input, in: devices).id == 3)
    }

    @Test("部分一致が複数なら曖昧としてエラー")
    func ambiguous() {
        #expect(throws: DeviceLookupError.self) {
            try AudioDevices.find("speakers", direction: .output, in: devices)
        }
    }
}
