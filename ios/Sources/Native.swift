import AVFoundation
import UIKit

/// Shows H.264 pictures with the system decoder as soon as they arrive.
final class PictureView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    private var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    private var format: CMVideoFormatDescription?
    private var sps = Data()
    private var pps = Data()
    private var started = false
    private(set) var shown = 0

    func reset(_ sets: [Data] = []) {
        display.videoGravity = .resizeAspect
        display.flushAndRemoveImage()
        format = nil
        sps = Data()
        pps = Data()
        started = false
        shown = 0
        sets.forEach(learn)
    }

    private func learn(_ unit: Data) {
        guard let head = unit.first else { return }
        if head & 31 == 7, unit != sps { sps = unit; format = nil }
        if head & 31 == 8, unit != pps { pps = unit; format = nil }
    }

    func show(_ units: [Data]) {
        units.forEach(learn)
        let slices = units.filter { (1...5).contains($0[0] & 31) }
        guard !slices.isEmpty, !sps.isEmpty, !pps.isEmpty else { return }
        if display.status == .failed { display.flush(); started = false }
        if slices.contains(where: { $0[0] & 31 == 5 }) { started = true }
        guard started else { return }                   // wait for a complete picture
        if format == nil {
            sps.withUnsafeBytes { s in
                pps.withUnsafeBytes { p in
                    let sets = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
                    _ = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: nil, parameterSetCount: 2, parameterSetPointers: sets,
                        parameterSetSizes: [s.count, p.count], nalUnitHeaderLength: 4, formatDescriptionOut: &format)
                }
            }
        }
        guard let format else { return }
        var bytes = Data()
        for unit in slices {
            withUnsafeBytes(of: UInt32(unit.count).bigEndian) { bytes.append(contentsOf: $0) }
            bytes += unit
        }
        var block: CMBlockBuffer?
        var sample: CMSampleBuffer?
        var size = bytes.count
        guard CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil,
                offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block,
              bytes.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) }) == noErr,
              CMSampleBufferCreateReady(
                allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
                sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            list.first?[kCMSampleAttachmentKey_DisplayImmediately as NSString] = true
        }
        display.enqueue(sample)
        shown += 1
    }
}

/// Plays the car's 8 kHz G.711 sound.
final class Speaker {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
    private var queued = 0
    private var on = false

    func set(_ enabled: Bool) {
        guard enabled != on else { return }
        on = enabled
        if enabled {
            try? AVAudioSession.sharedInstance().setCategory(.playback, options: .mixWithOthers)
            try? AVAudioSession.sharedInstance().setActive(true)
            if node.engine == nil {
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: format)
            }
            do { try engine.start(); node.play() } catch { on = false }
        } else {
            node.stop()
            engine.stop()
            queued = 0
        }
    }

    func play(_ data: Data, alaw: Bool) {
        // Dropping sound when half a second is waiting keeps it close to live.
        guard on, engine.isRunning, queued < 4000, !data.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count)) else { return }
        buffer.frameLength = buffer.frameCapacity
        for (i, byte) in data.enumerated() { buffer.floatChannelData![0][i] = Float(Self.decode(byte, alaw)) / 32768 }
        queued += data.count
        let count = data.count
        node.scheduleBuffer(buffer) { [weak self] in
            DispatchQueue.main.async { if let self { self.queued = max(0, self.queued - count) } }
        }
    }

    static func decode(_ byte: UInt8, _ alaw: Bool) -> Int {
        let b = Int(alaw ? byte ^ 0x55 : ~byte)
        let exponent = b >> 4 & 7, low = b & 15
        if alaw {
            let value = exponent == 0 ? low << 4 + 8 : (low << 4 + 264) << (exponent - 1)
            return b & 128 != 0 ? value : -value
        }
        let value = (low << 3 + 132) << exponent - 132
        return b & 128 != 0 ? -value : value
    }
}
