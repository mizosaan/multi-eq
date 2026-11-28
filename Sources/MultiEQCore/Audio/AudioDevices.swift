import CoreAudio
import Foundation

/// オーディオデバイスの情報。
public struct AudioDeviceInfo: Sendable, Equatable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let inputChannels: Int
    public let outputChannels: Int
    public let nominalSampleRate: Double
    /// 仮想デバイス（BlackHole 等）・集約デバイスなど、物理的な接続方式を持たないものか
    public let transportType: UInt32

    public var isAggregate: Bool { transportType == kAudioDeviceTransportTypeAggregate }
    public var isVirtual: Bool { transportType == kAudioDeviceTransportTypeVirtual }
}

/// システムのオーディオデバイスの列挙と検索。
public enum AudioDevices {
    /// 全デバイスを列挙する。
    public static func all() throws -> [AudioDeviceInfo] {
        let ids = try AudioObject.getArray(
            AudioObjectID(kAudioObjectSystemObject),
            AudioObject.address(kAudioHardwarePropertyDevices),
            of: AudioDeviceID.self
        )
        // 取得中にデバイスが抜かれることがあるので、情報を読めなかったものは黙って除外する
        return ids.compactMap { try? info(for: $0) }
    }

    public static func info(for id: AudioDeviceID) throws -> AudioDeviceInfo {
        AudioDeviceInfo(
            id: id,
            uid: try AudioObject.getString(id, AudioObject.address(kAudioDevicePropertyDeviceUID)),
            name: try AudioObject.getString(id, AudioObject.address(kAudioObjectPropertyName)),
            inputChannels: channelCount(id, scope: kAudioObjectPropertyScopeInput),
            outputChannels: channelCount(id, scope: kAudioObjectPropertyScopeOutput),
            nominalSampleRate: (try? AudioObject.get(
                id, AudioObject.address(kAudioDevicePropertyNominalSampleRate), default: Float64(0))) ?? 0,
            transportType: (try? AudioObject.get(
                id, AudioObject.address(kAudioDevicePropertyTransportType), default: UInt32(0))) ?? 0
        )
    }

    /// 指定スコープのチャンネル数。ストリーム構成（AudioBufferList）の各バッファのチャンネル数を合計する。
    static func channelCount(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObject.address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// 既定の出力デバイス
    public static func defaultOutputDevice() throws -> AudioDeviceID {
        try AudioObject.get(AudioObjectID(kAudioObjectSystemObject),
                            AudioObject.address(kAudioHardwarePropertyDefaultOutputDevice),
                            default: AudioDeviceID(kAudioObjectUnknown))
    }

    public enum Direction: Sendable { case input, output }

    /// UID または名前でデバイスを探す。
    ///
    /// 検索順: UID 完全一致 → 名前完全一致 → 名前の大文字小文字を無視した部分一致。
    /// 部分一致で複数候補がある場合は曖昧として nil ではなくエラーにする（意図しない出力先へ鳴るのを防ぐ）。
    public static func find(_ query: String, direction: Direction, in devices: [AudioDeviceInfo]) throws -> AudioDeviceInfo {
        let candidates = devices.filter {
            direction == .input ? $0.inputChannels > 0 : $0.outputChannels > 0
        }
        if let d = candidates.first(where: { $0.uid == query }) { return d }
        if let d = candidates.first(where: { $0.name == query }) { return d }
        let partial = candidates.filter { $0.name.range(of: query, options: .caseInsensitive) != nil }
        switch partial.count {
        case 1: return partial[0]
        case 0:
            throw DeviceLookupError.notFound(query: query, available: candidates.map(\.name))
        default:
            throw DeviceLookupError.ambiguous(query: query, matches: partial.map(\.name))
        }
    }

    public static func find(_ query: String, direction: Direction) throws -> AudioDeviceInfo {
        try find(query, direction: direction, in: all())
    }
}

public enum DeviceLookupError: Error, CustomStringConvertible, Equatable {
    case notFound(query: String, available: [String])
    case ambiguous(query: String, matches: [String])

    public var description: String {
        switch self {
        case let .notFound(q, available):
            return "デバイス \"\(q)\" が見つかりません。候補: \(available.joined(separator: " / "))"
        case let .ambiguous(q, matches):
            return "デバイス \"\(q)\" に複数が一致します（\(matches.joined(separator: " / "))）。UID か正確な名前で指定してください"
        }
    }
}
