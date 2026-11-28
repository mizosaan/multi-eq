import CoreAudio
import Foundation

/// Core Audio Process Tap を使って、システムの再生音を「入力デバイス」として見せるためのクラス。
///
/// 仕組み:
/// 1. `CATapDescription` で「自分以外の全プロセスのステレオミックス」を取り込むタップを作る。
///    `muteBehavior = .muted` にすると、取り込んだ元の音はハードウェアへ届かなくなる（= 二重に鳴らない）。
///    自分自身を除外しておかないと、自分が各出力へ流した音を再び取り込んでフィードバックになる。
/// 2. そのタップを入力として持つプライベートな集約デバイス（Aggregate Device）を作る。
///    集約デバイスは通常のオーディオデバイスと同様に扱えるため、AUHAL でそのまま入力として開ける。
///    クロック源には現在の既定出力デバイスをサブデバイスとして入れる（タップ単体ではクロックを持たないため）。
///
/// どちらもプライベート扱いなので他アプリからは見えず、プロセス終了時に OS が片付けるが、
/// 正常終了時は `invalidate()` で明示的に破棄する。
///
/// 初回は「画面収録とシステムオーディオ録音」の許可が求められる（ターミナルから起動した場合はターミナルに対して）。
/// 許可がないとエラーにはならず無音が届くだけなので、取り込みレベルの表示で確認すること。
public final class SystemAudioTap: @unchecked Sendable {
    public private(set) var tapID = AudioObjectID(kAudioObjectUnknown)
    public private(set) var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
    public let tapUUID = UUID()

    public init(config: SystemTapConfig) throws {
        guard #available(macOS 14.2, *) else {
            throw TapError.unsupportedOS
        }
        do {
            try createTap(config: config)
            try createAggregateDevice()
        } catch {
            invalidate()
            throw error
        }
    }

    deinit { invalidate() }

    @available(macOS 14.2, *)
    private func createTap(config: SystemTapConfig) throws {
        let ownProcess = try Self.processObject(for: getpid())
        let description: CATapDescription
        if !config.includeBundleIDs.isEmpty {
            // 特定アプリだけを取り込むモード
            guard #available(macOS 26.0, *) else { throw TapError.bundleFilterRequiresMacOS26 }
            description = CATapDescription(stereoMixdownOfProcesses: [])
            description.bundleIDs = config.includeBundleIDs
            // アプリを終了して再起動しても、bundle ID を覚えておいてタップに戻す
            description.isProcessRestoreEnabled = true
        } else {
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [ownProcess])
            if !config.excludeBundleIDs.isEmpty {
                guard #available(macOS 26.0, *) else { throw TapError.bundleFilterRequiresMacOS26 }
                description.bundleIDs = config.excludeBundleIDs
            }
        }
        description.uuid = tapUUID
        description.name = "multieq system tap"
        description.isPrivate = true
        description.muteBehavior = config.muteOriginal ? .muted : .unmuted

        var id = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &id), "Process Tap の作成")
        tapID = id
    }

    private func createAggregateDevice() throws {
        let outputID = try AudioDevices.defaultOutputDevice()
        let outputUID = try AudioObject.getString(outputID, AudioObject.address(kAudioDevicePropertyDeviceUID))

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "multieq tap",
            kAudioAggregateDeviceUIDKey: "ws.kazu.multieq.tap.\(tapUUID.uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // 集約デバイスの IO 開始と同時にタップも開始させる
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                // タップとクロック源（既定出力）のずれを OS 側で補正させる
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: tapUUID.uuidString,
            ]],
        ]
        var id = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &id), "集約デバイスの作成")
        aggregateDeviceID = id
    }

    /// タップと集約デバイスを破棄する。二重に呼んでも安全。
    public func invalidate() {
        if aggregateDeviceID != kAudioObjectUnknown {
            _ = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) { _ = AudioHardwareDestroyProcessTap(tapID) }
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    /// PID を Core Audio のプロセスオブジェクト ID に変換する。
    static func processObject(for pid: pid_t) throws -> AudioObjectID {
        let id: AudioObjectID = try AudioObject.get(
            AudioObjectID(kAudioObjectSystemObject),
            AudioObject.address(kAudioHardwarePropertyTranslatePIDToProcessObject),
            qualifier: pid,
            default: AudioObjectID(kAudioObjectUnknown)
        )
        guard id != kAudioObjectUnknown else { throw TapError.processNotFound(pid) }
        return id
    }

    public enum TapError: Error, CustomStringConvertible {
        case unsupportedOS
        case bundleFilterRequiresMacOS26
        case processNotFound(pid_t)

        public var description: String {
            switch self {
            case .unsupportedOS: "systemTap には macOS 14.2 以降が必要です"
            case .bundleFilterRequiresMacOS26: "includeBundleIDs / excludeBundleIDs には macOS 26 以降が必要です"
            case .processNotFound(let pid): "PID \(pid) の Core Audio プロセスオブジェクトが見つかりません"
            }
        }
    }
}
