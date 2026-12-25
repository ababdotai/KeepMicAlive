import Foundation

func rms(_ values: ArraySlice<Float>) -> Double {
    sqrt(values.reduce(0) { $0 + Double($1) * Double($1) } / Double(values.count))
}
func db(_ ratio: Double) -> Double { 20 * log10(max(1e-20, ratio)) }
func tone(_ frequency: Double, rate: Double, seconds: Double = 2, amplitude: Float = 0.001) -> [Float] {
    (0..<Int(rate * seconds)).map { amplitude * Float(sin(2 * .pi * frequency * Double($0) / rate)) }
}
func processed(_ input: [Float], rate: Double, options: VoiceProcessingOptions, gain: Float = 0, chunk: Int = 257) -> [Float] {
    var processor = VoiceProcessor(sampleRate: rate, gainDB: gain)
    var output = input
    for offset in stride(from: 0, to: output.count, by: chunk) {
        let count = min(chunk, output.count - offset)
        output.withUnsafeMutableBufferPointer { p in
            processor.process(p.baseAddress! + offset, count: count, gainDB: gain, options: options)
        }
    }
    return output
}

for rate in [16000.0, 24000, 44100, 48000, 96000] {
    // Verify actual sample reconstruction, not just peak or energy preservation.
    var reducer = GentleNoiseReducer(sampleRate: rate)
    let input = tone(723, rate: rate, seconds: 0.3)
    let output = (input + [Float](repeating: 0, count: reducer.size)).map { reducer.process($0) }
    let error = zip(input, output.dropFirst(reducer.size)).map { abs($0 - $1) }.max()!
    assert(error < 1e-7, "Overlap-add reconstruction error: \(error)")
    assert(Double(reducer.size) / rate <= 0.032)

    let shaped = VoiceProcessingOptions(noiseReduction: false, voiceClarity: true)
    func response(_ frequency: Double) -> Double {
        let x = tone(frequency, rate: rate)
        let y = processed(x, rate: rate, options: shaped)
        return db(rms(y.suffix(Int(rate))) / rms(x.suffix(Int(rate))))
    }
    let rumble = response(30), presence = response(2200), consonants = response(6000)
    assert(rumble < -15 && presence > 2.7 && presence < 3.3)
    assert(consonants > -0.5, "Do not cut high-frequency consonants")
    print("EQ \(Int(rate)) Hz: 30 Hz \(String(format: "%.1f", rumble)) dB, 2.2 kHz \(String(format: "%.1f", presence)) dB; delay \(reducer.size) samples")
}

let rate = 48000.0
for gain: Float in [6, 12, 18] {
    let x = tone(700, rate: rate, seconds: 0.1)
    let y = processed(x, rate: rate, options: VoiceProcessingOptions(), gain: gain)
    let delay = VoiceProcessor(sampleRate: rate, gainDB: gain).latencyFrames
    let multiplier = pow(Float(10), gain / 20)
    for i in 0..<(x.count-delay) {
        let expected: Float = 0.89 * tanh(x[i] * multiplier / 0.89)
        assert(abs(y[i+delay] - expected) < 1e-7)
    }
}
// Fixed-seed steady noise; then a quiet, modulated speech-band signal. These
// synthetic measurements test DSP, not real speech recognition accuracy.
var seed: UInt64 = 42
let noise: [Float] = (0..<Int(rate * 4)).map { _ in
    seed = seed &* 6364136223846793005 &+ 1
    return (Float(seed >> 40) / Float(1 << 24) * 2 - 1) * 0.0005
}
let denoise = VoiceProcessingOptions(noiseReduction: true, voiceClarity: false)
let cleaned = processed(noise, rate: rate, options: denoise)
let attenuation = db(rms(cleaned.suffix(48000)) / rms(noise.suffix(48000)))
assert(attenuation < -15 && attenuation > -24.2, "Noise attenuation: \(attenuation)")

