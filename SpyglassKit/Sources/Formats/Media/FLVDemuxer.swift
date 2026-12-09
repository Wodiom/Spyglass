import CoreMedia
import Foundation

/// Flash Video (`.flv`): one audio and one video stream in tags, with AVC
/// and AAC sequence headers, `onMetaData` (AMF0) for duration and keyframe
/// positions, and the Enhanced RTMP extension for HEVC, AV1 and VP9.
final class FLVDemuxer: MediaDemuxer {

    private struct Keyframe {
        var time: Double
        var offset: UInt64
    }

    let source: MediaSource
    private(set) var info: MediaInfo
    private var dataStart: UInt64 = 0
    private var position: UInt64 = 0
    private var videoStream: Int?
    private var audioStream: Int?
    private var keyframes: [Keyframe]?
    private var mp3Framer = AudioFramer(format: .mpeg)
    private var pending: [MediaPacket] = []
    /// How far into the file stream headers are looked for.
    private let headerScanLimit = 4 << 20

    var seeksCheaply: Bool { keyframes?.isEmpty == false }

    init(source: MediaSource) throws {
        self.source = source
        info = MediaInfo(container: .flv, formatName: "Flash Video", duration: nil,
                         fileSize: source.size, title: nil, streams: [])
        let header = try source.readExactly(at: 0, count: 9, "FLV header")
        guard header.starts(with: Array("FLV".utf8)) else { throw MediaError.malformed("This isn't an FLV file") }
        dataStart = UInt64(header.be32(at: 5)) + 4
        try readHeaders(flags: header[4])
        position = dataStart
    }

    // MARK: Headers

    private func readHeaders(flags: UInt8) throws {
        var metadata: [String: AMF] = [:]
        var offset = dataStart
        var needVideo = flags & 1 != 0
        var needAudio = flags & 4 != 0
        var tags = 0
        // Streams are described by their first tags; read until each
        // announced stream has shown up, within a bounded head of the file.
        while offset + 11 <= source.size, tags < 2000, offset - dataStart < UInt64(headerScanLimit) {
            tags += 1
            let head = try source.read(at: offset, count: 11)
            guard head.count == 11 else { break }
            let type = head[0] & 0x1F
            let size = head.be24(at: 1)
            let body = offset + 11
            if type == 18, metadata.isEmpty {
                let data = try source.read(at: body, count: min(size, 1 << 20))
                metadata = AMF.metadata(data)
            } else if type == 9, videoStream == nil, size > 0 {
                let data = try source.read(at: body, count: min(size, 1 << 20))
                addVideoStream(data)
                needVideo = false
            } else if type == 8, audioStream == nil, size > 0 {
                let data = try source.read(at: body, count: min(size, 1 << 20))
                addAudioStream(data)
                needAudio = false
            }
            offset = body + UInt64(size) + 4
            if !needVideo && !needAudio && !metadata.isEmpty { break }
            if !needVideo && !needAudio && tags > 8 { break }
        }
        apply(metadata: metadata)
        if info.duration == nil || info.duration == 0 { info.duration = lastTagTime() }
        guard !info.streams.isEmpty else { throw MediaError.malformed("The FLV file has no audio or video") }
    }

    private func addVideoStream(_ data: [UInt8]) {
        guard let first = data.first else { return }
        var stream = MediaStream(index: info.streams.count, kind: .video, codec: .unknown, codecTag: "")
        if first & 0x80 != 0, data.count >= 5 {
            let fourCC = data.fourCC(at: 1)
            stream.codecTag = fourCC
            switch fourCC {
            case "avc1": stream.codec = .h264
            case "hvc1": stream.codec = .hevc
            case "av01": stream.codec = .av1
            case "vp09": stream.codec = .vp9
            default: break
            }
            if first & 0x0F == 0 {
                stream.extradata = Array(data.dropFirst(5))
                // Enhanced RTMP sends a bare VPCodecConfigurationRecord;
                // the decoder wants the vpcC box's version and flags too.
                if stream.codec == .vp9, stream.extradata.count == 8 { stream.extradata = [1, 0, 0, 0] + stream.extradata }
            }
        } else {
            let codecID = Int(first & 0x0F)
            stream.codecTag = "FLV video \(codecID)"
            switch codecID {
            case 2: stream.codec = .sorensonSpark
            case 3, 6: stream.codec = .flashScreen
            case 4, 5: stream.codec = .vp6
            case 7: stream.codec = .h264
            case 12: stream.codec = .hevc
            default: break
            }
            if (codecID == 7 || codecID == 12), data.count > 5, data[1] == 0 { stream.extradata = Array(data.dropFirst(5)) }
        }
        videoStream = stream.index
        info.streams.append(stream)
    }

