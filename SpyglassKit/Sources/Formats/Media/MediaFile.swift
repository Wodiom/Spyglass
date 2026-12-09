import CoreMedia
import Foundation

/// What a video or audio file holds, as read from its container headers.
public struct MediaInfo: Sendable {
    public var container: MediaContainer
    /// "Matroska", "WebM", "AVI", "Flash Video".
    public var formatName: String
    /// Seconds; nil when the container doesn't say and it can't be worked out cheaply.
    public var duration: Double?
    public var fileSize: UInt64
    public var title: String?
    public var streams: [MediaStream]

    public var videoStreams: [MediaStream] { streams.filter { $0.kind == .video } }
    public var audioStreams: [MediaStream] { streams.filter { $0.kind == .audio } }
}

public struct MediaStream: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case video, audio, subtitle, other }

    /// Position in `MediaInfo.streams`; packets name their stream by it.
    public var index: Int
    public var kind: Kind
    public var codec: MediaCodec
    /// The container's own name for the codec (`V_MPEG4/ISO/AVC`, `XVID`,
    /// `0x0055`), for codecs this reader doesn't know by name.
    public var codecTag: String
    /// Decoder setup in the form the system decoders take: `avcC`, `hvcC`,
    /// `vpcC` or `av1C` box payloads for video, an AudioSpecificConfig for
    /// AAC, `OpusHead` for Opus, Matroska's laced headers for Vorbis, the
    /// metadata blocks after `fLaC` for FLAC, VOS/VOL headers for MPEG-4
    /// Part 2.
    public var extradata: [UInt8] = []
    public var width: Int?
    public var height: Int?
    /// Display size when the pixels aren't square.
    public var displayWidth: Int?
    public var displayHeight: Int?
    public var frameRate: Double?
    public var sampleRate: Double?
    public var channels: Int?
    public var bitsPerSample: Int?
    /// For PCM: byte order and sample type. 8-bit PCM is always unsigned.
    public var pcmBigEndian = false
    public var pcmFloat = false
    public var language: String?
    public var name: String?
    public var isDefault = false

    public init(index: Int, kind: Kind, codec: MediaCodec, codecTag: String) {
        self.index = index
        self.kind = kind
        self.codec = codec
        self.codecTag = codecTag
    }

    /// The codec's common name, or the container's tag for unknown codecs.
    public var codecName: String {
        codec == .unknown ? codecTag : codec.displayName
    }

    /// The codec profile where it's commonly shown or decides whether the
    /// stream plays: "High", "Main 10", "Advanced Simple", "HE-AAC".
    public var profileName: String? {
        switch codec {
        case .h264:
            guard extradata.count > 1, extradata[0] == 1 else { return nil }
            switch extradata[1] {
            case 66: return "Baseline"
            case 77: return "Main"
            case 88: return "Extended"
            case 100: return "High"
            case 110: return "High 10"
            case 122: return "High 4:2:2"
            case 244: return "High 4:4:4"
            default: return nil
            }
        case .hevc:
            guard extradata.count > 1, extradata[0] == 1 else { return nil }
            switch extradata[1] & 0x1F {
            case 1: return "Main"
            case 2: return "Main 10"
            case 3: return "Main Still Picture"
            case 4: return "Range Extensions"
            default: return nil
            }
        case .vp9:
            return extradata.count > 4 ? "Profile \(extradata[4])" : nil
        case .mpeg4Part2:
            return MPEG4Visual.profileName(config: extradata)
        case .aac:
            switch AudioSpecificConfig.parse(extradata)?.objectType {
            case 1: return "Main"
            case 4: return "LTP"
            case 5: return "HE-AAC"
            case 29: return "HE-AAC v2"
            default: return nil
            }
        default:
            return nil
        }
    }
}

public enum MediaCodec: String, Sendable, Equatable {
    // Video
    case h264, hevc, vp8, vp9, av1, mpeg4Part2, msmpeg4, mpeg1Video, mpeg2Video
    case h263, sorensonSpark, vp6, flashScreen, theora, mjpeg, prores, wmv, rawVideo
    // Audio
    case aac, mp3, mp2, mp1, ac3, eac3, dts, trueHD, flac, opus, vorbis, pcm, alac
    case speex, nellymoser, adpcm, g711, wma
    // Subtitles
    case text, ass, webvtt, pgs, vobsub, dvb
    case unknown

