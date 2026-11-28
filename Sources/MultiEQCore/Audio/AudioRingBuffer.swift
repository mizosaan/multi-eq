import AudioToolbox
import Synchronization

/// 単一プロデューサ・単一コンシューマ（SPSC）のロックフリー・オーディオ用リングバッファ。
///
/// - 書き込み側: 入力キャプチャのリアルタイムスレッド（1 本）
/// - 読み出し側: 各出力エンジンのレンダリングスレッド（1 本）
///
/// リアルタイムスレッドではロック・メモリ確保・Objective-C メッセージ送信を避ける必要があるため、
/// 読み書き位置は単調増加するカウンタ（Atomic<Int>）で管理し、実バッファ上の位置は剰余で求める。
/// カウンタは書き込み側だけが `writeCount` を、読み出し側だけが `readCount` を更新するので、
/// CAS は不要で acquire / release の順序付けだけで整合性が保たれる。
///
/// データはチャンネルごとに分かれた（non-interleaved）Float32 で保持する。
public final class AudioRingBuffer: @unchecked Sendable {
    /// 保持するチャンネル数
    public let channels: Int
    /// 保持できる最大フレーム数
    public let capacity: Int

    /// チャンネルごとの実バッファ。init で確保し deinit で解放する（途中で再確保しない）。
    private let storage: [UnsafeMutablePointer<Float>]
    /// これまでに書き込んだ総フレーム数（書き込み側のみが更新）
    private let writeCount = Atomic<Int>(0)
    /// これまでに読み出した（または読み飛ばした）総フレーム数（読み出し側のみが更新）
    private let readCount = Atomic<Int>(0)
    /// 容量不足で捨てたフレーム数の累計（診断用）
    private let overflowCount = Atomic<Int>(0)

