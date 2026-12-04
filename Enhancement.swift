import AVFoundation
import CoreAudio
import AudioToolbox

/// Inspect transient PCM only; no copy, recording, RMS threshold or speech gate.
/// Unknown/unsupported layouts return nil and cannot trigger silence recovery.
func captureContainsSignal(_ sample: CMSampleBuffer) -> Bool? {
    guard CMSampleBufferGetNumSamples(sample) > 0,
          let description = CMSampleBufferGetFormatDescription(sample),
          let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
          format.mFormatID == kAudioFormatLinearPCM,
          format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
          let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
    var length = 0, contiguous = 0
    var data: UnsafeMutablePointer<Int8>?
    guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &contiguous,
                                     totalLengthOut: &length, dataPointerOut: &data) == kCMBlockBufferNoErr,
          length > 0, contiguous == length, let data else { return nil }
    let raw = UnsafeRawPointer(data)
    var invalid = false
    if format.mFormatFlags & kAudioFormatFlagIsFloat != 0 && format.mBitsPerChannel == 32 {
        guard length % 4 == 0 else { return nil }
        for offset in stride(from: 0, to: length, by: 4) {
            let value = raw.loadUnaligned(fromByteOffset: offset, as: Float.self)
            if value.isFinite && value != 0 { return true }
            if !value.isFinite { invalid = true }
        }
    } else if format.mFormatFlags & kAudioFormatFlagIsFloat != 0 && format.mBitsPerChannel == 64 {
        guard length % 8 == 0 else { return nil }
        for offset in stride(from: 0, to: length, by: 8) {
            let value = raw.loadUnaligned(fromByteOffset: offset, as: Double.self)
            if value.isFinite && value != 0 { return true }
            if !value.isFinite { invalid = true }
        }
    } else if format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0 && [16, 32].contains(format.mBitsPerChannel) {
        guard length % Int(format.mBitsPerChannel / 8) == 0 else { return nil }
        for offset in 0..<length { if raw.load(fromByteOffset: offset, as: UInt8.self) != 0 { return true } }
    } else { return nil }
    return invalid ? nil : false
}

/// Gain-only reference, also used to verify the processing bypass.
func enhancedSample(_ input: Float, gainDB: Float) -> Float {
    guard input.isFinite else { return 0 }
    let amplified = input * pow(10, min(18, max(0, gainDB)) / 20)
    return 0.89 * tanh(amplified / 0.89)
}

final class EnhancementRouter {
    static let destinationUID = "BlackHole2ch_UID"
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var format: AVAudioFormat
    private let deviceID: AudioDeviceID
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private let lock = NSLock()
    private var queued = 0
    private var generation = 0
    private var failures = 0
    private(set) var retryAt: TimeInterval = 0
    private(set) var error: String?
    private(set) var gainDB: Float
    private var voiceOptions: VoiceProcessingOptions
    private var processors: [VoiceProcessor] = []
    // Sample-queue only. Never report the raw input as successful boost output.
    private(set) var outputLevelDB: Float = -160

