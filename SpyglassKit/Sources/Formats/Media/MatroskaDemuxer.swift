import CoreMedia
import Foundation

/// Matroska and WebM (`.mkv`, `.mk3d`, `.mka`, `.webm`): EBML elements,
/// clusters of SimpleBlocks and BlockGroups, all three lacing schemes,
/// header-stripping and zlib content encodings. Seeks through Cues, or by
/// bisecting byte positions on Cluster IDs when a file has none.
final class MatroskaDemuxer: MediaDemuxer {

    private enum ID {
        static let ebml: UInt32 = 0x1A45DFA3
        static let docType: UInt32 = 0x4282
        static let segment: UInt32 = 0x18538067
        static let seekHead: UInt32 = 0x114D9B74
        static let seek: UInt32 = 0x4DBB
        static let seekID: UInt32 = 0x53AB
        static let seekPosition: UInt32 = 0x53AC
        static let info: UInt32 = 0x1549A966
        static let timestampScale: UInt32 = 0x2AD7B1
        static let duration: UInt32 = 0x4489
        static let title: UInt32 = 0x7BA9
        static let tracks: UInt32 = 0x1654AE6B
        static let trackEntry: UInt32 = 0xAE
        static let trackNumber: UInt32 = 0xD7
        static let trackType: UInt32 = 0x83
        static let flagDefault: UInt32 = 0x88
        static let name: UInt32 = 0x536E
        static let language: UInt32 = 0x22B59C
        static let languageBCP47: UInt32 = 0x22B59D
        static let codecID: UInt32 = 0x86
        static let codecPrivate: UInt32 = 0x63A2
        static let defaultDuration: UInt32 = 0x23E383
        static let video: UInt32 = 0xE0
        static let pixelWidth: UInt32 = 0xB0
        static let pixelHeight: UInt32 = 0xBA
        static let displayWidth: UInt32 = 0x54B0
        static let displayHeight: UInt32 = 0x54BA
        static let displayUnit: UInt32 = 0x54B2
        static let colour: UInt32 = 0x55B0
        static let matrixCoefficients: UInt32 = 0x55B1
        static let bitsPerChannel: UInt32 = 0x55B2
        static let range: UInt32 = 0x55B9
        static let transferCharacteristics: UInt32 = 0x55BA
        static let primaries: UInt32 = 0x55BB
        static let audio: UInt32 = 0xE1
        static let samplingFrequency: UInt32 = 0xB5
        static let outputSamplingFrequency: UInt32 = 0x78B5
        static let channels: UInt32 = 0x9F
        static let bitDepth: UInt32 = 0x6264
        static let contentEncodings: UInt32 = 0x6D80
        static let contentEncoding: UInt32 = 0x6240
        static let contentEncodingType: UInt32 = 0x5033
        static let contentCompression: UInt32 = 0x5034
        static let contentCompAlgo: UInt32 = 0x4254
        static let contentCompSettings: UInt32 = 0x4255
        static let cues: UInt32 = 0x1C53BB6B
        static let cuePoint: UInt32 = 0xBB
        static let cueTime: UInt32 = 0xB3
        static let cueTrackPositions: UInt32 = 0xB7
        static let cueTrack: UInt32 = 0xF7
        static let cueClusterPosition: UInt32 = 0xF1
        static let cluster: UInt32 = 0x1F43B675
        static let timestamp: UInt32 = 0xE7
        static let simpleBlock: UInt32 = 0xA3
        static let blockGroup: UInt32 = 0xA0
        static let block: UInt32 = 0xA1
        static let blockDuration: UInt32 = 0x9B
        static let referenceBlock: UInt32 = 0xFB
        static let crc32: UInt32 = 0xBF
        static let void: UInt32 = 0xEC

        /// IDs that can only appear directly in a Segment; meeting one ends
        /// a cluster of unknown size.
        static let topLevel: Set<UInt32> = [seekHead, info, tracks, cues, cluster, 0x1254C367, 0x1043A770, 0x1941A469]
    }

    private struct Track {
        var stream: Int
        var defaultDuration: Int64?
        /// Header-stripping bytes to put back in front of every frame.
        var strippedHeader: [UInt8] = []
        var zlib = false
        var kind: MediaStream.Kind
    }

    private struct CuePoint {
        var time: Int64
        var clusterPosition: UInt64
    }

    let source: MediaSource
    private(set) var info: MediaInfo
    private var segmentStart: UInt64 = 0
    private var segmentEnd: UInt64 = 0
    /// Nanoseconds per block timestamp tick.
    private var timestampScale: Int64 = 1_000_000
    private var firstCluster: UInt64?
    private var cuesPosition: UInt64?
    private var cuePoints: [CuePoint]?
    private var tracks: [Int: Track] = [:]
    private var mainVideoTrack: Int?