    public init(channels: Int, capacity: Int) {
        precondition(channels > 0, "channels は 1 以上が必要")
        precondition(capacity > 0, "capacity は 1 以上が必要")
        self.channels = channels
        self.capacity = capacity
        self.storage = (0..<channels).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
            p.initialize(repeating: 0, count: capacity)
            return p
        }
    }

    deinit {
        for p in storage { p.deallocate() }
    }

    /// 読み出し可能なフレーム数。どちらのスレッドから呼んでもよい（瞬間値）。
    public var availableFrames: Int {
        // 読み出し位置を先に読むことで、書き込み側がその後進んでも負にならない
        let r = readCount.load(ordering: .acquiring)
        let w = writeCount.load(ordering: .acquiring)
        return max(0, w - r)
    }

    /// 容量不足で破棄されたフレーム数の累計
    public var overflowedFrames: Int { overflowCount.load(ordering: .relaxed) }

    // MARK: - 書き込み（プロデューサ専用）

    /// AudioBufferList（non-interleaved Float32）から書き込む。リアルタイムスレッドから呼べる。
    ///
    /// 入力のチャンネル数がリングより少ない場合（モノラル入力 → ステレオ等）は、
    /// 足りないチャンネルに最後のチャンネルを複製して埋める。多い場合は余りを無視する。
    /// - Returns: 実際に書き込めたフレーム数（容量不足時は frames 未満になり、残りは破棄）
    @discardableResult
    public func write(from bufferList: UnsafePointer<AudioBufferList>, frames: Int) -> Int {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        let sourceChannels = abl.count
        guard sourceChannels > 0 else { return 0 }
        return writeCore(frames: frames) { ch in
            let index = min(ch, sourceChannels - 1)
            return abl[index].mData.map { UnsafePointer($0.assumingMemoryBound(to: Float.self)) }
        }
    }

    /// チャンネルごとの配列から書き込む（テストや非リアルタイム用途向け。配列アクセスのため RT では使わない）。
    @discardableResult
    public func write(_ data: [[Float]]) -> Int {
        guard let frames = data.first?.count, frames > 0 else { return 0 }
        // withUnsafeBufferPointer のネストを避けるため、一時的に連続領域へコピーしてから書く
        let temp = data.map { ch -> UnsafeMutablePointer<Float> in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            p.initialize(from: ch, count: min(ch.count, frames))
            return p
        }
        defer { temp.forEach { $0.deallocate() } }
        return writeCore(frames: frames) { ch in
            UnsafePointer(temp[min(ch, temp.count - 1)])
        }
    }

    /// 書き込みの本体。`source(ch)` はチャンネル ch の先頭ポインタを返す（nil なら無音で埋める）。
    private func writeCore(frames: Int, source: (Int) -> UnsafePointer<Float>?) -> Int {
        let w = writeCount.load(ordering: .relaxed)  // 自分しか更新しないので relaxed で十分
        let r = readCount.load(ordering: .acquiring)
        let free = capacity - (w - r)
        let n = max(0, min(frames, free))
        if n < frames {
            // 読み出し側が止まっている・遅れている。古いデータを上書きすると読み出し中の領域を壊すので、
            // 新しいデータの側を捨てる（読み出し側が目標遅延を超えた分を読み飛ばして追いつく設計）。
            overflowCount.add(frames - n, ordering: .relaxed)
        }
        guard n > 0 else { return 0 }

        let start = w % capacity
        let first = min(n, capacity - start)  // バッファ末尾までの長さ
        let second = n - first                 // 先頭に折り返す長さ
        for ch in 0..<channels {
            let dst = storage[ch]
            if let src = source(ch) {
                (dst + start).update(from: src, count: first)
                if second > 0 { dst.update(from: src + first, count: second) }
            } else {
                (dst + start).update(repeating: 0, count: first)
                if second > 0 { dst.update(repeating: 0, count: second) }
            }
        }
        // データを書き終えてから位置を公開する（release）。読み出し側は acquire で読むので順序が保証される。
        writeCount.store(w + n, ordering: .releasing)
        return n
    }

    // MARK: - 読み出し（コンシューマ専用）

    /// AudioBufferList（non-interleaved Float32）へ読み出す。リアルタイムスレッドから呼べる。
    ///
    /// 出力側のチャンネル数がリングより多い場合は最後のチャンネルを複製する。
    /// 利用可能なデータが frames 未満なら、足りない末尾部分は無音（0）で埋める。
    /// - Returns: 実データとして読み出せたフレーム数
    @discardableResult
    public func read(into bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) -> Int {
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        return readCore(frames: frames, destinationChannels: abl.count) { ch in
            abl[ch].mData?.assumingMemoryBound(to: Float.self)
        }
    }

    /// チャンネルごとの配列として読み出す（テスト・非リアルタイム用途向け）。
    public func read(frames: Int) -> [[Float]] {
        let temp = (0..<channels).map { _ -> UnsafeMutablePointer<Float> in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: max(frames, 1))
            p.initialize(repeating: 0, count: max(frames, 1))
            return p
        }
        defer { temp.forEach { $0.deallocate() } }
        _ = readCore(frames: frames, destinationChannels: channels) { temp[$0] }
        return temp.map { Array(UnsafeBufferPointer(start: $0, count: frames)) }
    }

    private func readCore(
        frames: Int,
        destinationChannels: Int,
        destination: (Int) -> UnsafeMutablePointer<Float>?
    ) -> Int {
        let r = readCount.load(ordering: .relaxed)
        let w = writeCount.load(ordering: .acquiring)
        let n = max(0, min(frames, w - r))
        let start = r % capacity
        let first = min(n, capacity - start)
        let second = n - first

        for ch in 0..<destinationChannels {
            guard let dst = destination(ch) else { continue }
            let src = storage[min(ch, channels - 1)]
            if n > 0 {
                dst.update(from: src + start, count: first)
                if second > 0 { (dst + first).update(from: src, count: second) }
            }
            if n < frames {
                (dst + n).update(repeating: 0, count: frames - n)
            }
        }
        // 読み終えてから領域を解放する（release）。書き込み側はこれを見てから上書きする。
        readCount.store(r + n, ordering: .releasing)
        return n
    }

    /// 読み出し側が溜まりすぎたデータを読み飛ばす（遅延の再同期用）。コンシューマ専用。
    /// - Returns: 実際に読み飛ばしたフレーム数
    @discardableResult
    public func skip(frames: Int) -> Int {
        let r = readCount.load(ordering: .relaxed)
        let w = writeCount.load(ordering: .acquiring)
        let n = max(0, min(frames, w - r))
        readCount.store(r + n, ordering: .releasing)
        return n
    }
}