    static func destination() throws -> AudioDeviceID {
        var property = SystemAudio.address(kAudioHardwarePropertyDevices), size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &property, 0, nil, &size) == noErr else { throw failure("BlackHole unavailable") }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &property, 0, nil, &size, &devices) == noErr,
              let id = devices.first(where: { SystemAudio.uid($0) == destinationUID }) else { throw failure(L("enhance_missing")) }
        return id
    }
    private static func failure(_ message: String) -> NSError {
        NSError(domain: "MicEnhancement", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    init(gainDB: Float, options: VoiceProcessingOptions = VoiceProcessingOptions()) throws {
        self.gainDB = gainDB
        self.voiceOptions = options
        let device = try Self.destination()
        self.deviceID = device
        // The capture session must already be running before this graph is bound:
        // starting Bluetooth input can reconfigure the engine's default I/O unit.
        guard let initialFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2) else {
            throw Self.failure(L("enhance_failed"))
        }
        format = initialFormat
        engine.attach(player)
        do { try bindOutput() }
        catch {
            // Keep the physical input running while deferred Bluetooth route
            // notifications settle; retry this output on the sample queue.
            resetOutput(); self.error = error.localizedDescription
            failures = 1; retryAt = ProcessInfo.processInfo.systemUptime + 2
        }
    }
    private func currentOutput() -> AudioDeviceID? {
        guard let unit = engine.outputNode.audioUnit else { return nil }
        var actual: AudioDeviceID = 0, size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &actual, &size) == noErr else { return nil }
        return actual
    }
    private func resetOutput() {
        outputLevelDB = -160
        player.stop(); engine.stop()
        lock.lock(); generation += 1; queued = 0; lock.unlock()
        converter = nil; inputFormat = nil; processors = []
    }
    /// Repair only the output graph. Do not restart the Bluetooth microphone or
    /// write the system's default route, which would retrigger the mode change.
    private func bindOutput() throws {
        resetOutput()
        guard SystemAudio.uid(deviceID) == Self.destinationUID,
              let unit = engine.outputNode.audioUnit else { throw Self.failure(L("enhance_missing")) }
        var device = deviceID
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr, currentOutput() == deviceID else { throw Self.failure("\(L("enhance_failed")) (bind: \(status))") }
        // inputFormat is the client-side format, which can still be the
        // previous Bluetooth route (mono/24 kHz). Read the newly bound device's
        // hardware format, then reconnect the graph with that stereo format.
        let output = engine.outputNode.outputFormat(forBus: 0)
        guard output.sampleRate > 0, output.channelCount == 2,
              let newFormat = AVAudioFormat(standardFormatWithSampleRate: output.sampleRate, channels: 2) else { throw Self.failure(L("enhance_failed") + " (BlackHole format: \(output.sampleRate) Hz, \(output.channelCount) channels)") }
        format = newFormat
        engine.disconnectNodeOutput(player)
        engine.disconnectNodeOutput(engine.mainMixerNode)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)
        try engine.start()
        // Starting can itself deliver a deferred reconfiguration. Never queue audio
        // until the post-start route has also been checked.
        guard currentOutput() == deviceID else {
            resetOutput(); throw Self.failure(L("enhance_failed") + " (output route changed)")
        }
        player.play()
    }
    // Called only on the sample queue; the next buffer uses the new parameters.
    func updateProcessing(gainDB: Float, options: VoiceProcessingOptions) {
        self.gainDB = gainDB; self.voiceOptions = options
    }
    // Bound queued audio to avoid growing latency.
    func consume(_ sample: CMSampleBuffer) {
        outputLevelDB = -160
        let now = ProcessInfo.processInfo.systemUptime
        if error != nil && now < retryAt { return }
        if error != nil || currentOutput() != deviceID || !engine.isRunning {
            do { try bindOutput(); error = nil; failures = 0; retryAt = 0 }
            catch {
                resetOutput()
                failures += 1
                self.error = error.localizedDescription
                retryAt = now + min(8, pow(2, Double(min(failures, 3))))
                return
            }
        }
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let sourceFormat = AVAudioFormat(streamDescription: asbd),
              let source = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(CMSampleBufferGetNumSamples(sample))) else { error = L("enhance_failed") + " (source format)"; return }
        source.frameLength = source.frameCapacity
        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(source.frameLength), into: source.mutableAudioBufferList)
        guard copyStatus == noErr else { error = L("enhance_failed") + " (PCM copy: \(copyStatus))"; return }
        if inputFormat != sourceFormat {
            converter = AVAudioConverter(from: sourceFormat, to: format)
            inputFormat = sourceFormat
            processors = (0..<Int(format.channelCount)).map { _ in VoiceProcessor(sampleRate: format.sampleRate, gainDB: gainDB) }
        }
        guard let converter else { error = L("enhance_failed") + " (converter unavailable)"; return }
        lock.lock(); let full = queued >= 4; lock.unlock()
        if full { return }
        let capacity = AVAudioFrameCount(ceil(Double(source.frameLength) * format.sampleRate / sourceFormat.sampleRate)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, result in
            if supplied { result.pointee = .noDataNow; return nil }
            supplied = true; result.pointee = .haveData; return source
        }
        guard status != .error, conversionError == nil else { error = L("enhance_failed") + " (\(conversionError?.localizedDescription ?? "conversion failed"))"; return }
        guard output.frameLength > 0, let channels = output.floatChannelData else { return }
        for channel in 0..<Int(format.channelCount) {
            processors[channel].process(channels[channel], count: Int(output.frameLength), gainDB: gainDB, options: voiceOptions)
            outputLevelDB = max(outputLevelDB, audioLevelDB(channels[channel], count: Int(output.frameLength)))
        }
        lock.lock(); queued += 1; let ticket = generation; lock.unlock()
        player.scheduleBuffer(output, completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            if self.generation == ticket { self.queued -= 1 }
            self.lock.unlock()
        }
    }
    #if ROUTING_TESTS
    /// Invalidate only this engine's route, with playback stopped. No system route
    /// changes and no test samples may reach the temporary device.
    func invalidateOutputForTesting(_ device: AudioDeviceID) throws {
        resetOutput()
        guard let unit = engine.outputNode.audioUnit else { throw Self.failure("missing output unit") }
        var target = device
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &target, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { throw Self.failure("test route change: \(status)") }
    }
    var isBoundToDestination: Bool { currentOutput() == deviceID && engine.isRunning }
    #endif
    func stop() { resetOutput() }
}

