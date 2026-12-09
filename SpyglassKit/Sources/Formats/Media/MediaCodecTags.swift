import Foundation

/// Codec names behind Video for Windows FourCCs and WAVE format tags, as
/// used by AVI and by Matroska's `V_MS/VFW/FOURCC` and `A_MS/ACM` tracks.
enum MediaCodecTags {

    static func videoCodec(fourCC: String) -> MediaCodec {
        switch fourCC.uppercased() {
        case "H264", "X264", "AVC1", "DAVC", "VSSH", "AVCB": return .h264
        case "HEVC", "H265", "HEV1", "HVC1", "X265": return .hevc
        case "XVID", "DIVX", "DX50", "FMP4", "MP4V", "3IV2", "M4S2", "DXGM", "BLZ0", "UMP4", "MP4S", "RMP4", "SEDG", "WV1F", "FFDS":
            return .mpeg4Part2
        case "DIV3", "MP43", "DIV4", "DIV5", "DIV6", "MPG4", "MP42", "AP41", "COL1": return .msmpeg4
        case "MJPG", "AVRN", "DMB1", "JPGL", "MJPA": return .mjpeg
        case "MPG1", "PIM1": return .mpeg1Video
        case "MPG2", "MPEG", "MMES", "HDV2": return .mpeg2Video
        case "VP80": return .vp8
        case "VP90": return .vp9
        case "AV01": return .av1
        case "WMV1", "WMV2", "WMV3", "WVC1", "WMVA": return .wmv
        case "FLV1": return .sorensonSpark
        case "VP60", "VP61", "VP62", "VP6F", "VP6A": return .vp6
        case "THEO": return .theora
        case "H263", "U263", "S263", "M263", "I263": return .h263
        case "\0\0\0\0", "DIB ", "RGB ", "RAW ": return .rawVideo
        default: return .unknown
        }
    }

    static func audioCodec(formatTag: Int) -> MediaCodec {
        switch formatTag {
        case 0x0001, 0x0003: return .pcm
        case 0x0002, 0x0011, 0x0061, 0x0064: return .adpcm
        case 0x0006, 0x0007: return .g711
        case 0x0050: return .mp2
        case 0x0055: return .mp3
        case 0x00FF, 0x1600, 0x1601, 0x706D, 0x4143, 0xA106: return .aac
        case 0x0160, 0x0161, 0x0162, 0x0163: return .wma
        case 0x2000: return .ac3
        case 0x2001: return .dts
        case 0xF1AC: return .flac
        case 0x566F: return .vorbis
        case 0x704F: return .opus
        case 0xA109: return .speex
        default: return .unknown
        }
    }

    /// Fills audio fields from a WAVEFORMATEX (or WAVEFORMATEXTENSIBLE)
    /// structure; bytes past it become the extradata.
    static func applyWaveFormat(_ bytes: [UInt8], to stream: inout MediaStream) {
        guard bytes.count >= 16 else { return }
        var tag = bytes.le16(at: 0)
        stream.channels = bytes.le16(at: 2)
        stream.sampleRate = Double(bytes.le32(at: 4))
        stream.bitsPerSample = bytes.le16(at: 14)
        var extra: [UInt8] = []
        if bytes.count >= 18 {
            let size = min(bytes.le16(at: 16), bytes.count - 18)
            extra = Array(bytes[18..<(18 + size)])
        }
        if tag == 0xFFFE, extra.count >= 22 {
            // WAVE_FORMAT_EXTENSIBLE: the real tag starts the SubFormat GUID.
            tag = extra.le16(at: 6)
            if extra.le16(at: 0) > 0 { stream.bitsPerSample = extra.le16(at: 0) }
            extra = []
        }
        stream.codec = audioCodec(formatTag: tag)
        stream.codecTag = String(format: "0x%04X", tag)
        stream.pcmFloat = tag == 0x0003
        stream.extradata = extra
    }
}

// MARK: - AAC

enum AudioSpecificConfig {
    static let sampleRates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

    /// An AudioSpecificConfig for old Matroska tracks that name the AAC
    /// profile in the codec ID (`A_AAC/MPEG4/LC/SBR`) instead of carrying one.
    static func make(codecID: String, sampleRate: Double?, channels: Int?) -> [UInt8]? {
        var objectType = 2
        if codecID.hasSuffix("/MAIN") { objectType = 1 }
        if codecID.hasSuffix("/SSR") { objectType = 3 }
        if codecID.hasSuffix("/LTP") { objectType = 4 }
        return make(objectType: objectType, sampleRate: sampleRate ?? 44100, channels: channels ?? 2)
    }

