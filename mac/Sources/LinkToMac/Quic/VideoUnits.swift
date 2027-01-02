import CoreMedia
import Foundation
import VideoToolbox

/// From the bytes of an Android encoder to what macOS shows (QUIC plan, stage 3.6). Android writes Annex-B: units behind a start code, and before every
/// key frame the parameter sets that describe the picture. macOS wants the parameter sets in a format description, and the units behind their length.
enum VideoUnits {
    struct Parsed: Equatable {
        /// SPS, PPS (HEVC: VPS, SPS, PPS). Empty for everything but a key frame.
        var parameterSets: [Data]
        /// The other units, each behind four bytes of length.
        var picture: Data
    }

    static func parse(_ annexB: Data, codec: VideoCodec) -> Parsed {
        var parsed = Parsed(parameterSets: [], picture: Data(capacity: annexB.count + 16))
        for range in units(in: annexB) {
            switch kind(annexB[range.lowerBound], codec) {
            case .parameterSet: parsed.parameterSets.append(annexB.subdata(in: range))
            case .delimiter: break
            case .picture:
                withUnsafeBytes(of: UInt32(range.count).bigEndian) { parsed.picture.append(contentsOf: $0) }
                parsed.picture.append(annexB[range])
            }
        }
        return parsed
    }

    private enum Kind { case parameterSet, delimiter, picture }

    private static func kind(_ first: UInt8, _ codec: VideoCodec) -> Kind {
        switch codec {
        case .h264:
            switch first & 0x1F { case 7, 8: .parameterSet; case 9: .delimiter; default: .picture }
        case .hevc:
            switch (first >> 1) & 0x3F { case 32, 33, 34: .parameterSet; case 35: .delimiter; default: .picture }
        }
    }

    /// Where the units are, without their start codes (`00 00 01`; a fourth zero in front belongs to none).
    static func units(in data: Data) -> [Range<Data.Index>] {
        var found: [Range<Data.Index>] = []
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let count = bytes.count
            var begin: Int?, i = 0
            func close(_ end: Int) {
                guard let from = begin else { return }
                var end = end
                while end > from, bytes[end - 1] == 0 { end -= 1 }   // zeros behind a unit are padding
                if end > from { found.append(data.startIndex + from ..< data.startIndex + end) }
            }
            while i + 2 < count {
                // Two steps at a time: a start code has its 01 behind two zeros.
                if bytes[i + 2] > 1 { i += 3; continue }
                if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                    close(i)
                    begin = i + 3
                    i += 3
                } else { i += 1 }
            }
            close(count)
        }
        return found
    }

    /// Nil when the parameter sets are incomplete or make no sense.
    static func format(_ sets: [Data], codec: VideoCodec) -> CMVideoFormatDescription? {
        guard sets.count >= (codec == .h264 ? 2 : 3) else { return nil }
        // The pointers must all be valid during one call: one buffer for all.
        let joined = sets.reduce(Data(), +), sizes = sets.map(\.count)
        var format: CMFormatDescription?
        let status = joined.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> OSStatus in
            guard let base = bytes.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            var offset = 0
            let pointers = sizes.map { size in defer { offset += size }; return base + offset }
            switch codec {
            case .h264:
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                                                                          parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            case .hevc:
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                                                                          parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
            }
        }
        return status == noErr ? format : nil
    }

    /// One frame for a decoder. Shown at `at` (seconds of the host clock), or as soon as it is decoded when that is nil, whatever its own time says.
    static func sample(_ picture: Data, _ format: CMVideoFormatDescription, ptsUs: UInt64, at: Double? = nil) -> CMSampleBuffer? {
        guard !picture.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: picture.count, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: picture.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block,
              picture.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: picture.count) }) == noErr
        else { return nil }
        let time = at.map { CMTime(seconds: $0, preferredTimescale: 1_000_000_000) } ?? CMTime(value: CMTimeValue(clamping: ptsUs), timescale: 1_000_000)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var size = picture.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                                        sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if at == nil, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    /// A key frame as a picture: what "copy the screen" puts on the clipboard.
    static func still(_ frame: VideoFrame) -> CGImage? {
        var image: CGImage?
        if let buffer = decoded(frame) { VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) }
        return image
    }

    /// A key frame decoded by itself, beside what is being shown.
    static func decoded(_ frame: VideoFrame) -> CVPixelBuffer? {
        guard let codec = frame.picture?.codec else { return nil }
        let parsed = parse(frame.data, codec: codec)
        guard let format = format(parsed.parameterSets, codec: codec), let sample = sample(parsed.picture, format, ptsUs: frame.ptsUs) else { return nil }
        var session: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: nil,
                                           outputCallback: nil, decompressionSessionOut: &session) == noErr, let session else { return nil }
        defer { VTDecompressionSessionInvalidate(session) }
        nonisolated(unsafe) var picture: CVPixelBuffer?
        // Without the asynchronous flag the handler has run when the call returns.
        VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, buffer, _, _ in
            if status == noErr { picture = buffer }
        }
        return picture
    }
}
