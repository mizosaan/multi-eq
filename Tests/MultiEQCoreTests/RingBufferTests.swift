import Testing
@testable import MultiEQCore

@Suite("AudioRingBuffer")
struct RingBufferTests {
    @Test("書いた順に読み出せる")
    func writeThenRead() {
        let ring = AudioRingBuffer(channels: 2, capacity: 8)
        #expect(ring.write([[1, 2, 3], [4, 5, 6]]) == 3)
        #expect(ring.availableFrames == 3)
        #expect(ring.read(frames: 3) == [[1, 2, 3], [4, 5, 6]])
        #expect(ring.availableFrames == 0)
    }

    @Test("末尾で折り返しても連続したデータとして読める")
    func wrapAround() {
        let ring = AudioRingBuffer(channels: 1, capacity: 4)
        ring.write([[1, 2, 3]])
        _ = ring.read(frames: 3)
        // 書き込み位置は 3。ここから 3 フレーム書くと 3 → 0 → 1 と折り返す
        ring.write([[7, 8, 9]])
        #expect(ring.read(frames: 3) == [[7, 8, 9]])
    }

    @Test("データが足りない分は無音で埋める")
    func underflowPadsSilence() {
        let ring = AudioRingBuffer(channels: 1, capacity: 8)
        ring.write([[1, 2]])
        #expect(ring.read(frames: 4) == [[1, 2, 0, 0]])
    }

    @Test("容量を超えた書き込みは新しい側を捨て、捨てた量を記録する")
    func overflowDropsNewest() {
        let ring = AudioRingBuffer(channels: 1, capacity: 4)
        #expect(ring.write([[1, 2, 3, 4, 5, 6]]) == 4)
        #expect(ring.overflowedFrames == 2)
        #expect(ring.read(frames: 4) == [[1, 2, 3, 4]])
    }

    @Test("入力のチャンネルが少ない場合は最後のチャンネルを複製する")
    func monoToStereo() {
        let ring = AudioRingBuffer(channels: 2, capacity: 8)
        ring.write([[1, 2]])
        #expect(ring.read(frames: 2) == [[1, 2], [1, 2]])
    }

    @Test("skip は溜まっている分までしか読み飛ばさない")
    func skipIsBounded() {
        let ring = AudioRingBuffer(channels: 1, capacity: 8)
        ring.write([[1, 2, 3]])
        #expect(ring.skip(frames: 10) == 3)
        #expect(ring.availableFrames == 0)
    }

    @Test("別スレッドから読み書きしても順序が崩れない（SPSC）")
    func concurrentProducerConsumer() async {
        let ring = AudioRingBuffer(channels: 1, capacity: 256)
        let total = 50_000
        let producer = Task.detached {
            var next: Float = 0
            while next < Float(total) {
                let chunk = (0..<32).map { next + Float($0) }.filter { $0 < Float(total) }
                let written = ring.write([chunk])
                next += Float(written)
                if written == 0 { await Task.yield() }
            }
        }
        var expected: Float = 0
        var ok = true
        while expected < Float(total) {
            let n = min(ring.availableFrames, 48)
            if n == 0 { await Task.yield(); continue }
            // 読み出した値が途切れのない連番になっているかを 1 つずつ確かめる
            for (offset, v) in ring.read(frames: n)[0].enumerated() where v != expected + Float(offset) {
                ok = false
            }
            expected += Float(n)
        }
        await producer.value
        #expect(ok)
    }
}