    private var position: UInt64 = 0
    private var clusterEnd: UInt64?
    private var clusterTimestamp: Int64 = 0
    private var pending: [MediaPacket] = []

    var seeksCheaply: Bool { true }

    init(source: MediaSource) throws {
        self.source = source
        info = MediaInfo(container: .matroska, formatName: "Matroska", duration: nil,
                         fileSize: source.size, title: nil, streams: [])
        try readHeaders()
        // Setup may have read into the first cluster; start over cleanly.
        position = firstCluster ?? segmentEnd
        clusterEnd = nil
        pending.removeAll()
    }

    // MARK: Element headers

    private struct Header {
        var id: UInt32
        /// nil for "unknown size" (live streams).
        var size: UInt64?
        var length: Int
        var dataStart: UInt64
    }

    private func header(at offset: UInt64) throws -> Header? {
        let bytes = try source.read(at: offset, count: 12)
        guard let (id, idLength) = Self.elementID(bytes, at: 0),
              let (size, sizeLength) = Self.vint(bytes, at: idLength) else { return nil }
        let length = idLength + sizeLength
        return Header(id: id, size: size, length: length, dataStart: offset + UInt64(length))
    }

    /// An element ID keeps its length marker bits, as the spec writes them.
    static func elementID(_ bytes: [UInt8], at offset: Int) -> (UInt32, Int)? {
        guard offset < bytes.count, bytes[offset] != 0 else { return nil }
        let length = bytes[offset].leadingZeroBitCount + 1
        guard length <= 4, offset + length <= bytes.count else { return nil }
        var value: UInt32 = 0
        for index in 0..<length { value = value << 8 | UInt32(bytes[offset + index]) }
        return (value, length)
    }

    /// A data size; nil value (with a length) means "unknown".
    static func vint(_ bytes: [UInt8], at offset: Int) -> (UInt64?, Int)? {
        guard offset < bytes.count, bytes[offset] != 0 else { return nil }
        let length = bytes[offset].leadingZeroBitCount + 1
        guard offset + length <= bytes.count else { return nil }
        var value = UInt64(bytes[offset]) & (0xFF >> UInt64(length))
        var allOnes = value == (0xFF >> UInt64(length))
        for index in 1..<max(length, 1) {
            value = value << 8 | UInt64(bytes[offset + index])
            if bytes[offset + index] != 0xFF { allOnes = false }
        }
        return (allOnes ? nil : value, length)
    }

    /// The children of an in-memory master element.
    static func children(_ bytes: [UInt8], _ range: Range<Int>) -> [(id: UInt32, range: Range<Int>)] {
        var result: [(UInt32, Range<Int>)] = []
        var offset = range.lowerBound
        while offset < range.upperBound {
            guard let (id, idLength) = elementID(bytes, at: offset),
                  let (size, sizeLength) = vint(bytes, at: offset + idLength) else { break }
            let start = offset + idLength + sizeLength
            let end = size.map { start + Int(clamping: $0) } ?? range.upperBound
            guard end <= range.upperBound, end >= start else { break }
            result.append((id, start..<end))
            offset = end
        }
        return result
    }

    static func uint(_ bytes: [UInt8], _ range: Range<Int>) -> UInt64 {
        bytes[range].prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
    }

    static func float(_ bytes: [UInt8], _ range: Range<Int>) -> Double? {
        switch range.count {
        case 4: return Double(Float(bitPattern: UInt32(uint(bytes, range))))
        case 8: return Double(bitPattern: uint(bytes, range))
        default: return nil
        }
    }

    static func string(_ bytes: [UInt8], _ range: Range<Int>) -> String {
        String(decoding: bytes[range].prefix { $0 != 0 }, as: UTF8.self)
    }

    /// Reads a whole level-1 element into memory, refusing oversized ones.
    private func readElement(at offset: UInt64, limit: Int) throws -> (Header, [UInt8])? {
        guard let head = try header(at: offset), let size = head.size, size <= UInt64(limit) else { return nil }
        let bytes = try source.readExactly(at: head.dataStart, count: Int(size), "Matroska headers")
        return (head, bytes)
    }

    // MARK: Headers

