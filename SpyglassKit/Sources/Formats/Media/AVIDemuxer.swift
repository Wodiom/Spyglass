import CoreMedia
import Foundation

/// AVI (RIFF `AVI `), including OpenDML files over 1 GB (`AVIX` parts and
/// `indx`/`ix##` indexes). AVI stores frames in decode order with no
/// presentation timestamps, so H.264 display order is rebuilt from
/// picture order counts. (MPEG-4 Part 2 B-frames need Advanced Simple
/// Profile, which macOS doesn't decode, so those streams never play.)
final class AVIDemuxer: MediaDemuxer {

    private struct IndexEntry {
        /// Offset of the chunk header (fourcc, size), not its data.
        var offset: UInt64
        var size: UInt32
        var isKeyframe: Bool
    }

    private enum NALFormat { case annexB, lengthPrefixed(Int), none }

    private struct Track {
        var stream: Int
        var kind: MediaStream.Kind
        var scale: Int64
        var rate: Int64
        var start: Int64
        var sampleSize: Int64
        var superIndex: [(offset: UInt64, size: UInt32)] = []
        var index: [IndexEntry] = []
        /// Chunks read so far (video: decode slots), and bytes for CBR audio.
        var chunks: Int64 = 0
        var bytes: Int64 = 0
        var nalFormat: NALFormat = .none
        var h264Order = H264.DisplayOrder()
        var framer: AudioFramer?

        func time(units: Int64) -> CMTime {
            AVIDemuxer.time(units: units, scale: scale, rate: rate)
        }
    }

    let source: MediaSource
    private(set) var info: MediaInfo
    private var tracks: [Int: Track] = [:]
    private var moviRanges: [Range<UInt64>] = []
    private var idx1: (offset: UInt64, size: UInt64)?
    private var indexLoaded = false
    private var rangeIndex = 0
    private var position: UInt64 = 0
    private var output: [MediaPacket] = []
    private var mainTrack: Int?

    var seeksCheaply: Bool {
        idx1 != nil || tracks.values.contains { !$0.superIndex.isEmpty }
    }

    init(source: MediaSource) throws {
        self.source = source
        info = MediaInfo(container: .avi, formatName: "AVI", duration: nil,
                         fileSize: source.size, title: nil, streams: [])
        try readHeaders()
        try completeVideoSetup()
        rewind()
    }

    static func time(units: Int64, scale: Int64, rate: Int64) -> CMTime {
        var scale = scale, rate = rate
        while rate > Int64(Int32.max) { rate /= 10; scale = max(scale / 10, 1) }
        return CMTime(value: units * scale, timescale: Int32(max(rate, 1)))
    }

    // MARK: Headers

    private func readHeaders() throws {
        var riffOffset: UInt64 = 0
        var first = true
        var totalFrames: Int64 = 0
        var microsecondsPerFrame: Int64 = 0
        var dmlhFrames: Int64 = 0
        while riffOffset + 12 <= source.size {
            let riff = try source.read(at: riffOffset, count: 12)
            guard riff.count == 12, riff.fourCC(at: 0) == "RIFF" else { break }
            let declared = UInt64(riff.le32(at: 4))
            var riffEnd = riffOffset + 8 + declared
            if declared == 0 || riffEnd > source.size { riffEnd = source.size }
            if first {
                guard riff.fourCC(at: 8) == "AVI " else { throw MediaError.malformed("This isn't an AVI file") }
            } else if riff.fourCC(at: 8) != "AVIX" {
                break
            }
            var offset = riffOffset + 12
            while offset + 8 <= riffEnd {
                let head = try source.read(at: offset, count: 12)
                guard head.count >= 8 else { break }
                let id = head.fourCC(at: 0)
                let size = UInt64(head.le32(at: 4))
                let end = min(offset + 8 + size, riffEnd)
                if id == "LIST", head.count == 12 {
                    switch head.fourCC(at: 8) {
                    case "hdrl" where first:
                        let bytes = try source.read(at: offset + 12, count: Int(min(end - offset - 12, 16 << 20)))
                        parseHeaderList(bytes, totalFrames: &totalFrames,
                                        microsecondsPerFrame: &microsecondsPerFrame, dmlhFrames: &dmlhFrames)
                    case "movi":
                        moviRanges.append((offset + 12)..<end)
                    default: break
                    }
                } else if id == "idx1", first {
                    idx1 = (offset + 8, end - offset - 8)
                }
                offset = end + (size & 1)
            }
            first = false
            riffOffset = riffEnd + (riffEnd & 1)
        }
        guard !moviRanges.isEmpty else { throw MediaError.malformed("The AVI file has no movie data") }
        guard !info.streams.isEmpty else { throw MediaError.malformed("The AVI file lists no streams") }
        if moviRanges.count > 1 { info.formatName = "AVI (OpenDML)" }

        var duration: Double?
        if let main = mainTrack, let track = tracks[main] {
            let frames = max(Int64(lengths[main] ?? 0), dmlhFrames)
            if frames > 0 { duration = track.time(units: frames + track.start).seconds }
        } else if let (number, track) = tracks.first(where: { $0.value.kind == .audio }), let length = lengths[number], length > 0 {
            duration = track.time(units: Int64(length) + track.start).seconds
        }
        if duration == nil, totalFrames > 0, microsecondsPerFrame > 0 {
            duration = Double(totalFrames * microsecondsPerFrame) / 1_000_000
        }
        info.duration = duration
    }

