import XCTest
@testable import FlowLightKit

final class AudioMixerTests: XCTestCase {

    func testSoftClip() {
        XCTAssertEqual(AudioDSP.softClip(0.5), 0.5, accuracy: 1e-6)
        XCTAssertEqual(AudioDSP.softClip(-0.9), -0.9, accuracy: 1e-6)
        XCTAssertLessThan(AudioDSP.softClip(2.0), 1.0)
        XCTAssertGreaterThan(AudioDSP.softClip(2.0), 0.99)
        XCTAssertGreaterThan(AudioDSP.softClip(-2.0), -1.0)
    }

    func testMixGainsAndLength() {
        let a: [Float] = [0.4, -0.4, 0.2, 0.2]
        let b: [Float] = [0.4, 0.4]   // 不足补零
        let out = AudioDSP.mix(a, gainA: 0.5, b, gainB: 1.0)
        XCTAssertEqual(out.count, 4)
        XCTAssertEqual(out[0], 0.6, accuracy: 1e-6)
        XCTAssertEqual(out[1], 0.2, accuracy: 1e-6)
        XCTAssertEqual(out[2], 0.1, accuracy: 1e-6)
    }

    func testMixDoesNotHardClip() {
        let out = AudioDSP.mix([0.9, 0.9], gainA: 1.5, [0.9, 0.9], gainB: 1.5)
        XCTAssertTrue(out.allSatisfy { abs($0) < 1.0 && abs($0) > 0.99 })
    }

    func testDenoiseGateAttenuatesNoisePassesVoice() {
        let dsp = AudioDSP()
        // 底噪：±0.005 交替（高通后仍小），强度 1 应大幅衰减
        var noise: [Float] = []
        for i in 0..<48000 { let v: Float = i % 2 == 0 ? 0.005 : -0.005; noise += [v, v] }
        let quiet = dsp.denoiseMic(noise, strength: 1.0)
        let quietPeak = quiet.suffix(4800).map(abs).max() ?? 0
        XCTAssertLessThan(quietPeak, 0.002, "底噪应被噪声门压下去")
        // 人声量级 440Hz 正弦 0.3：包络过阈后基本原样（高通 80Hz 不伤 440Hz）
        let dsp2 = AudioDSP()
        var voice: [Float] = []
        for i in 0..<48000 {
            let v = Float(0.3 * sin(2 * Double.pi * 440 * Double(i) / 48000))
            voice += [v, v]
        }
        let passed = dsp2.denoiseMic(voice, strength: 1.0)
        let voicePeak = passed.suffix(4800).map(abs).max() ?? 0
        XCTAssertGreaterThan(voicePeak, 0.25, "人声不应被门切掉")
    }

    func testDenoiseZeroStrengthPassthrough() {
        let dsp = AudioDSP()
        let x: [Float] = [0.1, -0.1, 0.2, -0.2]
        XCTAssertEqual(dsp.denoiseMic(x, strength: 0), x)
    }

    func testMicMixBufferPullPadAndTrim() {
        let buf = MicMixBuffer(maxMs: 10, sampleRate: 1000)   // 上限 10 帧
        buf.push([Float](repeating: 1, count: 8))             // 4 帧
        XCTAssertEqual(buf.bufferedFrames, 4)
        let pulled = buf.pull(frames: 6)                       // 不足补零
        XCTAssertEqual(pulled.count, 12)
        XCTAssertEqual(pulled[0], 1)
        XCTAssertEqual(pulled[11], 0)
        XCTAssertEqual(buf.bufferedFrames, 0)
        buf.push([Float](repeating: 2, count: 40))            // 20 帧超上限丢最旧
        XCTAssertEqual(buf.bufferedFrames, 10)
    }

    func testToStereo() {
        XCTAssertEqual(AudioDSP.toStereo([0.1, 0.2], channels: 1), [0.1, 0.1, 0.2, 0.2])
        XCTAssertEqual(AudioDSP.toStereo([0.1, 0.2], channels: 2), [0.1, 0.2])
    }

    func testMixSettingsClamp() {
        var m = AudioMixSettings()
        m.sourceVolume = 3; m.micVolume = -1; m.micMonitorDelayMs = 9999; m.micDenoiseStrength = 2
        let c = m.clamped
        XCTAssertEqual(c.sourceVolume, 1.5)
        XCTAssertEqual(c.micVolume, 0)
        XCTAssertEqual(c.micMonitorDelayMs, 300)
        XCTAssertEqual(c.micDenoiseStrength, 1)
    }

    func testAudioSettingsRoundTripAndOldJSONDefaults() throws {
        var s = AppSettings.default
        s.audio.sourceVolume = 0.7; s.audio.micEnabled = true; s.audio.micVolume = 1.2
        s.audio.micMonitorDelayMs = 80; s.audio.micDenoiseEnabled = true
        s.audio.micDenoiseStrength = 0.9
        var prof = SourceProfile()
        prof.micEnabled = true; prof.micVolume = 0.6; prof.audioSourceVolume = 0.8
        s.sourceProfiles["uvc:x"] = prof
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        XCTAssertTrue(back.audio.mix.micEnabled)
        // 旧 settings.json：audio 只有 enabled/offsetMs/bufferMs，profile 无混音字段
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(
            #"{"audio":{"enabled":true,"offsetMs":-20,"bufferMs":60},"sourceProfiles":{"uvc:x":{"name":"卡"}}}"#.utf8))
        XCTAssertEqual(old.audio.offsetMs, -20)
        XCTAssertEqual(old.audio.sourceVolume, 1.0)
        XCTAssertFalse(old.audio.micEnabled)
        XCTAssertEqual(old.audio.micMonitorDelayMs, 30)
        XCTAssertEqual(old.sourceProfiles["uvc:x"]?.micVolume, 0.8)
    }
}