    private func readHeaders() throws {
        guard let ebml = try readElement(at: 0, limit: 4096), ebml.0.id == ID.ebml else {
            throw MediaError.malformed("This isn't a Matroska file")
        }
        let ebmlBytes = ebml.1
        for child in Self.children(ebmlBytes, 0..<ebmlBytes.count) where child.id == ID.docType {
            if Self.string(ebmlBytes, child.range) == "webm" { info.formatName = "WebM" }
        }
        let segmentOffset = ebml.0.dataStart + UInt64(ebmlBytes.count)
        guard let segment = try header(at: segmentOffset), segment.id == ID.segment else {
            throw MediaError.malformed("The Matroska segment is missing")
        }
        segmentStart = segment.dataStart
        segmentEnd = min(segment.size.map { segmentStart + $0 } ?? source.size, source.size)

        var seekTargets: [UInt32: UInt64] = [:]
        var sawInfo = false, sawTracks = false
        var offset = segmentStart
        var elementsRead = 0
        while offset < segmentEnd, elementsRead < 256 {
            elementsRead += 1
            guard let head = try header(at: offset) else { break }
            switch head.id {
            case ID.cluster:
                firstCluster = offset
            case ID.seekHead:
                if let (_, bytes) = try readElement(at: offset, limit: 1 << 20) {
                    seekTargets.merge(parseSeekHead(bytes)) { first, _ in first }
                }
            case ID.info:
                if let (_, bytes) = try readElement(at: offset, limit: 1 << 20) { parseInfo(bytes); sawInfo = true }
            case ID.tracks:
                if let (_, bytes) = try readElement(at: offset, limit: 16 << 20) { try parseTracks(bytes); sawTracks = true }
            case ID.cues:
                cuesPosition = offset
            default:
                break
            }
            if firstCluster != nil { break }
            guard let size = head.size else { break }
            offset = head.dataStart + size
        }
        // Some muxers put Tracks or Info after the clusters and point at
        // them from the SeekHead.
        if !sawInfo, let at = seekTargets[ID.info], let (_, bytes) = try readElement(at: at, limit: 1 << 20) {
            parseInfo(bytes)
        }
        if !sawTracks, let at = seekTargets[ID.tracks], let (_, bytes) = try readElement(at: at, limit: 16 << 20) {
            try parseTracks(bytes)
        }
        if cuesPosition == nil, let at = seekTargets[ID.cues] { cuesPosition = at }
        if firstCluster == nil, let at = seekTargets[ID.cluster] { firstCluster = at }
        guard !info.streams.isEmpty else { throw MediaError.malformed("The Matroska file lists no tracks") }

        if info.duration == nil { info.duration = durationFromTail() }
        try completeVP9Setup()
    }

    private func parseSeekHead(_ bytes: [UInt8]) -> [UInt32: UInt64] {
        var targets: [UInt32: UInt64] = [:]
        for seek in Self.children(bytes, 0..<bytes.count) where seek.id == ID.seek {
            var target: UInt32?
            var position: UInt64?
            for field in Self.children(bytes, seek.range) {
                if field.id == ID.seekID { target = UInt32(truncatingIfNeeded: Self.uint(bytes, field.range)) }
                if field.id == ID.seekPosition { position = Self.uint(bytes, field.range) }
            }
            if let target, let position, targets[target] == nil { targets[target] = segmentStart + position }
        }
        return targets
    }

    private func parseInfo(_ bytes: [UInt8]) {
        var duration: Double?
        for field in Self.children(bytes, 0..<bytes.count) {
            switch field.id {
            case ID.timestampScale:
                let scale = Self.uint(bytes, field.range)
                if scale > 0, scale < 1 << 40 { timestampScale = Int64(scale) }
            case ID.duration: duration = Self.float(bytes, field.range)
            case ID.title:
                let title = Self.string(bytes, field.range)
                if !title.isEmpty { info.title = title }
            default: break
            }
        }
        if let duration, duration.isFinite, duration > 0 {
            info.duration = duration * Double(timestampScale) / 1_000_000_000
        }
    }

