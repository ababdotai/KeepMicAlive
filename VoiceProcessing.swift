import Accelerate
import Foundation

struct VoiceProcessingOptions: Equatable {
    // Opt in so existing microphones keep their previous sound after upgrading.
    var noiseReduction = false
    var voiceClarity = false
}

/// Meter the same PCM that is queued to BlackHole, after every processing stage.
func audioLevelDB(_ samples: UnsafePointer<Float>, count: Int) -> Float {
    guard count > 0 else { return -160 }
    var rms: Float = 0
    vDSP_rmsqv(samples, 1, &rms, vDSP_Length(count))
    return rms.isFinite && rms > 0 ? max(-160, 20 * log10(rms)) : -160
}

/// Streaming, per-channel DSP. Called exclusively on the capture sample queue.
/// Keep the same overlap and delay in bypass without running a spectral
/// analysis of audio the user doesn't want denoised.
struct VoiceProcessor {
    private var reducer: GentleNoiseReducer
    private var highPass: SpeechBiquad
    private var presence: SpeechBiquad
    private var clarityMix: Float = 0
    private var gain: Float
    private let smoothing: Float
    var latencyFrames: Int { reducer.size }

    init(sampleRate: Double, gainDB: Float) {
        reducer = GentleNoiseReducer(sampleRate: sampleRate)
        highPass = .highPass(sampleRate: sampleRate, frequency: 80)
        presence = .presence(sampleRate: sampleRate, frequency: 2200, gainDB: 3)
        gain = Self.linearGain(gainDB)
        smoothing = Float(1 - exp(-1 / (0.01 * sampleRate)))
    }

    static func linearGain(_ db: Float) -> Float {
        pow(10, min(18, max(0, db.isFinite ? db : 0)) / 20)
    }

    mutating func process(_ samples: UnsafeMutablePointer<Float>, count: Int, gainDB: Float, options: VoiceProcessingOptions) {
        let targetGain = Self.linearGain(gainDB)
        let targetClarity: Float = options.voiceClarity ? 1 : 0
        reducer.enabled = options.noiseReduction
        for frame in 0..<count {
            let raw = samples[frame]
            let input = raw.isFinite ? min(1, max(-1, raw)) : 0
            let reduced = reducer.process(input)
            let shaped = presence.process(highPass.process(reduced))
            clarityMix += smoothing * (targetClarity - clarityMix)
            gain += smoothing * (targetGain - gain)
            let amplified = (reduced + clarityMix * (shaped - reduced)) * gain
            samples[frame] = 0.89 * tanh(amplified / 0.89)
        }
    }
}

/// Second-order Butterworth high-pass and broad +3 dB presence EQ.
/// Do not use a telephone band-pass: whispered consonants need higher frequencies.
/// Coefficients: https://www.w3.org/TR/audio-eq-cookbook/
private struct SpeechBiquad {
    let b0: Double, b1: Double, b2: Double, a1: Double, a2: Double
    private var z1: Double = 0, z2: Double = 0
    mutating func process(_ input: Float) -> Float {
        let x = Double(input)
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return Float(y)
    }
    static func highPass(sampleRate: Double, frequency: Double) -> Self {
        let w = 2 * Double.pi * frequency / sampleRate
        let c = cos(w), alpha = sin(w) / sqrt(2), a0 = 1 + alpha
        return Self(b0: (1+c)/2/a0, b1: -(1+c)/a0, b2: (1+c)/2/a0, a1: -2*c/a0, a2: (1-alpha)/a0)
    }
    static func presence(sampleRate: Double, frequency: Double, gainDB: Double) -> Self {
        let w = 2 * Double.pi * min(frequency, sampleRate * 0.3) / sampleRate
        let a = pow(10, gainDB / 40), alpha = sin(w) / (2 * 0.7)
        let a0 = 1 + alpha/a
        return Self(b0: (1+alpha*a)/a0, b1: -2*cos(w)/a0, b2: (1-alpha*a)/a0, a1: -2*cos(w)/a0, a2: (1-alpha/a)/a0)
    }
}

// Keep FFT setup ownership separate from the value-type filter state.
// Each audio buffer gets one exclusive mutation of its channel's state.
private final class FFTPlan {
    let setup: FFTSetup
    init(_ logSize: vDSP_Length) {
        setup = vDSP_create_fftsetup(logSize, FFTRadix(kFFTRadix2))!
    }
    deinit { vDSP_destroy_fftsetup(setup) }
}