let voice: [Float] = noise.indices.map { i in
    guard i >= 120000 && i < 144000 else { return 0 }
    let t = Double(i - 120000) / rate
    return Float(0.002 * sin(.pi * t / 0.5) * sin(2 * .pi * 1200 * t))
}
let mixture = zip(noise, voice).map(+)
let improved = processed(mixture, rate: rate, options: denoise)
let latency = GentleNoiseReducer(sampleRate: rate).size
let range = 124800..<139200
let reference = range.map { voice[$0] }
let residual = range.map { improved[$0 + latency] - voice[$0] }
let before = db(rms(reference[...]) / rms(noise[range]))
let after = db(rms(reference[...]) / rms(residual[...]))
assert(after > before + 0.8, "Synthetic SNR did not improve: \(before) -> \(after)")
print("Steady-noise attenuation: \(String(format: "%.2f", attenuation)) dB; synthetic speech-band SNR: \(String(format: "%.2f", before)) -> \(String(format: "%.2f", after)) dB")

// No hard mute even for stationary signals classified as background. Test
// arbitrary buffer sizes, invalid samples and peak limits.
let tiny = tone(1400, rate: rate, amplitude: 1e-7)
let whisper = processed(tiny, rate: rate, options: denoise)
assert(rms(whisper.suffix(48000)) > rms(tiny.suffix(48000)) * 0.06)
let all = VoiceProcessingOptions(noiseReduction: true, voiceClarity: true)
let block1 = processed(mixture, rate: rate, options: all, chunk: 127)
let block2 = processed(mixture, rate: rate, options: all, chunk: 1024)
assert(zip(block1, block2).allSatisfy { abs($0 - $1) < 1e-7 })
let hostile = [Float.nan, .infinity, -.infinity, 1, -1] + tone(2200, rate: rate, amplitude: 1)
assert(processed(hostile, rate: rate, options: all, gain: 18).allSatisfy { $0.isFinite && abs($0) <= 0.89 })
assert(processed([Float](repeating: 0, count: 48000), rate: rate, options: all).allSatisfy { $0 == 0 })

// Toggle processing and gain while the same stream continues. The filter and
// delay state must remain continuous instead of introducing a new silent gap.
var live = VoiceProcessor(sampleRate: rate, gainDB: 12)
var continuity = tone(1000, rate: rate, seconds: 1)
for offset in stride(from: 0, to: continuity.count, by: 480) {
    let active = offset >= 24000
    continuity.withUnsafeMutableBufferPointer {
        live.process($0.baseAddress! + offset, count: 480, gainDB: active ? 6 : 12, options: active ? all : VoiceProcessingOptions())
    }
}
assert(rms(continuity[24000..<24480]) > 0.0005)
// No absolute input-volume gate: the same low-SNR syllable must survive when
// the entire microphone is 60 dB quieter. Compare the waveform, not a gate flag.
let quieter = mixture.map { $0 * 0.001 }
let quieterResult = processed(quieter, rate: rate, options: denoise)
let scaleError = zip(improved, quieterResult).map { abs($0 * 0.001 - $1) }.max()!
assert(scaleError < 1e-9, "Noise reduction must be relative to the mic's noise floor")

// A short utterance after established background must reopen on its first frame.
// Include a low-energy tail and a brief inter-word gap, then return to noise.
var syllables = noise
for i in 96000..<120000 {
    let offset = i - 96000
    let amplitude: Float = offset < 4800 ? 0.002 : (offset < 7200 ? 0 : 0.0008)
    syllables[i] += amplitude * Float(sin(2 * .pi * 1300 * Double(offset) / rate))
}
let syllableOutput = processed(syllables, rate: rate, options: denoise)
for (name, interval) in [("onset", 96000..<96960), ("tail", 115200..<120000)] {
    let clean = interval.map { syllables[$0] - noise[$0] }
    let out = interval.map { syllableOutput[$0 + latency] }
    let ratio = rms(out[...]) / rms(clean[...])
    assert(ratio > 0.55, "\(name) excessively attenuated: \(ratio)")
}

// Meter reports final, amplified PCM. A +12 dB setting must not turn the
// historical -6 dB reduction into a net amplification of stationary noise.
let boosted = processed(noise, rate: rate, options: all, gain: 12)
let outputDB = boosted.withUnsafeBufferPointer { audioLevelDB($0.baseAddress! + boosted.count - 48000, count: 48000) }
let expectedDB = db(rms(boosted.suffix(48000)))
assert(abs(Double(outputDB) - expectedDB) < 0.001)
let netNoise = db(rms(boosted.suffix(48000)) / rms(noise.suffix(48000)))
assert(netNoise < -3, "EQ and +12 dB must still leave lower idle noise: \(netNoise)")
print("Idle noise with +12 dB and clarity: \(String(format: "%.2f", netNoise)) dB vs raw; output meter \(String(format: "%.1f", outputDB)) dBFS")
print("PASS: reconstruction, EQ, adaptive idle suppression, relative quiet-signal passage, onset/tail retention, chunk invariance, finite/limited output, live changes and output meter")