    private func parseTracks(_ bytes: [UInt8]) throws {
        for entry in Self.children(bytes, 0..<bytes.count) where entry.id == ID.trackEntry {
            var number: Int?
            var type = 0
            var codecID = ""
            var codecPrivate: [UInt8] = []
            var name: String?
            var language = "eng"
            var bcp47: String?
            var isDefault = true
            var defaultDuration: Int64?
            var video: Range<Int>?
            var audio: Range<Int>?
            var encodings: Range<Int>?
            for field in Self.children(bytes, entry.range) {
                switch field.id {
                case ID.trackNumber: number = Int(Self.uint(bytes, field.range))
                case ID.trackType: type = Int(Self.uint(bytes, field.range))
                case ID.codecID: codecID = Self.string(bytes, field.range)
                case ID.codecPrivate: codecPrivate = Array(bytes[field.range])
                case ID.name: name = Self.string(bytes, field.range)
                case ID.language: language = Self.string(bytes, field.range)
                case ID.languageBCP47: bcp47 = Self.string(bytes, field.range)
                case ID.flagDefault: isDefault = Self.uint(bytes, field.range) != 0
                case ID.defaultDuration:
                    let value = Self.uint(bytes, field.range)
                    if value > 0, value < 1 << 40 { defaultDuration = Int64(value) }
                case ID.video: video = field.range
                case ID.audio: audio = field.range
                case ID.contentEncodings: encodings = field.range
                default: break
                }
            }
            guard let number else { continue }

            let kind: MediaStream.Kind
            switch type {
            case 1: kind = .video
            case 2: kind = .audio
            case 0x11: kind = .subtitle
            default: kind = .other
            }
            var stream = MediaStream(index: info.streams.count, kind: kind, codec: .unknown, codecTag: codecID)
            stream.name = name.flatMap { $0.isEmpty ? nil : $0 }
            let lang = bcp47 ?? language
            stream.language = lang == "und" || lang.isEmpty ? nil : lang
            stream.isDefault = isDefault
            Self.identify(codecID: codecID, privateData: codecPrivate, into: &stream)

            if let video {
                var colour = VP9Colour()
                var displayUnit = 0
                for field in Self.children(bytes, video) {
                    let value = Int(clamping: Self.uint(bytes, field.range))
                    switch field.id {
                    case ID.pixelWidth: stream.width = value
                    case ID.pixelHeight: stream.height = value
                    case ID.displayWidth: stream.displayWidth = value
                    case ID.displayHeight: stream.displayHeight = value
                    case ID.displayUnit: displayUnit = value
                    case ID.colour:
                        for c in Self.children(bytes, field.range) {
                            let v = Int(clamping: Self.uint(bytes, c.range))
                            switch c.id {
                            case ID.matrixCoefficients: colour.matrix = v
                            case ID.primaries: colour.primaries = v
                            case ID.transferCharacteristics: colour.transfer = v
                            case ID.range: colour.fullRange = v == 2
                            case ID.bitsPerChannel: colour.bitDepth = v
                            default: break
                            }
                        }
                    default: break
                    }
                }
                // Only pixel display units describe an aspect ratio worth keeping.
                if displayUnit != 0 || stream.displayWidth == stream.width && stream.displayHeight == stream.height {
                    stream.displayWidth = nil
                    stream.displayHeight = nil
                }
                if let defaultDuration { stream.frameRate = 1_000_000_000 / Double(defaultDuration) }
                vp9Colours[number] = colour
            }
            if let audio {
                for field in Self.children(bytes, audio) {
                    switch field.id {
                    case ID.samplingFrequency: stream.sampleRate = Self.float(bytes, field.range)
                    case ID.outputSamplingFrequency:
                        if let rate = Self.float(bytes, field.range), stream.codec != .aac { stream.sampleRate = rate }
                    case ID.channels: stream.channels = Int(Self.uint(bytes, field.range))
                    case ID.bitDepth: stream.bitsPerSample = Int(Self.uint(bytes, field.range))
                    default: break
                    }
                }
                if stream.codec == .aac, stream.extradata.isEmpty,
                   let config = AudioSpecificConfig.make(codecID: codecID, sampleRate: stream.sampleRate, channels: stream.channels) {
                    stream.extradata = config
                }
                if stream.channels == nil { stream.channels = 1 }
            }

            var track = Track(stream: stream.index, defaultDuration: defaultDuration, kind: kind)
            if let encodings {
                for encoding in Self.children(bytes, encodings) where encoding.id == ID.contentEncoding {
                    var encodingType = 0
                    var algorithm = 0
                    var settings: [UInt8] = []
                    for field in Self.children(bytes, encoding.range) {
                        if field.id == ID.contentEncodingType { encodingType = Int(Self.uint(bytes, field.range)) }
                        if field.id == ID.contentCompression {
                            for c in Self.children(bytes, field.range) {
                                if c.id == ID.contentCompAlgo { algorithm = Int(Self.uint(bytes, c.range)) }
                                if c.id == ID.contentCompSettings { settings = Array(bytes[c.range]) }
                            }
                        }
                    }
                    if encodingType == 1 {
                        stream.codec = .unknown
                        stream.codecTag = "\(codecID) (encrypted)"
                    } else if algorithm == 3 {
                        track.strippedHeader = settings
                    } else if algorithm == 0 {
                        track.zlib = true
                    } else {
                        stream.codecTag = "\(codecID) (compressed)"
                        stream.codec = .unknown
                    }
                }
            }
            if kind == .video, mainVideoTrack == nil { mainVideoTrack = number }
            tracks[number] = track
            info.streams.append(stream)
        }
    }

    private var vp9Colours: [Int: VP9Colour] = [:]