/// Minimum-statistics spectral attenuation plus a soft, noise-relative expander.
/// Square-root Hann windows with 50% overlap reconstruct unity in bypass.
/// During activity the spectral floor remains -6 dB. During settled background
/// noise the expander adds up to -18 dB. Never hard-mute quiet microphones.
/// Activity means a change above the noise profile, NOT identified human speech.
struct GentleNoiseReducer {
    let size: Int
    var enabled = false
    private let hop: Int
    private let logSize: vDSP_Length
    private let fft: FFTPlan
    private let window: [Float]
    private var input: [Float], output: [Float], real: [Float], imaginary: [Float]
    private var power: [Float], smoothed: [Float], minimum: [Float], previousMinimum: [Float], noiseFloor: [Float], gains: [Float]
    private var cursor = 0, pending = 0, frames = 0, windowFrames = 0
    private let minimumWindow: Int
    private var mix: Float = 0
    private let warmupFrames: Int, holdFrames: Int
    private let releaseSpeed: Float
    private let activeNoiseGrowth: Float
    private let speechBins: ClosedRange<Int>
    private var hold = 0
    private var quietGain: Float = 1

    init(sampleRate: Double) {
        // About 21 ms at 48 kHz; <= 32 ms at the tested 16–96 kHz rates.
        let exponent = Int(ceil(log2(max(256, min(4096, sampleRate * 0.02)))))
        size = 1 << exponent; hop = size / 2; logSize = vDSP_Length(exponent)
        fft = FFTPlan(logSize)
        window = (0..<size).map { Float(sin(Double.pi * Double($0) / Double(1 << exponent))) }
        input = .init(repeating: 0, count: size); output = input; real = input; imaginary = input
        power = .init(repeating: 0, count: size/2 + 1); smoothed = power; noiseFloor = power
        minimum = .init(repeating: .greatestFiniteMagnitude, count: power.count)
        previousMinimum = minimum; gains = .init(repeating: 1, count: power.count)
        minimumWindow = max(1, Int(sampleRate / Double(hop)))
        warmupFrames = max(2, Int(ceil(0.6 * sampleRate / Double(hop))))
        holdFrames = max(1, Int(ceil(0.25 * sampleRate / Double(hop))))
        releaseSpeed = Float(1 - exp(-Double(hop) / (0.18 * sampleRate)))
        // Once activity starts, allow only 1 dB/s upward drift in the noise
        // profile. A sustained vowel must not become "noise" after one window.
        activeNoiseGrowth = Float(pow(10, Double(hop) / (10 * sampleRate)))
        speechBins = max(1, Int(120 * Double(size) / sampleRate))...min(size/2, Int(8000 * Double(size) / sampleRate))
    }

    mutating func process(_ sample: Float) -> Float {
        let result = output[cursor]
        output[cursor] = 0; input[cursor] = sample
        cursor = (cursor + 1) & (size - 1); pending += 1
        if pending == hop { pending = 0; transform() }
        return result
    }