    private var lengths: [Int: UInt32] = [:]

    private func parseHeaderList(_ bytes: [UInt8], totalFrames: inout Int64,
                                 microsecondsPerFrame: inout Int64, dmlhFrames: inout Int64) {
        var number = 0
        for (id, range) in Self.chunks(bytes, 0..<bytes.count) {
            switch id {
            case "avih" where range.count >= 40:
                microsecondsPerFrame = Int64(bytes.le32(at: range.lowerBound))
                totalFrames = Int64(bytes.le32(at: range.lowerBound + 16))
            case "LIST strl":
                parseStreamList(bytes, range, number: number)
                number += 1
            case "LIST odml":
                for (inner, innerRange) in Self.chunks(bytes, range) where inner == "dmlh" && innerRange.count >= 4 {
                    dmlhFrames = Int64(bytes.le32(at: innerRange.lowerBound))
                }
            default: break
            }
        }
    }

    /// RIFF chunks of an in-memory list; nested lists come back as
    /// "LIST <type>" with the range after the type.
    private static func chunks(_ bytes: [UInt8], _ range: Range<Int>) -> [(String, Range<Int>)] {
        var result: [(String, Range<Int>)] = []
        var offset = range.lowerBound
        while offset + 8 <= range.upperBound {
            let id = bytes.fourCC(at: offset)
            let size = Int(bytes.le32(at: offset + 4))
            let end = min(offset + 8 + size, range.upperBound)
            if id == "LIST", offset + 12 <= end {
                result.append(("LIST " + bytes.fourCC(at: offset + 8), (offset + 12)..<end))
            } else {
                result.append((id, (offset + 8)..<end))
            }
            offset = end + (size & 1)
        }
        return result
    }

