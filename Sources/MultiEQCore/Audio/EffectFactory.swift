import AVFAudio
import AudioToolbox

/// `EffectConfig` から AVAudioUnit を作り、またはパラメータを反映する。
enum EffectFactory {
    /// 新しくエフェクトを生成し、パラメータを反映して返す。
    static func make(_ config: EffectConfig) throws -> AVAudioUnit {
        let unit: AVAudioUnit
        switch config.kind {
        case .reverb: unit = AVAudioUnitReverb()
        case .delay: unit = AVAudioUnitDelay()
        case .distortion: unit = AVAudioUnitDistortion()
        case .audioUnit:
            guard let type = config.componentType.flatMap(FourCC.code(from:)),
                  let subType = config.componentSubType.flatMap(FourCC.code(from:)),
                  let manufacturer = config.componentManufacturer.flatMap(FourCC.code(from:))
            else { throw EffectError.invalidComponent }
            let desc = AudioComponentDescription(componentType: type, componentSubType: subType,
                                                 componentManufacturer: manufacturer,
                                                 componentFlags: 0, componentFlagsMask: 0)
            // 未インストールの AU を指定すると AVAudioUnitEffect の init が例外で落ちるため、先に存在を確かめる
            var probe = desc
            guard AudioComponentFindNext(nil, &probe) != nil else {
                throw EffectError.componentNotFound(
                    "\(config.componentType ?? "")/\(config.componentSubType ?? "")/\(config.componentManufacturer ?? "")")
            }
            unit = AVAudioUnitEffect(audioComponentDescription: desc)
        }
        apply(config, to: unit)
        return unit
    }

    /// 既存のユニットにパラメータを反映する（種類が一致している前提）。オーディオを止めずに呼べる。
    static func apply(_ config: EffectConfig, to unit: AVAudioUnit) {
        if let effect = unit as? AVAudioUnitEffect { effect.bypass = config.bypass }
        switch unit {
        case let reverb as AVAudioUnitReverb:
            let preset = ReverbPresetName(rawValue: config.preset ?? "mediumHall") ?? .mediumHall
            reverb.loadFactoryPreset(preset.avPreset)
            reverb.wetDryMix = Float(config.wetDryMix ?? 20)
        case let delay as AVAudioUnitDelay:
            delay.delayTime = config.time ?? 0.25
            delay.feedback = Float(config.feedback ?? 30)
            delay.lowPassCutoff = Float(config.lowPassCutoff ?? 15_000)
            delay.wetDryMix = Float(config.wetDryMix ?? 20)
        case let distortion as AVAudioUnitDistortion:
            let preset = DistortionPresetName(rawValue: config.preset ?? "multiBrokenSpeaker") ?? .multiBrokenSpeaker
            distortion.loadFactoryPreset(preset.avPreset)
            distortion.preGain = Float(config.preGain ?? -6)
            distortion.wetDryMix = Float(config.wetDryMix ?? 50)
        default:
            // 汎用 AU: パラメータツリーのアドレス指定で値を入れる
            guard let tree = unit.auAudioUnit.parameterTree else { return }
            for (key, value) in config.parameters ?? [:] {
                guard let address = UInt64(key), let p = tree.parameter(withAddress: address) else { continue }
                p.value = AUValue(value)
            }
        }
    }

    enum EffectError: Error, CustomStringConvertible {
        case invalidComponent
        case componentNotFound(String)

        var description: String {
            switch self {
            case .invalidComponent: "audioUnit の componentType / componentSubType / componentManufacturer が不正です"
            case .componentNotFound(let s): "Audio Unit \(s) が見つかりません（auval -a で一覧を確認できます）"
            }
        }
    }
}

extension EQFilterKind {
    var avType: AVAudioUnitEQFilterType {
        switch self {
        case .parametric: .parametric
        case .lowPass: .lowPass
        case .highPass: .highPass
        case .resonantLowPass: .resonantLowPass
        case .resonantHighPass: .resonantHighPass
        case .bandPass: .bandPass
        case .bandStop: .bandStop
        case .lowShelf: .lowShelf
        case .highShelf: .highShelf
        case .resonantLowShelf: .resonantLowShelf
        case .resonantHighShelf: .resonantHighShelf
        }
    }
}

extension ReverbPresetName {
    var avPreset: AVAudioUnitReverbPreset {
        switch self {
        case .smallRoom: .smallRoom
        case .mediumRoom: .mediumRoom
        case .largeRoom: .largeRoom
        case .mediumHall: .mediumHall
        case .largeHall: .largeHall
        case .plate: .plate
        case .mediumChamber: .mediumChamber
        case .largeChamber: .largeChamber
        case .cathedral: .cathedral
        case .largeRoom2: .largeRoom2
        case .mediumHall2: .mediumHall2
        case .mediumHall3: .mediumHall3
        case .largeHall2: .largeHall2
        }
    }
}

extension DistortionPresetName {
    var avPreset: AVAudioUnitDistortionPreset {
        switch self {
        case .drumsBitBrush: .drumsBitBrush
        case .drumsBufferBeats: .drumsBufferBeats
        case .drumsLoFi: .drumsLoFi
        case .multiBrokenSpeaker: .multiBrokenSpeaker
        case .multiCellphoneConcert: .multiCellphoneConcert
        case .multiDecimated1: .multiDecimated1
        case .multiDecimated2: .multiDecimated2
        case .multiDecimated3: .multiDecimated3
        case .multiDecimated4: .multiDecimated4
        case .multiDistortedFunk: .multiDistortedFunk
        case .multiDistortedCubed: .multiDistortedCubed
        case .multiDistortedSquared: .multiDistortedSquared
        case .multiEcho1: .multiEcho1
        case .multiEcho2: .multiEcho2
        case .multiEchoTight1: .multiEchoTight1
        case .multiEchoTight2: .multiEchoTight2
        case .multiEverythingIsBroken: .multiEverythingIsBroken
        case .speechAlienChatter: .speechAlienChatter
        case .speechCosmicInterference: .speechCosmicInterference
        case .speechGoldenPi: .speechGoldenPi
        case .speechRadioTower: .speechRadioTower
        case .speechWaves: .speechWaves
        }
    }
}
