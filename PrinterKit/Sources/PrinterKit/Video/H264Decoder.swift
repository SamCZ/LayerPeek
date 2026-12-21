import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Decodes H.264 access units with the system's decoder (VideoToolbox) into pixel buffers.
/// Not thread safe: use it from one queue.
public final class H264Decoder {
    /// Called from `decode` (same thread) with every decoded picture.
    public var output: ((CVPixelBuffer, CMTime) -> Void)?

    public private(set) var decodedFrames = 0
    /// Pictures left out: damaged in transit, or arrived before the first key frame.
    public private(set) var skippedFrames = 0
    public private(set) var failedFrames = 0
    public private(set) var width = 0
    public private(set) var height = 0

    private var sps: Data?
    private var pps: Data?
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var needsKeyframe = true
    /// Whether the decoder in use is the device's video chip. See `decode` on why that matters.
    public private(set) var usesHardware = false

    public init() {}

    deinit {
        invalidateSession()
    }

    /// SPS and PPS known ahead of the stream (from the SDP). Cameras that send none there send them in
    /// the stream, in front of every key frame.
    public func setParameterSets(_ sets: [Data]) {
        for set in sets {
            take(parameterSet: set)
        }
    }

    public enum Outcome: Sendable {
        /// A picture came out.
        case decoded
        /// Held back until a key frame arrives (at the start, or after the decoder lost its footing).
        case waiting
        /// Lost: damaged in transit, or the decoder could not make a picture of it.
        case dropped
        /// It held no picture (parameter sets only, for instance).
        case nothing
    }

    @discardableResult
    public func decode(_ unit: H264AccessUnit, clockRate: Int) -> Outcome {
        var slices: [Data] = []
        for nal in unit.nalUnits {
            guard let header = nal.first else { continue }
            switch header & 0x1F {
            case 7, 8: take(parameterSet: nal)
            case 1, 5: slices.append(nal)
            default: break
            }
        }
        if unit.isDamaged {
            // Left out. What happens to the pictures after it, which build on it, depends on the decoder.
            // The video chip of a phone or Mac carries on from the last picture it has - in front of a
            // printer, where little moves, that is next to perfect, and the next key frame (every two
            // seconds) sets right what is not. The decoder in software (the iOS Simulator has no other)
            // paints such pictures green instead, so with it the last good picture stays up until the next
            // key frame.
            skippedFrames += 1
            let wasWaiting = needsKeyframe
            if !usesHardware { needsKeyframe = true }
            return wasWaiting ? .waiting : .dropped
        }
        guard !slices.isEmpty else { return .nothing }
        if format == nil, !makeFormat() {
            skippedFrames += 1
            return .waiting
        }
        if session == nil {
            guard makeSession() else {
                failedFrames += 1
                return .dropped
            }
            needsKeyframe = true
        }
        if needsKeyframe, !unit.isKeyframe {
            skippedFrames += 1
            return .waiting
        }
        guard let session, let format, let sample = H264Decoder.makeSample(slices: slices, format: format, timestamp: unit.rtpTimestamp, clockRate: clockRate) else {
            failedFrames += 1
            return .dropped
        }

        var info = VTDecodeInfoFlags()
        var outcome = Outcome.dropped
        var answered = false
        // No flags: decoded before this returns, the handler runs on this thread.
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: &info) { [weak self] status, _, image, time, _ in
            guard let self else { return }
            answered = true
            if status == noErr, let image {
                self.decodedFrames += 1
                self.needsKeyframe = false
                outcome = .decoded
                self.output?(image, time)
            } else {
                self.failedFrames += 1
                self.needsKeyframe = true
            }
        }
        if status != noErr {
            if !answered { failedFrames += 1 }
            needsKeyframe = true
            if status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr {
                invalidateSession() // (the system takes sessions away while an app is in the background)
            }
        }
        return outcome
    }

    /// Lets go of the decoder; the next key frame starts a new one.
    public func invalidateSession() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        needsKeyframe = true
    }

    private func take(parameterSet: Data) {
        guard let header = parameterSet.first else { return }
        switch header & 0x1F {
        case 7 where parameterSet != sps:
            sps = parameterSet
            format = nil
        case 8 where parameterSet != pps:
            pps = parameterSet
            format = nil
        default:
            break
        }
    }

    private func makeFormat() -> Bool {
        guard let sps, let pps else { return false }
        var description: CMFormatDescription?
        let status = sps.withUnsafeBytes { (spsBytes: UnsafeRawBufferPointer) -> OSStatus in
            pps.withUnsafeBytes { (ppsBytes: UnsafeRawBufferPointer) -> OSStatus in
                guard let spsBase = spsBytes.bindMemory(to: UInt8.self).baseAddress, let ppsBase = ppsBytes.bindMemory(to: UInt8.self).baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers = [spsBase, ppsBase]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers,
                                                                           parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        guard status == noErr, let description else { return false }
        let size = CMVideoFormatDescriptionGetDimensions(description)
        width = Int(size.width)
        height = Int(size.height)
        if let session, !VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: description) {
            invalidateSession()
        }
        format = description
        return true
    }

    private func makeSession() -> Bool {
        guard let format else { return false }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: nil,
                                                  imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &created)
        guard status == noErr, let created else { return false }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        var hardware: CFBoolean?
        let asked = withUnsafeMutablePointer(to: &hardware) {
            VTSessionCopyProperty(created, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: kCFAllocatorDefault, valueOut: $0)
        }
        usesHardware = asked == noErr && hardware.map { CFBooleanGetValue($0) } == true
        session = created
        return true
    }

    /// The slices of one picture as the decoder wants them: each behind its length in four bytes.
    private static func makeSample(slices: [Data], format: CMVideoFormatDescription, timestamp: UInt32, clockRate: Int) -> CMSampleBuffer? {
        var bytes = Data(capacity: slices.reduce(0) { $0 + $1.count + 4 })
        for slice in slices {
            var length = UInt32(slice.count).bigEndian
            withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
            bytes.append(slice)
        }
        let count = bytes.count

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count, blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: count, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == kCMBlockBufferNoErr, let block else { return nil }
        let copied = bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: count)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(timestamp), timescale: CMTimeScale(max(clockRate, 1))),
                                        decodeTimeStamp: .invalid)
        var size = count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                                        sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }
}