    public var displayName: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        case .vp8: return "VP8"
        case .vp9: return "VP9"
        case .av1: return "AV1"
        case .mpeg4Part2: return "MPEG-4 Part 2"
        case .msmpeg4: return "Microsoft MPEG-4"
        case .mpeg1Video: return "MPEG-1 Video"
        case .mpeg2Video: return "MPEG-2 Video"
        case .h263: return "H.263"
        case .sorensonSpark: return "Sorenson Spark"
        case .vp6: return "On2 VP6"
        case .flashScreen: return "Flash Screen Video"
        case .theora: return "Theora"
        case .mjpeg: return "Motion JPEG"
        case .prores: return "ProRes"
        case .wmv: return "Windows Media Video"
        case .rawVideo: return "Uncompressed video"
        case .aac: return "AAC"
        case .mp3: return "MP3"
        case .mp2: return "MPEG Layer II"
        case .mp1: return "MPEG Layer I"
        case .ac3: return "AC-3"
        case .eac3: return "E-AC-3"
        case .dts: return "DTS"
        case .trueHD: return "Dolby TrueHD"
        case .flac: return "FLAC"
        case .opus: return "Opus"
        case .vorbis: return "Vorbis"
        case .pcm: return "PCM"
        case .alac: return "Apple Lossless"
        case .speex: return "Speex"
        case .nellymoser: return "Nellymoser"
        case .adpcm: return "ADPCM"
        case .g711: return "G.711"
        case .wma: return "Windows Media Audio"
        case .text: return "Text"
        case .ass: return "SubStation Alpha"
        case .webvtt: return "WebVTT"
        case .pgs: return "PGS"
        case .vobsub: return "VobSub"
        case .dvb: return "DVB subtitles"
        case .unknown: return "Unknown"
        }
    }
}

/// One compressed frame, or for audio a run of frames that share a
/// timestamp (Matroska lacing, several MP3 frames in one AVI chunk).
public struct MediaPacket: Sendable {
    public var stream: Int
    public var data: [UInt8]
    public var pts: CMTime
    /// `.invalid` when the container doesn't say.
    public var duration: CMTime
    public var isKeyframe: Bool
    /// Sizes of the frames in `data`, in order, when it holds more than one.
    public var frameSizes: [Int] = []

    public init(stream: Int, data: [UInt8], pts: CMTime, duration: CMTime = .invalid,
                isKeyframe: Bool, frameSizes: [Int] = []) {
        self.stream = stream
        self.data = data
        self.pts = pts
        self.duration = duration
        self.isKeyframe = isKeyframe
        self.frameSizes = frameSizes
    }
}

public enum MediaError: Error, Equatable, CustomStringConvertible {
    case unreadable
    /// Not this container, or a header it can't do without is broken.
    case malformed(String)
    /// The container uses something this reader doesn't handle.
    case unsupported(String)

    public var description: String {
        switch self {
        case .unreadable: return "the file can't be read"
        case .malformed(let why), .unsupported(let why): return why
        }
    }
}

/// Reads packets from one container, in file order. Not thread-safe: use
/// one demuxer from one queue at a time.
public protocol MediaDemuxer: AnyObject {
    var info: MediaInfo { get }
    /// True when `seek` can land without reading through the file (an
    /// index is present, or byte positions can be bisected).
    var seeksCheaply: Bool { get }
    /// The next packet, or nil at the end of the file.
    func nextPacket() throws -> MediaPacket?
    /// Moves so the next packets start at or before `seconds`, on a
    /// keyframe of the main video stream when the container marks one.
    func seek(to seconds: Double) throws
}

public enum MediaFile {

    /// Opens `url` with the demuxer its first bytes call for, falling back
    /// to `container` when they're inconclusive. Reads only the headers.
    public static func open(_ url: URL, container: MediaContainer) throws -> MediaDemuxer {
        let source = try MediaSource(url: url)
        let head = try source.read(at: 0, count: 12)
        let sniffed: MediaContainer?
        if head.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) {
            sniffed = .matroska
        } else if head.count >= 12, head.starts(with: Array("RIFF".utf8)),
                  Array(head[8..<12]) == Array("AVI ".utf8) || Array(head[8..<12]) == Array("AVIX".utf8) {
            sniffed = .avi
        } else if head.starts(with: Array("FLV".utf8)) {
            sniffed = .flv
        } else {
            sniffed = nil
        }
        switch sniffed ?? container {
        case .matroska: return try MatroskaDemuxer(source: source)
        case .avi: return try AVIDemuxer(source: source)
        case .flv: return try FLVDemuxer(source: source)
        }
    }
}

// MARK: - File access

/// Random-access reads with a read-ahead window, so walking a container
/// element by element doesn't cost a system call per header.
final class MediaSource {
    private let handle: FileHandle
    let size: UInt64
    private var window: [UInt8] = []
    private var windowStart: UInt64 = 0
    private static let windowSize = 256 * 1024