    private func parseStreamList(_ bytes: [UInt8], _ range: Range<Int>, number: Int) {
        var header: Range<Int>?
        var format: Range<Int>?
        var name: String?
        var superIndex: [(UInt64, UInt32)] = []
        for (id, chunk) in Self.chunks(bytes, range) {
            switch id {
            case "strh" where chunk.count >= 48: header = chunk
            case "strf": format = chunk
            case "strn":
                name = String(decoding: bytes[chunk].prefix { $0 != 0 }, as: UTF8.self)
            case "indx" where chunk.count >= 24:
                let base = chunk.lowerBound
                let longsPerEntry = bytes.le16(at: base)
                let indexType = bytes[base + 3]
                let entries = Int(bytes.le32(at: base + 4))
                guard indexType == 0, longsPerEntry == 4 else { break }
                var entry = base + 24
                for _ in 0..<entries where entry + 16 <= chunk.upperBound {
                    superIndex.append((bytes.le64(at: entry), bytes.le32(at: entry + 8)))
                    entry += 16
                }
            default: break
            }
        }
        guard let header else { return }
        let h = header.lowerBound
        let type = bytes.fourCC(at: h)
        let handler = bytes.fourCC(at: h + 4)
        let scale = Int64(bytes.le32(at: h + 20))
        let rate = Int64(bytes.le32(at: h + 24))
        let kind: MediaStream.Kind
        switch type {
        case "vids": kind = .video
        case "auds": kind = .audio
        case "txts": kind = .subtitle
        default: kind = .other
        }
        var stream = MediaStream(index: info.streams.count, kind: kind, codec: .unknown, codecTag: type)
        stream.name = name.flatMap { $0.isEmpty ? nil : $0 }
        let strf = format.map { Array(bytes[$0]) } ?? []
        switch kind {
        case .video:
            var fourCC = handler
            if strf.count >= 40 {
                stream.width = Int(strf.le32(at: 4))
                stream.height = abs(Int(Int32(bitPattern: strf.le32(at: 8))))
                let compression = strf.fourCC(at: 16)
                if strf.le32(at: 16) != 0 { fourCC = compression }
                stream.extradata = Array(strf[40...])
            }
            stream.codec = MediaCodecTags.videoCodec(fourCC: fourCC)
            if stream.codec == .unknown { stream.codec = MediaCodecTags.videoCodec(fourCC: handler) }
            stream.codecTag = fourCC.trimmingCharacters(in: .controlCharacters)
            if scale > 0, rate > 0 { stream.frameRate = Double(rate) / Double(scale) }
        case .audio:
            MediaCodecTags.applyWaveFormat(strf, to: &stream)
        case .subtitle:
            stream.codec = .text
        case .other:
            break
        }
        var track = Track(stream: stream.index, kind: kind, scale: max(scale, 1), rate: max(rate, 1),
                          start: Int64(bytes.le32(at: h + 28)), sampleSize: Int64(bytes.le32(at: h + 44)))
        track.superIndex = superIndex
        if kind == .audio {
            switch stream.codec {
            case .mp3, .mp2: track.framer = AudioFramer(format: .mpeg)
            case .ac3: track.framer = AudioFramer(format: .ac3)
            case .aac where stream.extradata.isEmpty: track.framer = AudioFramer(format: .adts)
            default: break
            }
        }
        if kind == .video, mainTrack == nil { mainTrack = number }
        lengths[number] = bytes.le32(at: h + 32)
        tracks[number] = track
        info.streams.append(stream)
    }

    /// Puts each video stream's decoder setup in the form the format layer
    /// expects (avcC, hvcC, VOL headers), reading the first frame when the
    /// stream header doesn't carry it.
    private func completeVideoSetup() throws {
        for (number, var track) in tracks where track.kind == .video {
            var stream = info.streams[track.stream]
            switch stream.codec {
            case .h264, .hevc:
                if let first = stream.extradata.first, first == 1 {
                    let lengthSize = stream.codec == .h264
                        ? Int((stream.extradata.count > 4 ? stream.extradata[4] : 3) & 3) + 1
                        : Int((stream.extradata.count > 21 ? stream.extradata[21] : 3) & 3) + 1
                    track.nalFormat = .lengthPrefixed(lengthSize)
                } else {
                    track.nalFormat = .annexB
                    var units = AnnexB.nalUnits(stream.extradata)
                    if units.isEmpty, let frame = try firstChunk(of: number) { units = AnnexB.nalUnits(frame) }
                    if stream.codec == .h264 {
                        track.h264Order.learn(parameterSets: units)
                        let sps = units.filter { ($0.first ?? 0) & 0x1F == 7 }
                        let pps = units.filter { ($0.first ?? 0) & 0x1F == 8 }
                        stream.extradata = H264.avcC(sps: sps, pps: pps) ?? []
                    } else {
                        func type(_ unit: ArraySlice<UInt8>) -> UInt8 { ((unit.first ?? 0) >> 1) & 0x3F }
                        stream.extradata = HEVC.hvcC(vps: units.filter { type($0) == 32 },
                                                     sps: units.filter { type($0) == 33 },
                                                     pps: units.filter { type($0) == 34 }) ?? []
                    }
                }
            case .mpeg4Part2:
                let hasVOL = MPEG4Visual.startCodes(stream.extradata).contains { (0x20...0x2F).contains(stream.extradata[$0 + 3]) }
                if !hasVOL, let frame = try firstChunk(of: number), let config = MPEG4Visual.config(fromFrame: frame) {
                    stream.extradata = config
                }
            default:
                break
            }
            info.streams[track.stream] = stream
            tracks[number] = track
        }
        for (number, track) in tracks where track.kind == .audio && track.framer?.format == .adts {
            if let chunk = try firstChunk(of: number), let config = AudioFramer.adtsConfig(chunk, at: 0) {
                info.streams[track.stream].extradata = config
            }
        }
    }

