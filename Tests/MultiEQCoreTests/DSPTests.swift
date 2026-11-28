import Foundation
import Testing
@testable import MultiEQCore

@Suite("DriftController")
struct DriftControllerTests {
    @Test("目標どおりなら rate は 1.0")
    func onTarget() {
        var c = DriftController(targetFrames: 1920, sampleRate: 48_000)
        #expect(c.update(fillFrames: 1920, dt: 0.1) == 1.0)
    }

    @Test("溜まりすぎなら速く、足りなければ遅く再生する")
    func direction() {
        var fast = DriftController(targetFrames: 1920, sampleRate: 48_000)
        #expect(fast.update(fillFrames: 4800, dt: 0.1) > 1.0)
        var slow = DriftController(targetFrames: 1920, sampleRate: 48_000)
        #expect(slow.update(fillFrames: 0, dt: 0.1) < 1.0)
    }

    @Test("rate は可動域（既定 ±0.5%）を超えない")
    func clamped() {
        var c = DriftController(targetFrames: 0, sampleRate: 48_000)
        var rate = 1.0
        for _ in 0..<10_000 { rate = c.update(fillFrames: 1_000_000, dt: 0.1) }
        #expect(abs(rate - 1.005) < 1e-12)
    }

    @Test("非アクティブ時は 1.0 に戻り、積分も捨てる")
    func inactiveResets() {
        var c = DriftController(targetFrames: 1920, sampleRate: 48_000)
        for _ in 0..<50 { _ = c.update(fillFrames: 4800, dt: 0.1) }
        #expect(c.update(fillFrames: 4800, dt: 0.1, active: false) == 1.0)
        #expect(c.integral == 0)
    }

    @Test("一定のクロックずれ（+100 ppm）を与えても充填量が目標付近に収束する")
    func convergesUnderDrift() {
        // 簡易シミュレーション: 入力は 48 kHz × (1 + 100ppm)、出力は 48 kHz × rate で消費
        let sr = 48_000.0
        var c = DriftController(targetFrames: 1920, sampleRate: sr)
        var fill = 1920.0
        var rate = 1.0
        let dt = 0.1
        for _ in 0..<6000 {  // 10 分ぶん
            fill += sr * (1.0001 - rate) * dt
            rate = c.update(fillFrames: Int(fill), dt: dt)
        }
        // 10 分後に目標から 5 ms（240 フレーム）以内に収まっていること
        #expect(abs(fill - 1920) < 240)
        // 定常状態では rate がずれ量（100 ppm）に一致するはず
        #expect(abs(rate - 1.0001) < 0.00005)
    }
}

@Suite("EQMath")
struct EQMathTests {
    @Test("Q と帯域幅（オクターブ）の既知の対応", arguments: [
        (1.414, 1.0), (0.667, 2.0), (2.871, 0.5),
    ])
    func knownValues(q: Double, octaves: Double) {
        #expect(abs(EQMath.bandwidthOctaves(fromQ: q) - octaves) < 0.01)
    }

    @Test("Q → 帯域幅 → Q で元に戻る", arguments: [0.3, 0.707, 1.0, 4.0, 10.0])
    func roundTrip(q: Double) {
        let bw = EQMath.bandwidthOctaves(fromQ: q)
        #expect(abs(EQMath.q(fromBandwidthOctaves: bw) - q) < 1e-9)
    }

    @Test("dB → リニア")
    func linearGain() {
        #expect(abs(EQMath.linearGain(fromDecibels: -6.0206) - 0.5) < 1e-4)
        #expect(EQMath.linearGain(fromDecibels: 0) == 1)
    }
}

@Suite("ChannelMode")
struct ChannelModeTests {
    private func run(_ mode: ChannelMode, _ left: [Float], _ right: [Float]) -> ([Float], [Float]) {
        var l = left, r = right
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                mode.apply(left: lp.baseAddress!, right: rp.baseAddress!, frames: left.count)
            }
        }
        return (l, r)
    }

    @Test func stereo() { #expect(run(.stereo, [1, 2], [3, 4]) == ([1, 2], [3, 4])) }
    @Test func mono() { #expect(run(.mono, [1, 2], [3, 4]) == ([2, 3], [2, 3])) }
    @Test func swap() { #expect(run(.swap, [1, 2], [3, 4]) == ([3, 4], [1, 2])) }
    @Test func left() { #expect(run(.left, [1, 2], [3, 4]) == ([1, 2], [1, 2])) }
    @Test func right() { #expect(run(.right, [1, 2], [3, 4]) == ([3, 4], [3, 4])) }
}