    init(url: URL) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw MediaError.unreadable }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_size >= 0 else { throw MediaError.unreadable }
        self.handle = handle
        self.size = UInt64(info.st_size)
    }

    deinit { try? handle.close() }

    /// Up to `count` bytes from `offset`; fewer at the end of the file.
    func read(at offset: UInt64, count: Int) throws -> [UInt8] {
        guard count > 0, offset < size else { return [] }
        let wanted = Int(min(UInt64(count), size - offset))
        let windowEnd = windowStart + UInt64(window.count)
        if offset >= windowStart, offset + UInt64(wanted) <= windowEnd {
            let start = Int(offset - windowStart)
            return Array(window[start..<(start + wanted)])
        }
        if wanted >= Self.windowSize / 2 { return try pread(at: offset, count: wanted) }
        window = try pread(at: offset, count: Self.windowSize)
        windowStart = offset
        return Array(window[0..<min(wanted, window.count)])
    }

    /// Exactly `count` bytes, or `.malformed` naming what was cut off.
    func readExactly(at offset: UInt64, count: Int, _ what: String) throws -> [UInt8] {
        let bytes = try read(at: offset, count: count)
        guard bytes.count == count else { throw MediaError.malformed("The file ends inside the \(what)") }
        return bytes
    }

    private func pread(at offset: UInt64, count: Int) throws -> [UInt8] {
        let wanted = Int(min(UInt64(count), size - offset))
        let fd = handle.fileDescriptor
        return try [UInt8](unsafeUninitializedCapacity: wanted) { buffer, initialized in
            var done = 0
            while done < wanted {
                let got = Darwin.pread(fd, buffer.baseAddress! + done, wanted - done, off_t(offset) + off_t(done))
                if got < 0 {
                    if errno == EINTR { continue }
                    initialized = done
                    throw MediaError.unreadable
                }
                if got == 0 { break }
                done += got
            }
            initialized = done
        }
    }
}

// MARK: - Byte helpers

extension Array where Element == UInt8 {
    func be16(at: Int) -> Int { Int(self[at]) << 8 | Int(self[at + 1]) }
    func be24(at: Int) -> Int { Int(self[at]) << 16 | Int(self[at + 1]) << 8 | Int(self[at + 2]) }
    func be32(at: Int) -> UInt32 {
        UInt32(self[at]) << 24 | UInt32(self[at + 1]) << 16 | UInt32(self[at + 2]) << 8 | UInt32(self[at + 3])
    }
    func le16(at: Int) -> Int { Int(self[at]) | Int(self[at + 1]) << 8 }
    func le32(at: Int) -> UInt32 {
        UInt32(self[at]) | UInt32(self[at + 1]) << 8 | UInt32(self[at + 2]) << 16 | UInt32(self[at + 3]) << 24
    }
    func le64(at: Int) -> UInt64 { UInt64(le32(at: at)) | UInt64(le32(at: at + 4)) << 32 }
    func fourCC(at: Int) -> String {
        String(decoding: self[at..<(at + 4)], as: UTF8.self)
    }
}

/// MSB-first bit reader over codec headers. Reads past the end return
/// zeros and set `overrun`, so callers check once at the end.
struct BitReader {
    private let bytes: [UInt8]
    private(set) var position = 0
    private(set) var overrun = false

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var bitsLeft: Int { bytes.count * 8 - position }

    mutating func bit() -> Int {
        guard position < bytes.count * 8 else { overrun = true; return 0 }
        let value = Int(bytes[position >> 3] >> (7 - UInt8(position & 7))) & 1
        position += 1
        return value
    }

    mutating func bits(_ count: Int) -> Int {
        var value = 0
        for _ in 0..<count { value = value << 1 | bit() }
        return value
    }

    mutating func skip(_ count: Int) { position += count; if position > bytes.count * 8 { overrun = true } }

    /// Exp-Golomb, unsigned (H.264/HEVC `ue(v)`).
    mutating func ue() -> Int {
        var zeros = 0
        while bit() == 0 {
            zeros += 1
            if zeros > 31 || overrun { overrun = true; return 0 }
        }
        return (1 << zeros) - 1 + bits(zeros)
    }

    /// Exp-Golomb, signed (`se(v)`).
    mutating func se() -> Int {
        let code = ue()
        return code & 1 == 1 ? (code + 1) / 2 : -(code / 2)
    }
}

extension CMTime {
    /// Seconds as a CMTime with nanosecond precision.
    static func fromSeconds(_ value: Double) -> CMTime {
        CMTime(value: Int64((value * 1_000_000_000).rounded()), timescale: 1_000_000_000)
    }
}
