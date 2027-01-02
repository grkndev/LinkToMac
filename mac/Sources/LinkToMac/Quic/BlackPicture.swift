import CoreVideo
import Foundation
import VideoToolbox

/// Whether a picture of the phone's screen is black all over (QUIC plan, stage 3.7). Apps that may not be captured, such as banking apps, arrive like
/// that, and the phone cannot know it. The bars at the top and bottom belong to Android and stay visible, so they do not count.
final class BlackPicture {
    static let width = 48, height = 96
    /// The part at the top and at the bottom that is left out, for either way of holding the phone.
    private static let bars = 0.08
    /// Black in the video, and the little that the encoder adds to it.
    private static let darkest: UInt8 = 12
    private static let share = 0.995

    private var transfer: VTPixelTransferSession?
    private var small: CVPixelBuffer?

    /// `luma`: `width` × `height` values from the top left, each the mean of its part of the picture, so that thin white letters count as well.
    static func isBlack(_ luma: [UInt8], width: Int = width, height: Int = height) -> Bool {
        let skip = Int((Double(height) * bars).rounded(.up)), part = luma[(skip * width) ..< ((height - skip) * width)]
        return Double(part.filter { $0 <= darkest }.count) >= share * Double(part.count)
    }

    /// nil: it cannot be read.
    func judge(_ picture: CVPixelBuffer) -> Bool? {
        if transfer == nil {
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
            if let transfer { VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal) }
            CVPixelBufferCreate(nil, Self.width, Self.height, kCVPixelFormatType_32BGRA, nil, &small)
        }
        guard let transfer, let small, VTPixelTransferSessionTransferImage(transfer, from: picture, to: small) == noErr else { return nil }
        CVPixelBufferLockBaseAddress(small, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(small, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(small)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let row = CVPixelBufferGetBytesPerRow(small)
        var luma: [UInt8] = []
        luma.reserveCapacity(Self.width * Self.height)
        for y in 0 ..< Self.height {
            for x in 0 ..< Self.width {
                let pixel = base + y * row + x * 4
                luma.append(max(pixel[0], pixel[1], pixel[2]))   // a deep blue is no black
            }
        }
        return Self.isBlack(luma)
    }
}
