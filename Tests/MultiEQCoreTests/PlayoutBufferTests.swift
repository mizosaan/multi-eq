import AudioToolbox
import Testing
@testable import MultiEQCore

/// テスト用に non-interleaved の AudioBufferList を確保し、読み出し結果を配列で返す。
private func readPlayout(_ buffer: PlayoutBuffer, frames: Int, channels: Int = 1) -> (got: Int, data: [[Float]]) {
    let abl = AudioBufferList.allocate(maximumBuffers: channels)
    defer {
        abl.forEach { $0.mData?.deallocate() }
        free(abl.unsafeMutablePointer)
    }
    for i in 0..<channels {
        let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        p.initialize(repeating: -1, count: frames)  // 未書き込みを検出できるよう -1 で埋める
        abl[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: p)
    }
    let got = buffer.read(into: abl.unsafeMutablePointer, frames: frames)
    let data = abl.map { Array(UnsafeBufferPointer(start: $0.mData!.assumingMemoryBound(to: Float.self), count: frames)) }
    return (got, data)
}

@Suite("PlayoutBuffer")
struct PlayoutBufferTests {
    @Test("目標量が溜まるまでは無音を出し、データを消費しない")
    func primingHoldsUntilTarget() {
        let b = PlayoutBuffer(channels: 1, capacity: 64, targetFrames: 8, maxExcessFrames: 16)
        b.ring.write([[1, 2, 3, 4]])
        let r = readPlayout(b, frames: 2)
        #expect(r.got == 0)
        #expect(r.data == [[0, 0]])
        #expect(b.availableFrames == 4)
        #expect(b.isPriming)
    }

    @Test("目標量に達したら再生を始める")
    func startsAfterTarget() {
        let b = PlayoutBuffer(channels: 1, capacity: 64, targetFrames: 4, maxExcessFrames: 16)
        b.ring.write([[1, 2, 3, 4, 5]])
        let r = readPlayout(b, frames: 2)
        #expect(r.got == 2)
        #expect(r.data == [[1, 2]])
        #expect(!b.isPriming)
    }

    @Test("データが尽きたら無音で埋め、再プライミングに戻る")
    func underrunReprimes() {
        let b = PlayoutBuffer(channels: 1, capacity: 64, targetFrames: 2, maxExcessFrames: 16)
        b.ring.write([[1, 2, 3]])
        _ = readPlayout(b, frames: 2)
        let r = readPlayout(b, frames: 2)
        #expect(r.got == 1)
        #expect(r.data == [[3, 0]])
        #expect(b.underruns == 1)
        #expect(b.isPriming)
    }

    @Test("目標 + 許容超過を超えたら目標量まで読み飛ばす")
    func resyncWhenOverfilled() {
        let b = PlayoutBuffer(channels: 1, capacity: 64, targetFrames: 4, maxExcessFrames: 4)
        b.ring.write([(1...20).map(Float.init)])
        let r = readPlayout(b, frames: 2)
        // 20 溜まっている → 目標 4 まで 16 読み飛ばすので、17, 18 が出てくる
        #expect(r.data == [[17, 18]])
        #expect(b.resyncs == 1)
    }

    @Test("目標は容量の半分までに切り詰める")
    func targetClamped() {
        let b = PlayoutBuffer(channels: 1, capacity: 100, targetFrames: 1000, maxExcessFrames: 1000)
        #expect(b.targetFrames == 50)
    }
}