    /// VP9 tracks rarely carry setup data; the decoder's `vpcC` comes from
    /// the first frame's header instead.
    private func completeVP9Setup() throws {
        let vp9 = tracks.filter { info.streams[$0.value.stream].codec == .vp9 && info.streams[$0.value.stream].extradata.isEmpty }
        guard !vp9.isEmpty, let start = firstCluster else { return }
        position = start
        clusterEnd = nil
        var remaining = Set(vp9.keys)
        var packets = 0
        while !remaining.isEmpty, packets < 200, let packet = try nextPacket() {
            packets += 1
            guard let number = remaining.first(where: { tracks[$0]?.stream == packet.stream }) else { continue }
            remaining.remove(number)
            var stream = info.streams[packet.stream]
            if let config = VP9Config.vpcC(firstFrame: packet.data, colour: vp9Colours[number] ?? VP9Colour(),
                                            width: stream.width ?? 0, height: stream.height ?? 0) {
                stream.extradata = config
                info.streams[packet.stream] = stream
            }
        }
        pending.removeAll()
    }

    /// Codec and setup data for a Matroska codec ID.
    static func identify(codecID: String, privateData: [UInt8], into stream: inout MediaStream) {
        stream.extradata = privateData
        switch codecID {
        case "V_MPEG4/ISO/AVC": stream.codec = .h264
        case "V_MPEGH/ISO/HEVC": stream.codec = .hevc
        case "V_VP8": stream.codec = .vp8
        case "V_VP9":
            stream.codec = .vp9
            // CodecPrivate here is a list of feature IDs, not a vpcC.
            stream.extradata = []
        case "V_AV1": stream.codec = .av1
        case "V_MPEG4/ISO/SP", "V_MPEG4/ISO/ASP", "V_MPEG4/ISO/AP": stream.codec = .mpeg4Part2
        case "V_MPEG4/MS/V3": stream.codec = .msmpeg4
        case "V_MPEG1": stream.codec = .mpeg1Video
        case "V_MPEG2": stream.codec = .mpeg2Video
        case "V_THEORA": stream.codec = .theora
        case "V_PRORES": stream.codec = .prores
        case "V_MJPEG": stream.codec = .mjpeg
        case "V_UNCOMPRESSED": stream.codec = .rawVideo
        case "V_MS/VFW/FOURCC":
            if privateData.count >= 40 {
                let fourCC = privateData.fourCC(at: 16)
                stream.codec = MediaCodecTags.videoCodec(fourCC: fourCC)
                stream.codecTag = fourCC
                stream.extradata = Array(privateData[40...])
            }
        case "A_MPEG/L3": stream.codec = .mp3
        case "A_MPEG/L2": stream.codec = .mp2
        case "A_MPEG/L1": stream.codec = .mp1
        case "A_AC3", "A_AC3/BSID9", "A_AC3/BSID10": stream.codec = .ac3
        case "A_EAC3": stream.codec = .eac3
        case "A_TRUEHD", "A_MLP": stream.codec = .trueHD
        case "A_FLAC":
            stream.codec = .flac
            stream.extradata = privateData.starts(with: Array("fLaC".utf8)) ? Array(privateData.dropFirst(4)) : privateData
        case "A_OPUS": stream.codec = .opus
        case "A_VORBIS": stream.codec = .vorbis
        case "A_ALAC": stream.codec = .alac
        case "A_PCM/INT/LIT": stream.codec = .pcm
        case "A_PCM/INT/BIG": stream.codec = .pcm; stream.pcmBigEndian = true
        case "A_PCM/FLOAT/IEEE": stream.codec = .pcm; stream.pcmFloat = true
        case "A_MS/ACM":
            if privateData.count >= 16 {
                MediaCodecTags.applyWaveFormat(privateData, to: &stream)
            }
        case "S_TEXT/UTF8", "S_TEXT/ASCII": stream.codec = .text
        case "S_TEXT/ASS", "S_TEXT/SSA", "S_ASS", "S_SSA": stream.codec = .ass
        case "S_TEXT/WEBVTT", "D_WEBVTT/SUBTITLES", "D_WEBVTT/CAPTIONS", "D_WEBVTT/DESCRIPTIONS": stream.codec = .webvtt
        case "S_HDMV/PGS": stream.codec = .pgs
        case "S_VOBSUB": stream.codec = .vobsub
        case "S_DVBSUB": stream.codec = .dvb
        default:
            if codecID.hasPrefix("A_AAC") { stream.codec = .aac }
            else if codecID.hasPrefix("A_DTS") { stream.codec = .dts }
            else if codecID.hasPrefix("A_REAL") || codecID.hasPrefix("V_REAL") { stream.codec = .unknown }
        }
    }

    // MARK: Duration without an Info duration