    private func addAudioStream(_ data: [UInt8]) {
        guard let first = data.first else { return }
        let format = Int(first >> 4)
        var stream = MediaStream(index: info.streams.count, kind: .audio, codec: .unknown, codecTag: "FLV audio \(format)")
        stream.sampleRate = [5512.5, 11025, 22050, 44100][Int(first >> 2) & 3]
        stream.bitsPerSample = first & 2 != 0 ? 16 : 8
        stream.channels = first & 1 != 0 ? 2 : 1
        switch format {
        case 0, 3: stream.codec = .pcm
        case 1: stream.codec = .adpcm
        case 2, 14:
            stream.codec = .mp3
            if format == 14 { stream.sampleRate = 8000 }
            if data.count > 5, let frame = AudioFramer.mpegFrame(data, at: 1) {
                stream.sampleRate = frame.sampleRate
                stream.channels = frame.channels
            }
        case 4, 5, 6:
            stream.codec = .nellymoser
            stream.sampleRate = format == 4 ? 16000 : format == 5 ? 8000 : stream.sampleRate
        case 7, 8:
            stream.codec = .g711
            stream.sampleRate = 8000
        case 10:
            stream.codec = .aac
            if data.count > 2, data[1] == 0 {
                stream.extradata = Array(data.dropFirst(2))
                if let config = AudioSpecificConfig.parse(stream.extradata) {
                    stream.sampleRate = config.sampleRate
                    if config.channels > 0 { stream.channels = config.channels }
                }
            }
        case 11:
            stream.codec = .speex
            stream.sampleRate = 16000
        default: break
        }
        audioStream = stream.index
        info.streams.append(stream)
    }

    private func apply(metadata: [String: AMF]) {
        if let duration = metadata["duration"]?.number, duration > 0 { info.duration = duration }
        if let index = videoStream {
            if let width = metadata["width"]?.number, width > 0 { info.streams[index].width = Int(width) }
            if let height = metadata["height"]?.number, height > 0 { info.streams[index].height = Int(height) }
            if let rate = metadata["framerate"]?.number ?? metadata["videoframerate"]?.number, rate > 0 {
                info.streams[index].frameRate = rate
            }
        }
        if let index = audioStream, info.streams[index].codec != .aac,
           let rate = metadata["audiosamplerate"]?.number, rate > 1000 {
            info.streams[index].sampleRate = rate
        }
        if case .object(let fields)? = metadata["keyframes"],
           case .array(let times)? = fields["times"], case .array(let positions)? = fields["filepositions"] {
            let list = zip(times, positions).compactMap { time, position -> Keyframe? in
                guard let t = time.number, let p = position.number, p >= Double(dataStart), p < Double(source.size) else { return nil }
                return Keyframe(time: t, offset: UInt64(p))
            }
            if !list.isEmpty { keyframes = list.sorted { $0.time < $1.time } }
        }
    }

    /// The timestamp of the last tag, found through the trailing
    /// PreviousTagSize field.
    private func lastTagTime() -> Double? {
        guard source.size > 15, let tail = try? source.read(at: source.size - 4, count: 4), tail.count == 4 else { return nil }
        let size = UInt64(tail.be32(at: 0))
        guard size >= 11, size + 4 < source.size,
              let head = try? source.read(at: source.size - 4 - size, count: 8), head.count == 8 else { return nil }
        let millis = UInt32(head.be24(at: 4)) | UInt32(head[7]) << 24
        return millis > 0 ? Double(millis) / 1000 : nil
    }

    // MARK: Packets

