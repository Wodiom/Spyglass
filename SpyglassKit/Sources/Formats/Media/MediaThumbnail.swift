import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Single decoded frames from video files AVFoundation can't open, for
/// Finder thumbnails and a player's poster.
public enum MediaThumbnail {

    /// A representative frame: about 10% in for long files with a cheap
    /// index (past black openings and title cards), else the first
    /// keyframe. Synchronous, gives up after about 1.5 s; nil when the
    /// file has no video stream this Mac decodes.
    public static func firstFrame(of url: URL, container: MediaContainer, maxPixelSize: Int) -> CGImage? {
        frame(of: url, container: container, maxPixelSize: maxPixelSize, preferInterior: true)
    }

    /// The opening keyframe.
    public static func posterFrame(of url: URL, container: MediaContainer, maxPixelSize: Int) -> CGImage? {
        frame(of: url, container: container, maxPixelSize: maxPixelSize, preferInterior: false)
    }

    private static func frame(of url: URL, container: MediaContainer, maxPixelSize: Int, preferInterior: Bool) -> CGImage? {
        let deadline = monotonicSeconds() + 1.5
        guard let demuxer = try? MediaFile.open(url, container: container) else { return nil }
        for stream in demuxer.info.videoStreams {
            guard case .decodable(let format) = MediaDecoding.prepare(stream) else { continue }
            if preferInterior, demuxer.seeksCheaply, let duration = demuxer.info.duration, duration > 30 {
                if (try? demuxer.seek(to: duration * 0.1)) != nil,
                   let image = decodeFirstKeyframe(demuxer, stream: stream, format: format,
                                                   maxPixelSize: maxPixelSize, deadline: deadline) {
                    return image
                }
                try? demuxer.seek(to: 0)
            }
            return decodeFirstKeyframe(demuxer, stream: stream, format: format, maxPixelSize: maxPixelSize, deadline: deadline)
        }
        return nil
    }

    private static func decodeFirstKeyframe(_ demuxer: MediaDemuxer, stream: MediaStream, format: CMFormatDescription,
                                            maxPixelSize: Int, deadline: TimeInterval) -> CGImage? {
        let size = outputSize(for: stream, format: format, maxPixelSize: maxPixelSize)
        var attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA]
        if let size {
            attributes[kCVPixelBufferWidthKey] = size.width
            attributes[kCVPixelBufferHeightKey] = size.height
        }
        var session: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                           decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
                                           outputCallback: nil, decompressionSessionOut: &session) == noErr,
              let session else { return nil }
        defer { VTDecompressionSessionInvalidate(session) }

        var image: CGImage?
        var sawKeyframe = false
        var fed = 0
        while image == nil, fed < 60, monotonicSeconds() < deadline {
            guard let packet = try? demuxer.nextPacket() else { break }
            guard packet.stream == stream.index else { continue }
            if !sawKeyframe {
                guard packet.isKeyframe else { continue }
                sawKeyframe = true
            }
            guard let sample = MediaDecoding.sampleBuffer(for: packet, format: format) else { continue }
            fed += 1
            VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, buffer, _, _ in
                guard status == noErr, image == nil, let buffer else { return }
                var cgImage: CGImage?
                VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &cgImage)
                image = cgImage
            }
            if image == nil {
                // Decoders that reorder hold the keyframe back; ask for it.
                VTDecompressionSessionFinishDelayedFrames(session)
                VTDecompressionSessionWaitForAsynchronousFrames(session)
            }
        }
        return image
    }

    /// The frame size at most `maxPixelSize` on its long side, keeping the
    /// display aspect ratio; nil to keep the decoder's own size.
    private static func outputSize(for stream: MediaStream, format: CMFormatDescription,
                                   maxPixelSize: Int) -> (width: Int, height: Int)? {
        let dimensions = CMVideoFormatDescriptionGetPresentationDimensions(format, usePixelAspectRatio: true,
                                                                           useCleanAperture: true)
        var width = Double(dimensions.width), height = Double(dimensions.height)
        if width <= 0 || height <= 0 {
            width = Double(stream.width ?? 0)
            height = Double(stream.height ?? 0)
        }
        guard width > 0, height > 0, maxPixelSize > 0 else { return nil }
        let scale = min(1, Double(maxPixelSize) / max(width, height))
        return (max(Int((width * scale).rounded()), 1), max(Int((height * scale).rounded()), 1))
    }
}
