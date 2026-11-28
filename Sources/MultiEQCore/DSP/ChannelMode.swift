import AudioToolbox

/// 出力ごとのチャンネル処理。スピーカー配置に合わせて左右を入れ替えたり、
/// 片側だけのスピーカー（キッチンのモノラルスピーカー等）向けにモノラル化したりする。
public enum ChannelMode: String, Codable, Sendable, CaseIterable {
    /// そのまま
    case stereo
    /// (L + R) / 2 を両チャンネルへ
    case mono
    /// 左右を入れ替える
    case swap
    /// 左チャンネルを両チャンネルへ
    case left
    /// 右チャンネルを両チャンネルへ
    case right

    /// non-interleaved Float32 のバッファに対してその場で処理する。リアルタイムスレッドから呼べる。
    /// 2 チャンネル未満のバッファには何もしない（処理の意味がないため）。
    public func apply(to bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard self != .stereo else { return }
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        guard abl.count >= 2,
              let l = abl[0].mData?.assumingMemoryBound(to: Float.self),
              let r = abl[1].mData?.assumingMemoryBound(to: Float.self)
        else { return }
        apply(left: l, right: r, frames: frames)
    }

    /// 左右 2 本のポインタに対してその場で処理する（テストしやすいよう分離）。
    public func apply(left l: UnsafeMutablePointer<Float>, right r: UnsafeMutablePointer<Float>, frames: Int) {
        switch self {
        case .stereo:
            return
        case .mono:
            for i in 0..<frames {
                let m = (l[i] + r[i]) * 0.5
                l[i] = m
                r[i] = m
            }
        case .swap:
            for i in 0..<frames {
                let t = l[i]
                l[i] = r[i]
                r[i] = t
            }
        case .left:
            r.update(from: l, count: frames)
        case .right:
            l.update(from: r, count: frames)
        }
    }
}