    static func make(objectType: Int, sampleRate: Double, channels: Int) -> [UInt8]? {
        guard let index = sampleRates.firstIndex(of: sampleRate), (1...7).contains(channels) else { return nil }
        let bits = objectType << 11 | index << 7 | channels << 3
        return [UInt8(bits >> 8), UInt8(bits & 0xFF)]
    }

    /// Sample rate, channel count and object type from a config, for the
    /// info card when the container doesn't say.
    static func parse(_ config: [UInt8]) -> (objectType: Int, sampleRate: Double, channels: Int)? {
        var reader = BitReader(config)
        var objectType = reader.bits(5)
        if objectType == 31 { objectType = 32 + reader.bits(6) }
        let index = reader.bits(4)
        let rate = index == 15 ? Double(reader.bits(24)) : (index < sampleRates.count ? sampleRates[index] : 0)
        let channels = reader.bits(4)
        guard !reader.overrun, rate > 0 else { return nil }
        return (objectType, rate, channels)
    }
}

// MARK: - VP9

struct VP9Colour {
    var matrix: Int?
    var primaries: Int?
    var transfer: Int?
    var fullRange: Bool?
    var bitDepth: Int?
}

enum VP9Config {

    /// A `vpcC` box payload (VP Codec ISO Media File Format Binding, v1)
    /// built from a keyframe's uncompressed header, with Matroska's
    /// Colour element taking precedence where it says something.
    static func vpcC(firstFrame: [UInt8], colour: VP9Colour, width: Int, height: Int) -> [UInt8]? {
        var r = BitReader(firstFrame)
        guard r.bits(2) == 2 else { return nil }
        let profile = r.bit() | r.bit() << 1
        if profile == 3 { r.skip(1) }
        guard r.bit() == 0 else { return nil }          // show_existing_frame
        let isKeyframe = r.bit() == 0
        r.skip(2)                                        // show_frame, error_resilient_mode
        var bitDepth = 8
        var colorSpace = 0
        var fullRange = false
        var subsamplingX = 1, subsamplingY = 1
        if isKeyframe {
            guard r.bits(24) == 0x498342 else { return nil }
            if profile >= 2 { bitDepth = r.bit() == 1 ? 12 : 10 }
            colorSpace = r.bits(3)
            if colorSpace != 7 {
                fullRange = r.bit() == 1
                if profile == 1 || profile == 3 {
                    subsamplingX = r.bit()
                    subsamplingY = r.bit()
                }
            } else {
                fullRange = true
                subsamplingX = 0
                subsamplingY = 0
            }
        }
        guard !r.overrun else { return nil }

        let chroma: Int
        switch (subsamplingX, subsamplingY) {
        case (1, 1): chroma = 1
        case (1, 0): chroma = 2
        default: chroma = 3
        }
        var primaries = 2, transfer = 2, matrix = 2
        switch colorSpace {
        case 1, 3: (primaries, transfer, matrix) = (6, 6, 6)
        case 2: (primaries, transfer, matrix) = (1, 1, 1)
        case 4: (primaries, transfer, matrix) = (7, 7, 7)
        case 5: (primaries, transfer, matrix) = (9, 14, 9)
        case 7: (primaries, transfer, matrix) = (1, 13, 0)
        default: break
        }
        if let value = colour.primaries, value != 2 { primaries = value }
        if let value = colour.transfer, value != 2 { transfer = value }
        if let value = colour.matrix, value != 2 { matrix = value }
        if let value = colour.fullRange { fullRange = value }
        if let value = colour.bitDepth, [8, 10, 12].contains(value) { bitDepth = value }

        return [1, 0, 0, 0,
                UInt8(profile), UInt8(level(width: width, height: height)),
                UInt8(bitDepth << 4 | chroma << 1 | (fullRange ? 1 : 0)),
                UInt8(primaries), UInt8(transfer), UInt8(matrix),
                0, 0]
    }

    /// The VP9 level for a picture size, assuming common frame rates.
    private static func level(width: Int, height: Int) -> Int {
        let samples = width * height
        switch samples {
        case ...36_864: return 10
        case ...73_728: return 11
        case ...122_880: return 20
        case ...245_760: return 21
        case ...552_960: return 30
        case ...983_040: return 31
        case ...2_228_224: return 41
        case ...8_912_896: return 51
        default: return 61
        }
    }
}
