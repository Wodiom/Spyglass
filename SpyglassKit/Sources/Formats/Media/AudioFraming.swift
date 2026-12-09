import Foundation

/// Splits byte streams of self-delimiting audio frames (MPEG audio, AC-3,
/// E-AC-3, ADTS AAC) into whole frames. AVI stores these as arbitrary
/// chunks that can end mid-frame, so a partial frame waits for the next
/// chunk.
struct AudioFramer {
    enum Format { case mpeg, ac3, adts }

    struct Frame {
        var length: Int
        /// Bytes at the start of the frame that aren't payload (ADTS headers).
        var headerLength: Int
        var samples: Int
        var sampleRate: Double
        var channels: Int
    }

    struct Output {
        var data: [UInt8]
        var sizes: [Int]
        var samples: Int
    }

    let format: Format
    private var carry: [UInt8] = []

    init(format: Format) { self.format = format }

    mutating func reset() { carry.removeAll() }

    /// Bytes of an unfinished frame waiting for the next chunk.
    var pendingBytes: Int { carry.count }

    /// Whole frames from `chunk` plus whatever was left over before it.
    mutating func push(_ chunk: [UInt8]) -> Output {
        var bytes = carry.isEmpty ? chunk : carry + chunk
        carry.removeAll()
        var output = Output(data: [], sizes: [], samples: 0)
        var offset = 0
        while offset + 7 <= bytes.count {
            guard let frame = Self.frame(bytes, at: offset, format: format) else {
                offset += 1
                continue
            }
            guard offset + frame.length <= bytes.count else { break }
            output.data += bytes[(offset + frame.headerLength)..<(offset + frame.length)]
            output.sizes.append(frame.length - frame.headerLength)
            output.samples += frame.samples
            offset += frame.length
        }
        if offset < bytes.count {
            bytes.removeFirst(offset)
            // A run of garbage never turns into a frame; don't hoard it.
            carry = bytes.count <= 8192 ? bytes : []
        }
        return output
    }

    static func frame(_ bytes: [UInt8], at offset: Int, format: Format) -> Frame? {
        guard offset + 7 <= bytes.count else { return nil }
        switch format {
        case .mpeg: return mpegFrame(bytes, at: offset)
        case .ac3: return ac3Frame(bytes, at: offset)
        case .adts: return adtsFrame(bytes, at: offset)
        }
    }

    // MARK: MPEG audio (ISO 11172-3 / 13818-3)

    private static let bitrates: [[Int]] = [
        [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],   // V1 L1
        [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],      // V1 L2
        [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],       // V1 L3
        [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],      // V2 L1
        [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],           // V2 L2/L3
    ]

    static func mpegFrame(_ bytes: [UInt8], at offset: Int) -> Frame? {
        guard bytes[offset] == 0xFF, bytes[offset + 1] & 0xE0 == 0xE0 else { return nil }
        let version = Int(bytes[offset + 1] >> 3) & 3          // 0: 2.5, 2: 2, 3: 1
        let layer = 4 - (Int(bytes[offset + 1] >> 1) & 3)      // 1...3
        let bitrateIndex = Int(bytes[offset + 2] >> 4)
        let rateIndex = Int(bytes[offset + 2] >> 2) & 3
        let padding = Int(bytes[offset + 2] >> 1) & 1
        guard version != 1, layer != 4, bitrateIndex != 0, bitrateIndex != 15, rateIndex != 3 else { return nil }
        let baseRates = [44100, 48000, 32000]
        let sampleRate = baseRates[rateIndex] >> (version == 3 ? 0 : version == 2 ? 1 : 2)
        let table = version == 3 ? layer - 1 : (layer == 1 ? 3 : 4)
        let bitrate = bitrates[table][bitrateIndex] * 1000
        let length: Int
        let samples: Int
        switch layer {
        case 1:
            length = (12 * bitrate / sampleRate + padding) * 4
            samples = 384
        case 2:
            length = 144 * bitrate / sampleRate + padding
            samples = 1152
        default:
            let perFrame = version == 3 ? 144 : 72
            length = perFrame * bitrate / sampleRate + padding
            samples = version == 3 ? 1152 : 576
        }
        let channels = bytes[offset + 3] >> 6 == 3 ? 1 : 2
        guard length > 4 else { return nil }
        return Frame(length: length, headerLength: 0, samples: samples, sampleRate: Double(sampleRate), channels: channels)
    }

    // MARK: AC-3 and E-AC-3 (ATSC A/52)