    private func firstChunk(of number: Int) throws -> [UInt8]? {
        var offset = moviRanges[0].lowerBound
        let end = min(moviRanges[0].upperBound, offset + (8 << 20))
        while offset + 8 <= end {
            let head = try source.read(at: offset, count: 8)
            guard head.count == 8 else { return nil }
            let id = head.fourCC(at: 0)
            let size = UInt64(head.le32(at: 4))
            if id == "LIST" { offset += 12; continue }
            if Self.streamNumber(head) == number, size > 0 {
                return try source.read(at: offset + 8, count: Int(min(size, 8 << 20)))
            }
            offset += 8 + size + (size & 1)
        }
        return nil
    }

    private static func streamNumber(_ head: [UInt8]) -> Int? {
        guard head.count >= 4, (0x30...0x39).contains(head[0]), (0x30...0x39).contains(head[1]) else { return nil }
        return Int(head[0] - 0x30) * 10 + Int(head[1] - 0x30)
    }

    private func rewind() {
        rangeIndex = 0
        position = moviRanges[0].lowerBound
        output.removeAll()
        for number in tracks.keys {
            tracks[number]!.chunks = 0
            tracks[number]!.bytes = 0
            resetState(number)
        }
    }

    private func resetState(_ number: Int) {
        tracks[number]!.h264Order.reset()
        tracks[number]!.framer?.reset()
    }

    // MARK: Packets

    func nextPacket() throws -> MediaPacket? {
        while output.isEmpty {
            guard rangeIndex < moviRanges.count else { return nil }
            let range = moviRanges[rangeIndex]
            guard position + 8 <= range.upperBound else {
                rangeIndex += 1
                if rangeIndex < moviRanges.count { position = moviRanges[rangeIndex].lowerBound }
                continue
            }
            let head = try source.read(at: position, count: 8)
            guard head.count == 8 else { rangeIndex = moviRanges.count; continue }
            let id = head.fourCC(at: 0)
            let size = UInt64(head.le32(at: 4))
            if id == "LIST" {
                position += 12
                continue
            }
            guard Self.isPlausible(head) else {
                position = try resync(from: position + 1, end: range.upperBound)
                continue
            }
            let chunkStart = position
            position += 8 + size + (size & 1)
            guard let number = Self.streamNumber(head), tracks[number] != nil, id.hasPrefix("ix") == false else { continue }
            try handleChunk(number: number, at: chunkStart + 8, size: size)
        }
        return output.removeFirst()
    }

    private static func isPlausible(_ head: [UInt8]) -> Bool {
        let id = head.fourCC(at: 0)
        if ["JUNK", "idx1", "LIST", "RIFF"].contains(id) || id.hasPrefix("ix") { return true }
        guard streamNumber(head) != nil else { return false }
        return ["dc", "db", "wb", "tx", "pc", "sb"].contains(String(id.suffix(2)))
    }

    private func resync(from offset: UInt64, end: UInt64) throws -> UInt64 {
        var cursor = offset
        let limit = min(end, offset + (4 << 20))
        while cursor + 8 <= limit {
            let window = try source.read(at: cursor, count: Int(min(UInt64(64 * 1024), limit - cursor)))
            guard window.count >= 8 else { break }
            for index in 0...(window.count - 8) where Self.isPlausible(Array(window[index..<(index + 8)])) {
                return cursor + UInt64(index)
            }
            cursor += UInt64(window.count - 7)
        }
        return end
    }