func seededNoise(rate: Double, seconds: Double, amplitude: Float) -> [Float] {
    var state: UInt64 = 20261130
    return (0..<Int(rate * seconds)).map { _ in
        state = state &* 6364136223846793005 &+ 1
        return (Float(state >> 40) / Float(1 << 24) * 2 - 1) * amplitude
    }
}
for sr in [16000.0, 24000, 44100, 48000, 96000] {
    let n = seededNoise(rate: sr, seconds: 6, amplitude: 0.005)
    let y = processed(n, rate: sr, options: all, gain: 12)
    let net = db(rms(y.suffix(Int(sr))) / rms(n.suffix(Int(sr))))
    assert(net < -6, "Idle suppression at \(sr) Hz: \(net)")
}

// Sustained vowels must not be relearned as noise within a one-second minimum
// window. Breathy amplitude-modulated noise represents unvoiced speech energy;
// these are DSP proxies, not recordings or proof of human speech quality.
for kind in ["fan", "step", "silence-start", "breathy", "sustained"] {
    var n = seededNoise(rate: rate, seconds: 22, amplitude: 0.0005)
    let background = n
    for i in n.indices {
        let t = Double(i) / rate
        switch kind {
        case "fan": n[i] += Float(0.004 * sin(2 * .pi * 180 * t) + 0.002 * sin(2 * .pi * 360 * t))
        case "step": if t > 2 { n[i] *= 4 }
        case "silence-start": if t < 2 { n[i] = 0 }
        case "breathy": if t > 2 && t < 6 { n[i] += background[i] * Float(4 * pow(sin(2 * .pi * 2 * t), 2)) }
        case "sustained": if t > 2 && t < 6 { n[i] += Float(0.002 * sin(2 * .pi * 1200 * t)) }
        default: break
        }
    }
    let y = processed(n, rate: rate, options: denoise)
    let idleDB = db(rms(y.suffix(48000)) / rms(n.suffix(48000)))
    assert(idleDB < -15, "Failed to settle on \(kind): \(idleDB)")
    if kind == "breathy" || kind == "sustained" {
        let interval = 240000..<264000
        let out = interval.map { y[$0 + latency] }
        let activityDB = db(rms(out[...]) / rms(n[interval]))
        assert(activityDB > -3, "Learned ongoing \(kind) as background: \(activityDB)")
    }
    if kind == "silence-start" {
        let segment = 6*48000..<7*48000
        assert(db(rms(y[segment]) / rms(n[segment])) < -15, "Zero-filled startup prevented learning")
    }
}
// Disabling denoise while idle restores the continuously warmed bypass signal.
var toggled = VoiceProcessor(sampleRate: rate, gainDB: 0)
var toggledNoise = noise
for offset in stride(from: 0, to: toggledNoise.count, by: 480) {
    toggledNoise.withUnsafeMutableBufferPointer {
        toggled.process($0.baseAddress! + offset, count: 480, gainDB: 0,
                        options: offset < 3*48000 ? denoise : VoiceProcessingOptions())
    }
}
assert(db(rms(toggledNoise.suffix(24000)) / rms(noise.suffix(24000))) > -0.1)
// Switch mid-hop and re-enable after the bypass has settled. No new delay,
// clipped onset or uninitialized spectral history is allowed.
var switched = GentleNoiseReducer(sampleRate: rate)
let switchedNoise = (noise + noise).enumerated().map { i, sample in
    switched.enabled = (12001..<142003).contains(i) || i >= 202051
    return switched.process(sample)
}
for index in [12001, 142003, 202051] {
    for i in (index - 100)..<(index + 100) {
        assert(switchedNoise[i].isFinite && abs(switchedNoise[i]) < 0.002)
    }
}
assert(zip(switchedNoise[178000..<190000], noise[(178000-latency)..<(190000-latency)]).allSatisfy { abs($0 - $1) < 1e-7 })
assert(db(rms(switchedNoise.suffix(24000)) / rms(noise.suffix(24000))) < -15)
print("PASS: 5-rate idle suppression, fan/hiss, noise-level changes, zero-filled startup, sustained/breathy activity, denoise bypass restoration")