    /// Live WebM recordings often have no duration; the last block near
    /// the end of the file gives it.
    private func durationFromTail() -> Double? {
        let tailSize = 1 << 20
        let start = segmentEnd > UInt64(tailSize) ? segmentEnd - UInt64(tailSize) : 0
        guard let tail = try? source.read(at: start, count: Int(segmentEnd - start)), tail.count > 8 else { return nil }
        var index = tail.count - 4
        while index >= 0 {
            if tail[index] == 0x1F, tail[index + 1] == 0x43, tail[index + 2] == 0xB6, tail[index + 3] == 0x75,
               let latest = lastTimestamp(inClusterAt: index, of: tail) {
                return Double(latest) * Double(timestampScale) / 1_000_000_000
            }
            index -= 1
        }
        return nil
    }

    private func lastTimestamp(inClusterAt offset: Int, of bytes: [UInt8]) -> Int64? {
        guard let (size, sizeLength) = Self.vint(bytes, at: offset + 4) else { return nil }
        let start = offset + 4 + sizeLength
        let end = size.map { min(start + Int(clamping: $0), bytes.count) } ?? bytes.count
        guard start < end else { return nil }
        var base: Int64?
        var latest: Int64?
        var cursor = start
        while cursor < end {
            guard let (id, idLength) = Self.elementID(bytes, at: cursor),
                  let (childSize, childSizeLength) = Self.vint(bytes, at: cursor + idLength) else { break }
            let dataStart = cursor + idLength + childSizeLength
            guard let childSize, dataStart + Int(clamping: childSize) <= end else { break }
            let dataEnd = dataStart + Int(childSize)
            if id == ID.timestamp {
                base = Int64(Self.uint(bytes, dataStart..<dataEnd))
            } else if let base, id == ID.simpleBlock || id == ID.blockGroup {
                var blockStart = dataStart
                if id == ID.blockGroup {
                    guard let block = Self.children(bytes, dataStart..<dataEnd).first(where: { $0.id == ID.block }) else {
                        cursor = dataEnd
                        continue
                    }
                    blockStart = block.range.lowerBound
                }
                if let (_, trackLength) = Self.vint(bytes, at: blockStart), blockStart + trackLength + 2 <= end {
                    let relative = Int16(bitPattern: UInt16(bytes.be16(at: blockStart + trackLength)))
                    latest = max(latest ?? .min, base + Int64(relative))
                }
            }
            cursor = dataEnd
        }
        return latest ?? base
    }

    // MARK: Packets

    func nextPacket() throws -> MediaPacket? {
        while true {
            if !pending.isEmpty { return pending.removeFirst() }
            if clusterEnd == nil || position >= clusterEnd! {
                guard try enterNextCluster() else { return nil }
            }
            guard let head = try header(at: position) else {
                // Damaged cluster: look for the next one.
                clusterEnd = nil
                guard let next = try findCluster(from: position + 1, limit: 8 << 20) else { return nil }
                position = next.offset
                continue
            }
            if clusterEnd == segmentEnd, ID.topLevel.contains(head.id) {
                // The end of a cluster of unknown size.
                clusterEnd = nil
                continue
            }
            guard let size = head.size else {
                clusterEnd = nil
                guard let next = try findCluster(from: position + 1, limit: 8 << 20) else { return nil }
                position = next.offset
                continue
            }
            let next = head.dataStart + size
            defer { position = next }
            switch head.id {
            case ID.timestamp:
                let bytes = try source.read(at: head.dataStart, count: Int(min(size, 8)))
                clusterTimestamp = Int64(Self.uint(bytes, 0..<bytes.count))
            case ID.simpleBlock:
                try readBlock(at: head.dataStart, size: size, keyFlagged: nil, duration: nil)
            case ID.blockGroup:
                try readBlockGroup(at: head.dataStart, size: size)
            default:
                break
            }
        }
    }

    /// Moves `position` into the next cluster; false at the end of the segment.
    private func enterNextCluster() throws -> Bool {
        while position < segmentEnd {
            guard let head = try header(at: position) else {
                guard let next = try findCluster(from: position + 1, limit: 8 << 20) else { return false }
                position = next.offset
                continue
            }
            if head.id == ID.cluster {
                clusterEnd = min(head.size.map { head.dataStart + $0 } ?? segmentEnd, segmentEnd)
                clusterTimestamp = 0
                position = head.dataStart
                return true
            }
            guard let size = head.size else { return false }
            position = head.dataStart + size
        }
        return false
    }

    private func readBlockGroup(at offset: UInt64, size: UInt64) throws {
        guard size <= 256 << 20 else { return }
        let bytes = try source.readExactly(at: offset, count: Int(size), "a block group")
        var block: Range<Int>?
        var duration: Int64?
        var hasReference = false
        for child in Self.children(bytes, 0..<bytes.count) {
            switch child.id {
            case ID.block: block = child.range
            case ID.blockDuration: duration = Int64(Self.uint(bytes, child.range))
            case ID.referenceBlock: hasReference = true
            default: break
            }
        }
        guard let block else { return }
        parseBlock(Array(bytes[block]), keyFlagged: !hasReference, duration: duration)
    }

