import CoreAudio
import Foundation

/// デバイスの追加・削除と、既定の出力デバイスの変更を監視する。
///
/// USB DAC や Bluetooth スピーカーが抜き差しされたときに、出力の再接続や
/// GUI のデバイス一覧の更新を行うために使う。ハンドラは指定したキューで呼ばれる。
/// 抜き差しでは通知が短時間に何度も来るので、`debounce` 秒だけまとめてから 1 回呼ぶ。
public final class AudioDeviceWatcher: @unchecked Sendable {
    private let queue: DispatchQueue
    private let handler: @Sendable () -> Void
    private let debounce: Double
    private var listener: AudioObjectPropertyListenerBlock?
    private var pending: DispatchWorkItem?
    private let selectors: [AudioObjectPropertySelector] = [
        kAudioHardwarePropertyDevices,
        kAudioHardwarePropertyDefaultOutputDevice,
    ]

    public init(queue: DispatchQueue = .main, debounce: Double = 0.5, handler: @escaping @Sendable () -> Void) {
        self.queue = queue
        self.debounce = debounce
        self.handler = handler
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.schedule() }
        listener = block
        for selector in selectors {
            var addr = AudioObject.address(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, block)
        }
    }

    deinit {
        guard let listener else { return }
        for selector in selectors {
            var addr = AudioObject.address(selector)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, listener)
        }
    }

    /// queue 上で呼ばれる（リスナーブロックの実行キューとして queue を渡しているため）
    private func schedule() {
        pending?.cancel()
        let item = DispatchWorkItem { [handler] in handler() }
        pending = item
        queue.asyncAfter(deadline: .now() + debounce, execute: item)
    }
}
