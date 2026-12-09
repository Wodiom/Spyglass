import AudioToolbox
import CoreMedia
import Foundation
import VideoToolbox

/// Turns demuxed streams and packets into the CoreMedia objects the
/// system decoders take, and says up front which streams this Mac can't
/// decode.
public enum MediaDecoding {

    /// Whether a stream can be decoded here, and if so the format
    /// description its sample buffers use.
    public enum Preparation {
        case decodable(CMFormatDescription)
        case undecodable
    }

    /// Builds the stream's format description and checks a decoder
    /// accepts it. Cheap (no frames are decoded); safe off the main thread.
    public static func prepare(_ stream: MediaStream) -> Preparation {
        switch stream.kind {
        case .video:
            guard let format = videoFormat(for: stream), decoderAccepts(videoFormat: format) else { return .undecodable }
            return .decodable(format)
        case .audio:
            guard let format = audioFormat(for: stream), decoderAccepts(audioFormat: format) else { return .undecodable }
            return .decodable(format)
        case .subtitle, .other:
            return .undecodable
        }
    }

    // MARK: Video

    static func videoFormat(for stream: MediaStream) -> CMFormatDescription? {
        let codecType: CMVideoCodecType
        var atom: String?
        var payload = stream.extradata
        switch stream.codec {
        case .h264:
            guard payload.first == 1 else { return nil }
            codecType = kCMVideoCodecType_H264
            atom = "avcC"
        case .hevc:
            guard payload.first == 1 else { return nil }
            codecType = kCMVideoCodecType_HEVC
            atom = "hvcC"
        case .vp9:
            guard !payload.isEmpty else { return nil }
            VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
            codecType = kCMVideoCodecType_VP9
            atom = "vpcC"
        case .av1:
            guard !payload.isEmpty else { return nil }
            codecType = kCMVideoCodecType_AV1
            atom = "av1C"
        case .mpeg4Part2:
            codecType = kCMVideoCodecType_MPEG4Video
            atom = "esds"
            payload = [0, 0, 0, 0] + esDescriptor(objectType: 0x20, streamType: 4, specificInfo: payload)
        case .mjpeg:
            codecType = kCMVideoCodecType_JPEG_OpenDML
        default:
            return nil
        }
        var extensions: [CFString: Any] = [:]
        if let atom {
            extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = [atom: Data(payload)]
        }
        if let width = stream.width, let height = stream.height,
           let displayWidth = stream.displayWidth, let displayHeight = stream.displayHeight,
           width > 0, height > 0, displayWidth > 0, displayHeight > 0 {
            // Pixel aspect = display aspect / storage aspect.
            extensions[kCMFormatDescriptionExtension_PixelAspectRatio] = [
                kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: displayWidth * height,
                kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: displayHeight * width,
            ]
        }
        var format: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: codecType,
                                                    width: Int32(stream.width ?? 0), height: Int32(stream.height ?? 0),
                                                    extensions: extensions as CFDictionary, formatDescriptionOut: &format)
        return status == noErr ? format : nil
    }

    private static func decoderAccepts(videoFormat format: CMFormatDescription) -> Bool {
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                                  decoderSpecification: nil, imageBufferAttributes: nil,
                                                  outputCallback: nil, decompressionSessionOut: &session)
        if let session { VTDecompressionSessionInvalidate(session) }
        return status == noErr
    }

    /// An MPEG-4 ES_Descriptor (ISO 14496-1 7.2.6.5) around a decoder's
    /// setup bytes: the body of an `esds` box, and CoreAudio's AAC cookie.
    static func esDescriptor(objectType: UInt8, streamType: UInt8, specificInfo: [UInt8]) -> [UInt8] {
        func descriptor(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
            var length = body.count
            var sizeBytes: [UInt8] = [UInt8(length & 0x7F)]
            length >>= 7
            while length > 0 {
                sizeBytes.insert(UInt8(length & 0x7F) | 0x80, at: 0)
                length >>= 7
            }
            return [tag] + sizeBytes + body
        }
        var config: [UInt8] = [objectType, streamType << 2 | 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        if !specificInfo.isEmpty { config += descriptor(0x05, specificInfo) }
        let body: [UInt8] = [0, 1, 0] + descriptor(0x04, config) + descriptor(0x06, [0x02])
        return descriptor(0x03, body)
    }

    // MARK: Audio

    static func audioFormat(for stream: MediaStream) -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription()
        asbd.mSampleRate = stream.sampleRate ?? 0
        asbd.mChannelsPerFrame = UInt32(max(stream.channels ?? 2, 1))
        var cookie: [UInt8] = []
        switch stream.codec {
        case .aac:
            guard !stream.extradata.isEmpty else { return nil }
            cookie = esDescriptor(objectType: 0x40, streamType: 5, specificInfo: stream.extradata)
            asbd.mFormatID = kAudioFormatMPEG4AAC
            asbd.mFramesPerPacket = 1024
            if let config = AudioSpecificConfig.parse(stream.extradata) {
                asbd.mSampleRate = config.sampleRate
                if config.channels > 0 { asbd.mChannelsPerFrame = UInt32(config.channels) }
            }
            if let filled = formatInfo(kAudioFormatMPEG4AAC, cookie: cookie) { asbd = filled }
        case .mp3, .mp2, .mp1:
            asbd.mFormatID = stream.codec == .mp3 ? kAudioFormatMPEGLayer3
                : stream.codec == .mp2 ? kAudioFormatMPEGLayer2 : kAudioFormatMPEGLayer1
            asbd.mFramesPerPacket = stream.codec == .mp1 ? 384 : (stream.codec == .mp3 && asbd.mSampleRate < 32000 ? 576 : 1152)
        case .ac3:
            asbd.mFormatID = kAudioFormatAC3
            asbd.mFramesPerPacket = 1536
        case .eac3:
            asbd.mFormatID = kAudioFormatEnhancedAC3
            asbd.mFramesPerPacket = 1536
        case .flac:
            guard stream.extradata.count >= 38, stream.extradata[0] & 0x7F == 0 else { return nil }
            // CoreAudio's FLAC cookie is a whole `dfLa` box (as AudioFile
            // reports for .flac files): size, type, version and flags, then
            // STREAMINFO marked as the last metadata block.
            var streamInfo = Array(stream.extradata.prefix(38))
            streamInfo[0] = 0x80
            cookie = [0, 0, 0, 50] + Array("dfLa".utf8) + [0, 0, 0, 0] + streamInfo
            let bits = Array(streamInfo[4...])
            asbd.mFormatID = kAudioFormatFLAC
            asbd.mSampleRate = Double(Int(bits[10]) << 12 | Int(bits[11]) << 4 | Int(bits[12]) >> 4)
            asbd.mChannelsPerFrame = UInt32((bits[12] >> 1) & 7) + 1
            asbd.mFramesPerPacket = UInt32(bits.be16(at: 2))
            switch (Int(bits[12] & 1) << 4 | Int(bits[13] >> 4)) + 1 {
            case 16: asbd.mFormatFlags = 1
            case 20: asbd.mFormatFlags = 2
            case 24: asbd.mFormatFlags = 3
            case 32: asbd.mFormatFlags = 4
            default: asbd.mFormatFlags = 0
            }
        case .opus:
            guard stream.extradata.count >= 19 else { return nil }
            cookie = stream.extradata
            guard let filled = firstPlayableFormat(kAudioFormatOpus, cookie: cookie) else { return nil }
            asbd = filled
        case .vorbis:
            guard stream.extradata.count >= 3 else { return nil }
            cookie = stream.extradata
            cookie[0] = 2
            guard let filled = firstPlayableFormat(kAudioFormatVorbisFourCC, cookie: cookie) else { return nil }
            asbd = filled
        case .alac:
            guard !stream.extradata.isEmpty else { return nil }
            cookie = stream.extradata
            guard let filled = formatInfo(kAudioFormatAppleLossless, cookie: cookie) else { return nil }
            asbd = filled
        case .pcm:
            let bits = stream.bitsPerSample ?? 16
            guard [8, 16, 24, 32, 64].contains(bits), asbd.mSampleRate > 0 else { return nil }
            asbd.mFormatID = kAudioFormatLinearPCM
            var flags: AudioFormatFlags = kAudioFormatFlagIsPacked
            if stream.pcmFloat { flags |= kAudioFormatFlagIsFloat } else if bits > 8 { flags |= kAudioFormatFlagIsSignedInteger }
            if stream.pcmBigEndian { flags |= kAudioFormatFlagIsBigEndian }
            asbd.mFormatFlags = flags
            asbd.mBitsPerChannel = UInt32(bits)
            asbd.mFramesPerPacket = 1
            asbd.mBytesPerFrame = UInt32(bits / 8) * asbd.mChannelsPerFrame
            asbd.mBytesPerPacket = asbd.mBytesPerFrame
        default:
            return nil
        }
        guard asbd.mSampleRate > 0 else { return nil }
        var format: CMAudioFormatDescription?
        let status = cookie.withUnsafeBytes { raw in
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                           magicCookieSize: raw.count, magicCookie: raw.count > 0 ? raw.baseAddress : nil,
                                           extensions: nil, formatDescriptionOut: &format)
        }
        return status == noErr ? format : nil
    }

    private static let kAudioFormatVorbisFourCC: AudioFormatID = 0x766F_7262   // 'vorb'

    private static func formatInfo(_ formatID: AudioFormatID, cookie: [UInt8]) -> AudioStreamBasicDescription? {
        var asbd = AudioStreamBasicDescription()
        asbd.mFormatID = formatID
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = cookie.withUnsafeBytes { raw in
            AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, UInt32(raw.count), raw.baseAddress, &size, &asbd)
        }
        return status == noErr && asbd.mSampleRate > 0 ? asbd : nil
    }

    /// For codecs whose cookie describes several layouts (Opus, Vorbis),
    /// the first one this Mac can play, as WebKit does.
    private static func firstPlayableFormat(_ formatID: AudioFormatID, cookie: [UInt8]) -> AudioStreamBasicDescription? {
        cookie.withUnsafeBytes { raw -> AudioStreamBasicDescription? in
            guard let cookieBytes = raw.baseAddress else { return nil }
            var asbdIn = AudioStreamBasicDescription()
            asbdIn.mFormatID = formatID
            var info = AudioFormatInfo(mASBD: asbdIn, mMagicCookie: cookieBytes, mMagicCookieSize: UInt32(raw.count))
            var size: UInt32 = 0
            guard AudioFormatGetPropertyInfo(kAudioFormatProperty_FormatList, UInt32(MemoryLayout<AudioFormatInfo>.size),
                                             &info, &size) == noErr, size > 0 else { return nil }
            var list = [AudioFormatListItem](repeating: AudioFormatListItem(),
                                             count: Int(size) / MemoryLayout<AudioFormatListItem>.size)
            guard AudioFormatGetProperty(kAudioFormatProperty_FormatList, UInt32(MemoryLayout<AudioFormatInfo>.size),
                                         &info, &size, &list) == noErr, !list.isEmpty else { return nil }
            var index: UInt32 = 0
            var indexSize = UInt32(MemoryLayout<UInt32>.size)
            let listSize = UInt32(list.count * MemoryLayout<AudioFormatListItem>.size)
            guard AudioFormatGetProperty(kAudioFormatProperty_FirstPlayableFormatFromList, listSize, &list,
                                         &indexSize, &index) == noErr, Int(index) < list.count else { return nil }
            let asbd = list[Int(index)].mASBD
            return asbd.mSampleRate > 0 ? asbd : nil
        }
    }

    private static func decoderAccepts(audioFormat format: CMAudioFormatDescription) -> Bool {
        guard var source = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return false }
        if source.mFormatID == kAudioFormatLinearPCM { return true }
        var destination = AudioStreamBasicDescription(
            mSampleRate: source.mSampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4 * source.mChannelsPerFrame,
            mFramesPerPacket: 1, mBytesPerFrame: 4 * source.mChannelsPerFrame, mChannelsPerFrame: source.mChannelsPerFrame,
            mBitsPerChannel: 32, mReserved: 0)
        var converter: AudioConverterRef?
        guard AudioConverterNew(&source, &destination, &converter) == noErr, let converter else { return false }
        defer { AudioConverterDispose(converter) }
        var cookieSize = 0
        if let cookie = CMAudioFormatDescriptionGetMagicCookie(format, sizeOut: &cookieSize), cookieSize > 0 {
            return AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie,
                                             UInt32(cookieSize), cookie) == noErr
        }
        return true
    }

    // MARK: Sample buffers

    /// A sample buffer for `packet`, timed in the stream's presentation
    /// timeline. Video samples that aren't keyframes are marked not-sync.
    public static func sampleBuffer(for packet: MediaPacket, format: CMFormatDescription) -> CMSampleBuffer? {
        guard !packet.data.isEmpty, let block = blockBuffer(packet.data) else { return nil }
        var sample: CMSampleBuffer?
        if CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video {
            var timing = CMSampleTimingInfo(duration: packet.duration, presentationTimeStamp: packet.pts,
                                            decodeTimeStamp: .invalid)
            var size = packet.data.count
            guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                            sampleSizeEntryCount: 1, sampleSizeArray: &size,
                                            sampleBufferOut: &sample) == noErr, let sample else { return nil }
            if !packet.isKeyframe, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
               CFArrayGetCount(attachments) > 0 {
                let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            return sample
        }

        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return nil }
        if asbd.mFormatID == kAudioFormatLinearPCM {
            let frameBytes = Int(asbd.mBytesPerFrame)
            guard frameBytes > 0, packet.data.count >= frameBytes else { return nil }
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(asbd.mSampleRate)),
                                            presentationTimeStamp: packet.pts, decodeTimeStamp: .invalid)
            var size = frameBytes
            guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                            sampleCount: packet.data.count / frameBytes, sampleTimingEntryCount: 1,
                                            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
                                            sampleBufferOut: &sample) == noErr else { return nil }
            return sample
        }

        let sizes = packet.frameSizes.isEmpty ? [packet.data.count] : packet.frameSizes
        var descriptions: [AudioStreamPacketDescription] = []
        descriptions.reserveCapacity(sizes.count)
        var offset = 0
        let isOpus = asbd.mFormatID == kAudioFormatOpus
        for size in sizes {
            var frames: UInt32 = 0
            if isOpus, let samples = OpusPacket.samples(packet.data[offset..<(offset + size)]) {
                frames = UInt32(Double(samples) * asbd.mSampleRate / 48000)
            }
            descriptions.append(AudioStreamPacketDescription(mStartOffset: Int64(offset), mVariableFramesInPacket: frames,
                                                             mDataByteSize: UInt32(size)))
            offset += size
        }
        guard offset <= packet.data.count else { return nil }
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block,
                                                                   formatDescription: format, sampleCount: sizes.count,
                                                                   presentationTimeStamp: packet.pts,
                                                                   packetDescriptions: descriptions,
                                                                   sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    private static func blockBuffer(_ bytes: [UInt8]) -> CMBlockBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: bytes.count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let status = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                          dataLength: bytes.count)
        }
        return status == noErr ? block : nil
    }
}
