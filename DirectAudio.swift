import AVFoundation
import CoreAudio
import os

/// BlackHole's native stream is packed stereo Float32. The hardware callback
/// may pull a different number of frames from the capture queue's push size.
final class StereoFIFO {
    private final class Block {
        let samples: UnsafeMutablePointer<Float>
        var frames = 0
        init(_ capacity: Int) { samples = .allocate(capacity: capacity * 2) }
        deinit { samples.deallocate() }
    }

    // Ownership transfers in one direction at a time. Both callbacks only
    // try for an immediately available slot. A producer filling the next
    // block cannot prevent the renderer from finishing a previous block.
    // Stopping the device can discard a partially read block or the entire
    // queue. Prime a zero-based semaphore so libdispatch does not require
    // outstanding slots to be returned after the last reader has stopped.
    private let free = DispatchSemaphore(value: 0)
    private let ready = DispatchSemaphore(value: 0)
    private let blocks: [Block]
    private let capacity: Int
    private var write = 0  // sample queue only
    private var read = 0, offset = 0  // hardware callback only
    private let rendered = OSAllocatedUnfairLock(initialState: false)

    init(capacity: Int) {
        self.capacity = capacity
        blocks = (0..<4).map { _ in Block(capacity) }
        for _ in blocks { free.signal() }
    }

    func push(_ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>, frames: Int) -> Bool {
        guard frames > 0, frames <= capacity, free.wait(timeout: .now()) == .success else { return false }
        let block = blocks[write]
        for i in 0..<frames {
            block.samples[2*i] = left[i]
            block.samples[2*i+1] = right[i]
        }
        block.frames = frames
        write = (write+1) % blocks.count
        ready.signal()
        return true
    }

    func pull(_ dest: UnsafeMutablePointer<Float>, frames: Int) {
        _ = rendered.withLockIfAvailable { $0 = true }
        var copied = 0
        while copied < frames {
            if offset == 0 && ready.wait(timeout: .now()) != .success { break }
            let block = blocks[read]
            let count = min(frames - copied, block.frames - offset)
            (dest + 2*copied).update(from: block.samples + 2*offset, count: 2*count)
            offset += count
            copied += count
            if offset == block.frames {
                offset = 0
                read = (read+1) % blocks.count
                free.signal()
            }
        }
        if copied < frames { (dest + 2*copied).update(repeating: 0, count: 2*(frames-copied)) }
    }

    func consumeHeartbeat() -> Bool {
        rendered.withLock { flag in defer { flag = false }; return flag }
    }
}

/// Pinned to the device ID. No default output, mixer, extra input stream or
/// per-buffer player completion. Unsupported device layouts use the old graph.
final class DirectOutput {
    private let device: AudioDeviceID
    private var proc: AudioDeviceIOProcID?
    private let fifo: StereoFIFO
    let format: AVAudioFormat
    private var nextCheck: TimeInterval = 0

    private static func rate(_ id: AudioDeviceID) -> Double? {
        var property = SystemAudio.address(kAudioDevicePropertyStreamFormat)
        property.mScope = kAudioDevicePropertyScopeOutput
        var f = AudioStreamBasicDescription(), size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &f) == noErr,
              f.mFormatID == kAudioFormatLinearPCM, f.mFormatFlags == kAudioFormatFlagsNativeFloatPacked,
              f.mChannelsPerFrame == 2, f.mBytesPerFrame == 8, f.mBitsPerChannel == 32,
              (8000...192000).contains(f.mSampleRate) else { return nil }
        return f.mSampleRate
    }

    init?(_ id: AudioDeviceID) {
        guard SystemAudio.uid(id) == EnhancementRouter.destinationUID, let rate = Self.rate(id),
              let stereo = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else { return nil }
        device = id
        format = stereo
        let ring = StereoFIFO(capacity: Int(rate * 0.2))
        fifo = ring
        guard AudioDeviceCreateIOProcIDWithBlock(&proc, id, nil, { _, _, _, buffers, _ in
            guard buffers.pointee.mNumberBuffers == 1 else { return }
            let out = buffers.pointee.mBuffers
            guard let data = out.mData, out.mNumberChannels == 2 else { return }
            ring.pull(data.assumingMemoryBound(to: Float.self), frames: Int(out.mDataByteSize)/8)
        }) == noErr, let io = proc else { return nil }
        var usage = AudioHardwareIOProcStreamUsage(mIOProc: unsafeBitCast(io, to: UnsafeMutableRawPointer.self),
                                                   mNumberStreams: 1, mStreamIsOn: 0)
        var property = SystemAudio.address(kAudioDevicePropertyIOProcStreamUsage)
        property.mScope = kAudioDevicePropertyScopeInput
        guard AudioObjectSetPropertyData(id, &property, 0, nil, UInt32(MemoryLayout.size(ofValue: usage)), &usage) == noErr,
              AudioDeviceStart(id, io) == noErr else { stop(); return nil }
        nextCheck = ProcessInfo.processInfo.systemUptime + 1
    }
    func healthy(at now: TimeInterval) -> Bool {
        guard proc != nil else { return false }
        guard now >= nextCheck else { return true }
        nextCheck = now + 1
        return fifo.consumeHeartbeat() && Self.rate(device) == format.sampleRate &&
            SystemAudio.uid(device) == EnhancementRouter.destinationUID
    }
    func send(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, mono: Bool, frames: Int) -> Bool {
        fifo.push(channels[0], channels[mono ? 0 : 1], frames: frames)
    }
    func stop() {
        guard let io = proc else { return }
        AudioDeviceStop(device, io)
        AudioDeviceDestroyIOProcID(device, io)
        proc = nil
    }
    deinit { stop() }
}