    private func readBlock(at offset: UInt64, size: UInt64, keyFlagged: Bool?, duration: Int64?) throws {
        // Skip tracks nobody plays (subtitles) without reading their data.
        let head = try source.read(at: offset, count: 8)
        guard let (number, _) = Self.vint(head, at: 0), let number,
              let track = tracks[Int(clamping: number)], track.kind == .video || track.kind == .audio,
              size <= 256 << 20 else { return }
        let bytes = try source.readExactly(at: offset, count: Int(size), "a block")
        parseBlock(bytes, keyFlagged: keyFlagged, duration: duration)
    }

    private func parseBlock(_ bytes: [UInt8], keyFlagged: Bool?, duration: Int64?) {
        guard let (numberValue, numberLength) = Self.vint(bytes, at: 0), let numberValue,
              let track = tracks[Int(clamping: numberValue)],
              track.kind == .video || track.kind == .audio,
              bytes.count >= numberLength + 3 else { return }
        let relative = Int16(bitPattern: UInt16(bytes.be16(at: numberLength)))
        let flags = bytes[numberLength + 2]
        let isKeyframe = keyFlagged ?? (flags & 0x80 != 0)
        guard let frames = Self.unlace(bytes, from: numberLength + 3, lacing: (flags >> 1) & 3) else { return }

        let ticks = clusterTimestamp + Int64(relative)
        let pts = CMTime(value: ticks * timestampScale, timescale: 1_000_000_000)
        var blockDuration = CMTime.invalid
        if let duration { blockDuration = CMTime(value: duration * timestampScale, timescale: 1_000_000_000) }

        let payloads = frames.compactMap { decodeContent($0, track: track) }
        guard !payloads.isEmpty else { return }
        if track.kind == .audio {
            var packet = MediaPacket(stream: track.stream, data: payloads.flatMap { $0 }, pts: pts,
                                     duration: blockDuration, isKeyframe: true)
            if payloads.count > 1 { packet.frameSizes = payloads.map(\.count) }
            pending.append(packet)
        } else {
            let frameDuration = track.defaultDuration.map { CMTime(value: $0, timescale: 1_000_000_000) }
            for (index, payload) in payloads.enumerated() {
                var framePTS = pts
                if index > 0, let frameDuration { framePTS = pts + CMTimeMultiply(frameDuration, multiplier: Int32(index)) }
                pending.append(MediaPacket(stream: track.stream, data: payload, pts: framePTS,
                                           duration: payloads.count == 1 && blockDuration.isValid
                                               ? blockDuration : (frameDuration ?? .invalid),
                                           isKeyframe: isKeyframe && index == 0))
            }
        }
    }

    private func decodeContent(_ frame: ArraySlice<UInt8>, track: Track) -> [UInt8]? {
        if track.zlib {
            guard let inflater = try? Inflater(.zlib),
                  let inflated = try? decodeAll(Array(frame), with: inflater, limit: 64 << 20) else { return nil }
            return track.strippedHeader + inflated
        }
        return track.strippedHeader.isEmpty ? Array(frame) : track.strippedHeader + frame
    }

    /// Splits a block's payload into frames: none, Xiph, fixed-size or EBML
    /// lacing (Matroska spec, "Block Lacing").
    static func unlace(_ bytes: [UInt8], from start: Int, lacing: UInt8) -> [ArraySlice<UInt8>]? {
        guard lacing != 0 else { return [bytes[start...]] }
        guard start < bytes.count else { return nil }
        let count = Int(bytes[start]) + 1
        var cursor = start + 1
        var sizes: [Int] = []
        switch lacing {
        case 1:
            for _ in 0..<(count - 1) {
                var size = 0
                while true {
                    guard cursor < bytes.count else { return nil }
                    let byte = bytes[cursor]
                    cursor += 1
                    size += Int(byte)
                    if byte != 255 { break }
                }
                sizes.append(size)
            }
        case 2:
            let total = bytes.count - cursor
            guard total % count == 0 else { return nil }
            sizes = Array(repeating: total / count, count: count - 1)
        default:
            guard let (first, firstLength) = vint(bytes, at: cursor), let first else { return nil }
            cursor += firstLength
            var size = Int(clamping: first)
            sizes.append(size)
            for _ in 0..<max(count - 2, 0) {
                guard let (raw, length) = vint(bytes, at: cursor), let raw else { return nil }
                cursor += length
                let bias = (Int64(1) << (7 * length - 1)) - 1
                size += Int(Int64(raw) - bias)
                guard size >= 0 else { return nil }
                sizes.append(size)
            }
        }
        var frames: [ArraySlice<UInt8>] = []
        for size in sizes {
            guard cursor + size <= bytes.count else { return nil }
            frames.append(bytes[cursor..<(cursor + size)])
            cursor += size
        }
        guard cursor <= bytes.count else { return nil }
        frames.append(bytes[cursor...])
        return frames
    }