    func nextPacket() throws -> MediaPacket? {
        while true {
            if !pending.isEmpty { return pending.removeFirst() }
            guard position + 11 <= source.size else { return nil }
            let head = try source.read(at: position, count: 11)
            guard head.count == 11 else { return nil }
            let type = head[0] & 0x1F
            let size = head.be24(at: 1)
            let millis = Int64(UInt32(head.be24(at: 4)) | UInt32(head[7]) << 24)
            let body = position + 11
            position = body + UInt64(size) + 4
            guard size > 0, size < 64 << 20 else { continue }
            if type == 9, let index = videoStream {
                let data = try source.read(at: body, count: size)
                if let packet = videoPacket(data, stream: index, millis: millis) { return packet }
            } else if type == 8, let index = audioStream {
                let data = try source.read(at: body, count: size)
                audioPackets(data, stream: index, millis: millis)
            }
        }
    }

    private func videoPacket(_ data: [UInt8], stream: Int, millis: Int64) -> MediaPacket? {
        guard let first = data.first else { return nil }
        var isKeyframe = (first >> 4) & 7 == 1
        var composition: Int64 = 0
        var payload: ArraySlice<UInt8>
        if first & 0x80 != 0 {
            guard data.count >= 5 else { return nil }
            let packetType = first & 0x0F
            switch packetType {
            case 1 where data.fourCC(at: 1) == "avc1" || data.fourCC(at: 1) == "hvc1":
                guard data.count >= 8 else { return nil }
                composition = Int64(Int32(bitPattern: UInt32(data.be24(at: 5)) << 8) >> 8)
                payload = data[8...]
            case 1, 3:
                payload = data[5...]
            default:
                return nil
            }
            isKeyframe = (first >> 4) & 7 == 1
        } else {
            let codecID = first & 0x0F
            if codecID == 7 || codecID == 12 {
                guard data.count > 5, data[1] == 1 else { return nil }
                composition = Int64(Int32(bitPattern: UInt32(data.be24(at: 2)) << 8) >> 8)
                payload = data[5...]
            } else {
                // Sorenson, VP6 and screen video: no decoder; still list them.
                payload = data[1...]
            }
        }
        guard (first >> 4) & 7 != 5 else { return nil }
        let frameDuration = info.streams[stream].frameRate.map { CMTime.fromSeconds(1 / $0) } ?? .invalid
        return MediaPacket(stream: stream, data: Array(payload),
                           pts: CMTime(value: millis + composition, timescale: 1000),
                           duration: frameDuration, isKeyframe: isKeyframe)
    }

    private func audioPackets(_ data: [UInt8], stream: Int, millis: Int64) {
        guard !data.isEmpty else { return }
        let pts = CMTime(value: millis, timescale: 1000)
        switch info.streams[stream].codec {
        case .aac:
            guard data.count > 2, data[1] == 1 else { return }
            pending.append(MediaPacket(stream: stream, data: Array(data[2...]), pts: pts, isKeyframe: true))
        case .mp3:
            let frames = mp3Framer.push(Array(data[1...]))
            guard !frames.sizes.isEmpty else { return }
            pending.append(MediaPacket(stream: stream, data: frames.data, pts: pts, isKeyframe: true,
                                       frameSizes: frames.sizes.count > 1 ? frames.sizes : []))
        default:
            pending.append(MediaPacket(stream: stream, data: Array(data[1...]), pts: pts, isKeyframe: true))
        }
    }

    // MARK: Seeking

    func seek(to seconds: Double) throws {
        pending.removeAll()
        mp3Framer.reset()
        if keyframes == nil { keyframes = try scanKeyframes() }
        guard let list = keyframes, !list.isEmpty else {
            position = dataStart
            return
        }
        var low = 0, high = list.count - 1, best = 0
        while low <= high {
            let mid = (low + high) / 2
            if list[mid].time <= seconds { best = mid; low = mid + 1 } else { high = mid - 1 }
        }
        position = list[best].offset
    }