    private mutating func transform() {
        // At unity gain, FFT + inverse FFT reconstruct the windowed input.
        // Retain the overlapping tails so toggling never drops a half-window.
        if !enabled && mix < 0.0001 {
            if mix != 0 {
                mix = 0
                frames = 0
                windowFrames = 0
                hold = 0
                quietGain = 1
                for k in noiseFloor.indices { noiseFloor[k] = 0; gains[k] = 1 }
            }
            for i in 0..<size {
                let index = (cursor + i) & (size - 1)
                output[index] += input[index] * window[i] * window[i]
            }
            return
        }
        for i in 0..<size { real[i] = input[(cursor + i) & (size - 1)] * window[i]; imaginary[i] = 0 }
        real.withUnsafeMutableBufferPointer { r in
            imaginary.withUnsafeMutableBufferPointer { im in
                var spectrum = DSPSplitComplex(realp: r.baseAddress!, imagp: im.baseAddress!)
                vDSP_fft_zip(fft.setup, &spectrum, 1, logSize, FFTDirection(kFFTDirection_Forward))
            }
        }
        for k in power.indices { power[k] = real[k] * real[k] + imaginary[k] * imaginary[k] }
        mix += 0.25 * ((enabled ? 1 : 0) - mix)
        for k in power.indices {
            // Smooth in frequency and time to reduce musical-noise artifacts.
            let p = (power[max(0, k-1)] + 2*power[k] + power[min(size/2, k+1)]) * 0.25
            smoothed[k] = frames == 0 ? p : 0.8 * smoothed[k] + 0.2 * p
            minimum[k] = min(minimum[k], smoothed[k])
            if frames < warmupFrames {
                noiseFloor[k] += 0.1 * (smoothed[k] - noiseFloor[k])
                // Discard partial startup windows, which otherwise leave some
                // bins near zero and falsely classify ordinary hiss as activity.
                minimum[k] = noiseFloor[k] / 1.5
                previousMinimum[k] = minimum[k]
            }
        }
        // Work before EQ/gain, relative to this microphone's noise profile.
        // A soft threshold avoids an absolute dB gate that would reject whispers.
        var energy: Float = 0, noiseEnergy: Float = 0, peakRatio: Float = 0
        for k in speechBins {
            let noise = max(1e-20, noiseFloor[k])
            energy += smoothed[k]; noiseEnergy += noise
            // Aggregate neighboring bins: a single random FFT spike is not
            // enough to reopen the entire spectrum during steady hiss.
            var bandPower: Float = 0, bandNoise: Float = 0
            for bin in max(0, k-2)...min(size/2, k+2) {
                bandPower += smoothed[bin]; bandNoise += noiseFloor[bin]
            }
            peakRatio = max(peakRatio, bandPower / max(1e-20, bandNoise))
        }
        let ratio = energy / max(1e-20, noiseEnergy)
        let activity = min(1, max(0, max((ratio - 1.4) / 0.8, (peakRatio - 3) / 3)))
        if activity >= 1 { hold = holdFrames } else { hold = max(0, hold - 1) }
        let targetQuiet: Float = frames < warmupFrames || hold > 0 ? 1 : 0.126 + 0.874 * activity
        // Open on the current analysis frame (already buffered for overlap-add),
        // hold through brief word gaps, then close gently to preserve endings.
        if targetQuiet > quietGain { quietGain = targetQuiet }
        else { quietGain += releaseSpeed * (targetQuiet - quietGain) }
        for k in power.indices {
            let estimate = 1.5 * min(minimum[k], previousMinimum[k])
            let updated = noiseFloor[k] + 0.1 * (estimate - noiseFloor[k])
            if frames < warmupFrames {
                // Bootstrap above; do not also adapt from the startup minima.
            } else if (activity > 0.5 || hold > 0) && noiseFloor[k] > 1e-18 {
                noiseFloor[k] = min(updated, noiseFloor[k] * activeNoiseGrowth)
            } else {
                noiseFloor[k] = updated
            }
            let noise = noiseFloor[k]
            let target = sqrt(max(0.25, 1 - noise / max(1e-20, smoothed[k])))
            let speed: Float = target > gains[k] ? 0.6 : 0.1
            gains[k] += speed * (target - gains[k])
            let attenuation = 1 + mix * (gains[k] * quietGain - 1)
            real[k] *= attenuation; imaginary[k] *= attenuation
            if k > 0 && k < size/2 {
                real[size-k] *= attenuation; imaginary[size-k] *= attenuation
            }
        }
        // A disconnected/zero-filled stream is not an ambient noise sample.
        // Bootstrap only after nonzero audio arrives, including after startup
        // silence from a Bluetooth route that is still settling.
        if energy > 1e-18 { frames += 1 }
        windowFrames += 1
        if windowFrames == minimumWindow {
            previousMinimum = minimum
            for k in minimum.indices { minimum[k] = .greatestFiniteMagnitude }
            windowFrames = 0
        }
        real.withUnsafeMutableBufferPointer { r in
            imaginary.withUnsafeMutableBufferPointer { im in
                var spectrum = DSPSplitComplex(realp: r.baseAddress!, imagp: im.baseAddress!)
                vDSP_fft_zip(fft.setup, &spectrum, 1, logSize, FFTDirection(kFFTDirection_Inverse))
            }
        }
        for i in 0..<size { output[(cursor + i) & (size - 1)] += real[i] * window[i] / Float(size) }
    }
}