    private static let ac3FrameWords: [[Int]] = [
        [64, 69, 96], [64, 70, 96], [80, 87, 120], [80, 88, 120], [96, 104, 144], [96, 105, 144],
        [112, 121, 168], [112, 122, 168], [128, 139, 192], [128, 140, 192], [160, 174, 240], [160, 175, 240],
        [192, 208, 288], [192, 209, 288], [224, 243, 336], [224, 244, 336], [256, 278, 384], [256, 279, 384],
        [320, 348, 480], [320, 349, 480], [384, 417, 576], [384, 418, 576], [448, 487, 672], [448, 488, 672],
        [512, 557, 768], [512, 558, 768], [640, 696, 960], [640, 697, 960], [768, 835, 1152], [768, 836, 1152],
        [896, 975, 1344], [896, 976, 1344], [1024, 1114, 1536], [1024, 1115, 1536], [1152, 1253, 1728],
        [1152, 1254, 1728], [1280, 1393, 1920], [1280, 1394, 1920],
    ]

    static func ac3Frame(_ bytes: [UInt8], at offset: Int) -> Frame? {
        guard bytes[offset] == 0x0B, bytes[offset + 1] == 0x77 else { return nil }
        let bsid = Int(bytes[offset + 5] >> 3)
        let rates: [Double] = [48000, 44100, 32000]
        if bsid <= 10 {
            let fscod = Int(bytes[offset + 4] >> 6)
            let frmsizecod = Int(bytes[offset + 4] & 0x3F)
            guard fscod < 3, frmsizecod < ac3FrameWords.count else { return nil }
            let acmod = Int(bytes[offset + 6] >> 5)
            return Frame(length: ac3FrameWords[frmsizecod][fscod] * 2, headerLength: 0, samples: 1536,
                         sampleRate: rates[fscod], channels: [2, 1, 2, 3, 3, 4, 4, 5][acmod])
        }
        guard bsid <= 16 else { return nil }
        let frameSize = (Int(bytes[offset + 2] & 0x07) << 8 | Int(bytes[offset + 3])) + 1
        let fscod = Int(bytes[offset + 4] >> 6)
        var blocks = 6
        var rate: Double
        if fscod == 3 {
            let fscod2 = Int(bytes[offset + 4] >> 4) & 3
            guard fscod2 < 3 else { return nil }
            rate = rates[fscod2] / 2
        } else {
            rate = rates[fscod]
            blocks = [1, 2, 3, 6][Int(bytes[offset + 4] >> 4) & 3]
        }
        let acmod = Int(bytes[offset + 4] >> 1) & 7
        return Frame(length: frameSize * 2, headerLength: 0, samples: blocks * 256,
                     sampleRate: rate, channels: [2, 1, 2, 3, 3, 4, 4, 5][acmod])
    }

    // MARK: ADTS (ISO 14496-3 1.A.2)

    static func adtsFrame(_ bytes: [UInt8], at offset: Int) -> Frame? {
        guard bytes[offset] == 0xFF, bytes[offset + 1] & 0xF6 == 0xF0 else { return nil }
        let protectionAbsent = bytes[offset + 1] & 1 == 1
        let rateIndex = Int(bytes[offset + 2] >> 2) & 0xF
        guard rateIndex < AudioSpecificConfig.sampleRates.count else { return nil }
        let channels = Int(bytes[offset + 2] & 1) << 2 | Int(bytes[offset + 3] >> 6)
        let length = Int(bytes[offset + 3] & 3) << 11 | Int(bytes[offset + 4]) << 3 | Int(bytes[offset + 5] >> 5)
        let blocks = Int(bytes[offset + 6] & 3) + 1
        let headerLength = protectionAbsent ? 7 : 9
        guard length > headerLength else { return nil }
        return Frame(length: length, headerLength: headerLength, samples: 1024 * blocks,
                     sampleRate: AudioSpecificConfig.sampleRates[rateIndex], channels: channels)
    }

    /// The AudioSpecificConfig an ADTS header implies.
    static func adtsConfig(_ bytes: [UInt8], at offset: Int) -> [UInt8]? {
        guard let frame = adtsFrame(bytes, at: offset) else { return nil }
        let objectType = Int(bytes[offset + 2] >> 6) + 1
        return AudioSpecificConfig.make(objectType: objectType, sampleRate: frame.sampleRate, channels: max(frame.channels, 1))
    }
}

/// Samples per Opus packet, from its TOC byte (RFC 6716, 3.1).
enum OpusPacket {
    static func samples(_ packet: ArraySlice<UInt8>) -> Int? {
        guard let toc = packet.first else { return nil }
        let config = Int(toc >> 3)
        let frameSamples: Int
        switch config {
        case 0...11: frameSamples = [480, 960, 1920, 2880][config % 4]
        case 12...15: frameSamples = [480, 960][config % 2]
        default: frameSamples = [120, 240, 480, 960][config % 4]
        }
        let frames: Int
        switch toc & 3 {
        case 0: frames = 1
        case 1, 2: frames = 2
        default:
            guard packet.count > 1 else { return nil }
            frames = Int(packet[packet.startIndex + 1] & 0x3F)
        }
        return frameSamples * frames
    }
}