    /// Keyframe positions from the tag headers, for files whose metadata
    /// has none. Reads 12 bytes per tag, never the payloads.
    private func scanKeyframes() throws -> [Keyframe] {
        var list: [Keyframe] = []
        var offset = dataStart
        let hasVideo = videoStream != nil
        while offset + 12 <= source.size {
            let head = try source.read(at: offset, count: 12)
            guard head.count == 12 else { break }
            let type = head[0] & 0x1F
            let size = head.be24(at: 1)
            let millis = UInt32(head.be24(at: 4)) | UInt32(head[7]) << 24
            let time = Double(millis) / 1000
            if hasVideo ? (type == 9 && (head[11] >> 4) & 7 == 1) : type == 8 {
                if list.last.map({ time - $0.time >= (hasVideo ? 0 : 1) }) ?? true {
                    list.append(Keyframe(time: time, offset: offset))
                }
            }
            offset += 11 + UInt64(size) + 4
        }
        return list
    }
}

// MARK: - AMF0

/// The AMF0 values `onMetaData` uses.
indirect enum AMF {
    case number(Double)
    case bool(Bool)
    case string(String)
    case object([String: AMF])
    case array([AMF])
    case null

    var number: Double? {
        switch self {
        case .number(let value): return value
        case .bool(let value): return value ? 1 : 0
        default: return nil
        }
    }

    /// The properties of an `onMetaData` script tag.
    static func metadata(_ bytes: [UInt8]) -> [String: AMF] {
        var offset = 0
        guard case .string(let name)? = value(bytes, &offset, depth: 0), name == "onMetaData",
              case .object(let fields)? = value(bytes, &offset, depth: 0) else { return [:] }
        return fields
    }

    static func value(_ bytes: [UInt8], _ offset: inout Int, depth: Int) -> AMF? {
        guard offset < bytes.count, depth < 16 else { return nil }
        let type = bytes[offset]
        offset += 1
        switch type {
        case 0:
            guard offset + 8 <= bytes.count else { return nil }
            defer { offset += 8 }
            return .number(Double(bitPattern: UInt64(bytes.be32(at: offset)) << 32 | UInt64(bytes.be32(at: offset + 4))))
        case 1:
            guard offset < bytes.count else { return nil }
            defer { offset += 1 }
            return .bool(bytes[offset] != 0)
        case 2:
            return shortString(bytes, &offset).map(AMF.string)
        case 3:
            return properties(bytes, &offset, depth: depth).map(AMF.object)
        case 8:
            guard offset + 4 <= bytes.count else { return nil }
            offset += 4
            return properties(bytes, &offset, depth: depth).map(AMF.object)
        case 10:
            guard offset + 4 <= bytes.count else { return nil }
            let count = Int(bytes.be32(at: offset))
            offset += 4
            var items: [AMF] = []
            for _ in 0..<min(count, 1_000_000) {
                guard let item = value(bytes, &offset, depth: depth + 1) else { return nil }
                items.append(item)
            }
            return .array(items)
        case 11:
            guard offset + 10 <= bytes.count else { return nil }
            offset += 10
            return .null
        case 12:
            guard offset + 4 <= bytes.count else { return nil }
            let length = Int(bytes.be32(at: offset))
            offset += 4
            guard offset + length <= bytes.count else { return nil }
            defer { offset += length }
            return .string(String(decoding: bytes[offset..<(offset + length)], as: UTF8.self))
        case 5, 6:
            return .null
        default:
            return nil
        }
    }

    private static func shortString(_ bytes: [UInt8], _ offset: inout Int) -> String? {
        guard offset + 2 <= bytes.count else { return nil }
        let length = bytes.be16(at: offset)
        offset += 2
        guard offset + length <= bytes.count else { return nil }
        defer { offset += length }
        return String(decoding: bytes[offset..<(offset + length)], as: UTF8.self)
    }

    private static func properties(_ bytes: [UInt8], _ offset: inout Int, depth: Int) -> [String: AMF]? {
        var fields: [String: AMF] = [:]
        while offset + 3 <= bytes.count {
            if bytes[offset] == 0, bytes[offset + 1] == 0, bytes[offset + 2] == 9 {
                offset += 3
                return fields
            }
            guard let key = shortString(bytes, &offset) else { return fields }
            guard let item = value(bytes, &offset, depth: depth + 1) else { return fields }
            fields[key] = item
        }
        return fields
    }
}