    private func handleChunk(number: Int, at offset: UInt64, size: UInt64) throws {
        guard var track = tracks[number] else { return }
        defer { tracks[number] = track }
        let slot = track.chunks
        let bytesBefore = track.bytes
        track.chunks += 1
        track.bytes += Int64(size)
        guard track.kind == .video || track.kind == .audio, size > 0, size < 128 << 20 else { return }
        let data = try source.read(at: offset, count: Int(size))
        let stream = info.streams[track.stream]

        if track.kind == .audio {
            let units: Int64
            if track.sampleSize > 0 {
                units = bytesBefore / track.sampleSize
            } else {
                units = slot
            }
            if var framer = track.framer {
                // A frame that began in an earlier chunk starts before this one.
                let carried = Int64(framer.pendingBytes)
                let frames = framer.push(data)
                track.framer = framer
                guard !frames.sizes.isEmpty else { return }
                var startUnits = units
                if track.sampleSize > 0 { startUnits = max(bytesBefore - carried, 0) / track.sampleSize }
                output.append(MediaPacket(stream: track.stream, data: frames.data,
                                          pts: track.time(units: track.start + startUnits), isKeyframe: true,
                                          frameSizes: frames.sizes.count > 1 ? frames.sizes : []))
            } else {
                output.append(MediaPacket(stream: track.stream, data: data,
                                          pts: track.time(units: track.start + units), isKeyframe: true))
            }
            return
        }

        let frameDuration = track.time(units: 1)
        switch stream.codec {
        case .h264, .hevc:
            let units: [ArraySlice<UInt8>]
            switch track.nalFormat {
            case .lengthPrefixed(let size) where !AnnexB.looksLikeAnnexB(data):
                units = AnnexB.lengthPrefixedUnits(data, lengthSize: size)
            default:
                units = AnnexB.nalUnits(data)
            }
            guard !units.isEmpty else { return }
            var display = slot
            var isKeyframe: Bool
            if stream.codec == .h264 {
                display = track.h264Order.displaySlot(forFrame: units, decodeSlot: slot)
                isKeyframe = units.contains { ($0.first ?? 0) & 0x1F == 5 }
            } else {
                isKeyframe = units.contains { (16...21).contains(Int((($0.first ?? 0) >> 1) & 0x3F)) }
            }
            if slot == 0 { isKeyframe = true }
            output.append(MediaPacket(stream: track.stream, data: AnnexB.lengthPrefixed(units),
                                      pts: track.time(units: track.start + display), duration: frameDuration,
                                      isKeyframe: isKeyframe))
        case .mpeg4Part2:
            output.append(MediaPacket(stream: track.stream, data: data, pts: track.time(units: track.start + slot),
                                      duration: frameDuration, isKeyframe: MPEG4Visual.startsWithIntraVOP(data)))
        default:
            output.append(MediaPacket(stream: track.stream, data: data, pts: track.time(units: track.start + slot),
                                      duration: frameDuration, isKeyframe: true))
        }
    }

    // MARK: Seeking

    func seek(to seconds: Double) throws {
        try loadIndex()
        guard let main = mainTrack ?? tracks.keys.min(), let track = tracks[main] else { return }
        if track.index.isEmpty {
            try scanSeek(to: seconds, main: main)
            return
        }
        let targetUnits = Int64(seconds * Double(track.rate) / Double(track.scale)) - track.start
        var chosen = 0
        if track.kind == .video {
            let limit = min(max(Int(targetUnits), 0), track.index.count - 1)
            chosen = (0...limit).reversed().first { track.index[$0].isKeyframe } ?? 0
        } else {
            chosen = min(max(Int(targetUnits), 0), track.index.count - 1)
        }
        let offset = track.index[chosen].offset
        output.removeAll()
        for number in tracks.keys {
            resetState(number)
            let entries = tracks[number]!.index
            var low = 0, high = entries.count
            while low < high {
                let mid = (low + high) / 2
                if entries[mid].offset < offset { low = mid + 1 } else { high = mid }
            }
            tracks[number]!.chunks = Int64(low)
            tracks[number]!.bytes = entries[..<low].reduce(0) { $0 + Int64($1.size) }
        }
        position = offset
        rangeIndex = moviRanges.firstIndex { $0.contains(offset) } ?? 0
    }