    // MARK: Seeking

    func seek(to seconds: Double) throws {
        pending.removeAll()
        clusterEnd = nil
        let target = Int64(max(seconds, 0) * 1_000_000_000 / Double(timestampScale))
        guard let first = firstCluster else { position = segmentEnd; return }
        if let cues = try loadCues(), !cues.isEmpty {
            var low = 0, high = cues.count - 1, best = 0
            while low <= high {
                let mid = (low + high) / 2
                if cues[mid].time <= target { best = mid; low = mid + 1 } else { high = mid - 1 }
            }
            position = cues[best].clusterPosition
            return
        }
        position = try bisect(for: target, from: first)
    }

    private func loadCues() throws -> [CuePoint]? {
        if let cuePoints { return cuePoints }
        guard let at = cuesPosition, let (head, bytes) = try readElement(at: at, limit: 64 << 20),
              head.id == ID.cues else {
            cuePoints = []
            return cuePoints
        }
        var byTrack: [Int: [CuePoint]] = [:]
        for point in Self.children(bytes, 0..<bytes.count) where point.id == ID.cuePoint {
            var time: Int64?
            var positions: [(Int, UInt64)] = []
            for field in Self.children(bytes, point.range) {
                if field.id == ID.cueTime { time = Int64(Self.uint(bytes, field.range)) }
                if field.id == ID.cueTrackPositions {
                    var track = 0
                    var cluster: UInt64?
                    for c in Self.children(bytes, field.range) {
                        if c.id == ID.cueTrack { track = Int(Self.uint(bytes, c.range)) }
                        if c.id == ID.cueClusterPosition { cluster = Self.uint(bytes, c.range) }
                    }
                    if let cluster { positions.append((track, cluster)) }
                }
            }
            guard let time else { continue }
            for (track, cluster) in positions {
                byTrack[track, default: []].append(CuePoint(time: time, clusterPosition: segmentStart + cluster))
            }
        }
        let chosen = mainVideoTrack.flatMap { byTrack[$0] } ?? byTrack.values.max { $0.count < $1.count } ?? []
        cuePoints = chosen.sorted { $0.time < $1.time }
        return cuePoints
    }

    /// The latest cluster starting at or before `target`, found by
    /// bisecting byte offsets and resyncing on Cluster IDs.
    private func bisect(for target: Int64, from first: UInt64) throws -> UInt64 {
        var low = first
        var high = segmentEnd
        var best = first
        for _ in 0..<40 where high > low + 4096 {
            let mid = low + (high - low) / 2
            guard let found = try findCluster(from: mid, limit: 4 << 20), found.offset < high else {
                high = mid
                continue
            }
            if found.timestamp <= target {
                best = found.offset
                low = found.offset + 1
            } else {
                high = mid
            }
        }
        return best
    }

    /// The first plausible cluster at or after `offset`: the Cluster ID,
    /// then a Timestamp as its first real child.
    private func findCluster(from offset: UInt64, limit: Int) throws -> (offset: UInt64, timestamp: Int64)? {
        var start = offset
        let end = min(segmentEnd, offset + UInt64(limit))
        while start + 4 < end {
            let chunk = try source.read(at: start, count: Int(min(UInt64(64 * 1024), end - start)))
            guard chunk.count >= 4 else { return nil }
            for index in 0...(chunk.count - 4)
            where chunk[index] == 0x1F && chunk[index + 1] == 0x43 && chunk[index + 2] == 0xB6 && chunk[index + 3] == 0x75 {
                let candidate = start + UInt64(index)
                if let timestamp = try clusterTimestamp(at: candidate) { return (candidate, timestamp) }
            }
            start += UInt64(chunk.count - 3)
        }
        return nil
    }

    private func clusterTimestamp(at offset: UInt64) throws -> Int64? {
        guard let head = try header(at: offset), head.id == ID.cluster else { return nil }
        if let size = head.size, head.dataStart + size > segmentEnd { return nil }
        var cursor = head.dataStart
        for _ in 0..<3 {
            guard let child = try header(at: cursor), let size = child.size else { return nil }
            if child.id == ID.timestamp, size <= 8 {
                let bytes = try source.read(at: child.dataStart, count: Int(size))
                return Int64(Self.uint(bytes, 0..<bytes.count))
            }
            guard child.id == ID.crc32 || child.id == ID.void else { return nil }
            cursor = child.dataStart + size
        }
        return nil
    }
}