func runEnhancementTests() {
    // Real CoreMedia buffers exercise the formats produced by capture, including
    // negative floating-point zero and one quiet sample in another channel.
    func pcm<T>(_ values: [T], flags: AudioFormatFlags, channels: UInt32 = 1) -> CMSampleBuffer {
        let bytes = MemoryLayout<T>.size
        var format = AudioStreamBasicDescription(mSampleRate: 24000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: flags | kAudioFormatFlagIsPacked, mBytesPerPacket: UInt32(bytes) * channels,
            mFramesPerPacket: 1, mBytesPerFrame: UInt32(bytes) * channels,
            mChannelsPerFrame: channels, mBitsPerChannel: UInt32(bytes * 8), mReserved: 0)
        var description: CMAudioFormatDescription?
        precondition(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &format,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &description) == noErr)
        var block: CMBlockBuffer?
        precondition(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: values.count * bytes, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: values.count * bytes, flags: 0, blockBufferOut: &block) == noErr)
        values.withUnsafeBytes { data in
            precondition(CMBlockBufferReplaceDataBytes(with: data.baseAddress!, blockBuffer: block!,
                offsetIntoDestination: 0, dataLength: data.count) == noErr)
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 24000),
            presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        precondition(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: description, sampleCount: values.count / Int(channels),
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
            sampleSizeArray: nil, sampleBufferOut: &sample) == noErr)
        return sample!
    }
    assert(captureContainsSignal(pcm([Float(0), -0.0], flags: kAudioFormatFlagIsFloat)) == false)
    assert(captureContainsSignal(pcm([Float(0), 1e-12], flags: kAudioFormatFlagIsFloat, channels: 2)) == true)
    assert(captureContainsSignal(pcm([Float.nan, 0], flags: kAudioFormatFlagIsFloat)) == nil)
    assert(captureContainsSignal(pcm([Float.infinity, 0.01], flags: kAudioFormatFlagIsFloat)) == true)
    assert(captureContainsSignal(pcm([Double(0), -0.0], flags: kAudioFormatFlagIsFloat)) == false)
    assert(captureContainsSignal(pcm([Double(0), 1e-15], flags: kAudioFormatFlagIsFloat)) == true)
    assert(captureContainsSignal(pcm([Int16(0), 0], flags: kAudioFormatFlagIsSignedInteger)) == false)
    assert(captureContainsSignal(pcm([Int16(0), -1], flags: kAudioFormatFlagIsSignedInteger)) == true)
    assert(captureContainsSignal(pcm([Int32(0), 0], flags: kAudioFormatFlagIsSignedInteger)) == false)
    assert(captureContainsSignal(pcm([Int32(0), 1], flags: kAudioFormatFlagIsSignedInteger)) == true)
    assert(captureContainsSignal(pcm([UInt8(128), 128], flags: 0)) == nil)
    assert(captureContainsSignal(pcm([Int16(0), 0],
        flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsBigEndian)) == nil)
    print("PASS: initial-zero detection, float/integer PCM, quiet signals, signed zero and unsupported formats")
    assert(enhancedSample(0, gainDB: 12) == 0)
    assert(enhancedSample(.nan, gainDB: 12) == 0)
    let quiet = enhancedSample(0.001, gainDB: 12)
    assert(quiet > 0.0039 && quiet < 0.0041)
    assert(abs(enhancedSample(-0.001, gainDB: 12) + quiet) < 0.000001)
    for gain: Float in [6, 12, 18] {
        var last: Float = -1
        for step in -1000...1000 {
            let output = enhancedSample(Float(step) / 1000, gainDB: gain)
            assert(output.isFinite && abs(output) <= 0.89 && output >= last)
            last = output
        }
    }
    print("PASS: enhancement gain, silence, symmetry, monotonic compression and peak limit")
}