    /// Seeking in a file with no index: walk chunk headers from the start,
    /// counting chunks per stream, and stop at the last keyframe of the
    /// main stream before the target.
    private func scanSeek(to seconds: Double, main: Int) throws {
        rewind()
        var best: (offset: UInt64, range: Int, counts: [Int: (Int64, Int64)])?
        var counts = tracks.mapValues { _ in (Int64(0), Int64(0)) }
        var range = 0
        var offset = moviRanges[0].lowerBound
        let codec = info.streams[tracks[main]!.stream].codec
        scan: while range < moviRanges.count {
            while offset + 8 <= moviRanges[range].upperBound {
                let head = try source.read(at: offset, count: 8)
                guard head.count == 8, Self.isPlausible(head) else { break scan }
                let size = UInt64(head.le32(at: 4))
                if head.fourCC(at: 0) == "LIST" { offset += 12; continue }
                if let number = Self.streamNumber(head), let track = tracks[number] {
                    if number == main {
                        let time = track.time(units: track.start + counts[number]!.0).seconds
                        if time > seconds { break scan }
                        let prefix = try source.read(at: offset + 8, count: Int(min(size, 64)))
                        if size > 0, Self.isKeyframe(prefix, codec: codec) || track.kind == .audio {
                            best = (offset, range, counts)
                        }
                    }
                    counts[number]!.0 += 1
                    counts[number]!.1 += Int64(size)
                }
                offset += 8 + size + (size & 1)
            }
            range += 1
            if range < moviRanges.count { offset = moviRanges[range].lowerBound }
        }
        guard let best else { return }
        for (number, count) in best.counts {
            tracks[number]!.chunks = count.0
            tracks[number]!.bytes = count.1
        }
        position = best.offset
        rangeIndex = best.range
    }

    private static func isKeyframe(_ prefix: [UInt8], codec: MediaCodec) -> Bool {
        switch codec {
        case .h264:
            return AnnexB.nalUnits(prefix).contains { ($0.first ?? 0) & 0x1F == 5 }
                || AnnexB.lengthPrefixedUnits(prefix).contains { ($0.first ?? 0) & 0x1F == 5 }
        case .mpeg4Part2:
            return MPEG4Visual.startsWithIntraVOP(prefix)
        default:
            return true
        }
    }

    /// Per-stream chunk lists from the OpenDML indexes, or from `idx1`.
    private func loadIndex() throws {
        guard !indexLoaded else { return }
        indexLoaded = true
        var usedOpenDML = false
        for (number, track) in tracks where !track.superIndex.isEmpty {
            var entries: [IndexEntry] = []
            for part in track.superIndex.prefix(4096) {
                let bytes = try source.read(at: part.offset, count: Int(min(part.size, 64 << 20)))
                guard bytes.count >= 32, bytes.fourCC(at: 0).hasPrefix("ix") else { continue }
                let longsPerEntry = bytes.le16(at: 8)
                let count = Int(bytes.le32(at: 12))
                let base = bytes.le64(at: 20)
                guard longsPerEntry == 2 else { continue }
                var cursor = 32
                for _ in 0..<count where cursor + 8 <= bytes.count {
                    let rawSize = bytes.le32(at: cursor + 4)
                    let dataOffset = base + UInt64(bytes.le32(at: cursor))
                    if dataOffset >= 8 {
                        entries.append(IndexEntry(offset: dataOffset - 8, size: rawSize & 0x7FFF_FFFF,
                                                  isKeyframe: rawSize & 0x8000_0000 == 0))
                    }
                    cursor += 8
                }
            }
            tracks[number]!.index = entries
            usedOpenDML = usedOpenDML || !entries.isEmpty
        }
        guard !usedOpenDML, let idx1, idx1.size >= 16 else { return }
        let bytes = try source.read(at: idx1.offset, count: Int(min(idx1.size, 256 << 20)))
        let moviStart = moviRanges[0].lowerBound
        // Offsets count from the "movi" fourcc, except in files that
        // (against the spec) store absolute positions.
        let firstOffset = UInt64(bytes.le32(at: 8))
        let probe = try source.read(at: firstOffset, count: 4)
        let base: UInt64 = probe.count == 4 && Array(probe) == Array(bytes[0..<4]) && firstOffset >= moviStart ? 0 : moviStart - 4
        var lists: [Int: [IndexEntry]] = [:]
        var cursor = 0
        while cursor + 16 <= bytes.count {
            if let number = Self.streamNumber(Array(bytes[cursor..<(cursor + 4)])), tracks[number] != nil {
                lists[number, default: []].append(IndexEntry(offset: base + UInt64(bytes.le32(at: cursor + 8)),
                                                             size: bytes.le32(at: cursor + 12),
                                                             isKeyframe: bytes.le32(at: cursor + 4) & 0x10 != 0))
            }
            cursor += 16
        }
        for (number, list) in lists { tracks[number]!.index = list }
    }
}
