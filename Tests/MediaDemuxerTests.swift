import AudioToolbox
import CoreMedia
import XCTest
@testable import SpyglassKit

/// Demuxers, decoder setup and thumbnails against the small ffmpeg-made
/// samples in samples/formats (3 s, 25 fps, a keyframe every second).
final class MediaDemuxerTests: XCTestCase {

    private func sample(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("samples/formats/\(name)")
    }

    private func open(_ name: String, _ container: MediaContainer) throws -> MediaDemuxer {
        try MediaFile.open(sample(name), container: container)
    }

    private func packets(_ demuxer: MediaDemuxer, limit: Int = 10_000) throws -> [MediaPacket] {
        var result: [MediaPacket] = []
        while result.count < limit, let packet = try demuxer.nextPacket() { result.append(packet) }
        return result
    }

    /// Presentation times of a stream's packets, in decode order.
    private func times(_ packets: [MediaPacket], stream: Int) -> [Double] {
        packets.filter { $0.stream == stream }.map { ($0.pts.seconds * 1000).rounded() / 1000 }
    }

    private let frameSlots = (0..<75).map { (Double($0) * 40).rounded() / 1000 }

    // MARK: Matroska

    func testMatroskaH264AAC() throws {
        let demuxer = try open("h264-aac.mkv", .matroska)
        let info = demuxer.info
        XCTAssertEqual(info.formatName, "Matroska")
        XCTAssertEqual(info.duration ?? 0, 3.02, accuracy: 0.05)
        XCTAssertEqual(info.streams.count, 2)
        let video = info.streams[0], audio = info.streams[1]
        XCTAssertEqual(video.codec, .h264)
        XCTAssertEqual(video.width, 320)
        XCTAssertEqual(video.height, 240)
        XCTAssertEqual(video.frameRate ?? 0, 25, accuracy: 0.01)
        XCTAssertEqual(video.name, "Main video")
        XCTAssertEqual(video.extradata.first, 1, "avcC")
        XCTAssertEqual(audio.codec, .aac)
        XCTAssertEqual(audio.sampleRate, 48000)
        XCTAssertEqual(audio.channels, 2)
        XCTAssertEqual(audio.language, "eng")

        let all = try packets(demuxer)
        let videoTimes = times(all, stream: 0)
        XCTAssertEqual(videoTimes.sorted(), frameSlots)
        XCTAssertNotEqual(videoTimes, videoTimes.sorted(), "B-frames arrive out of display order")
        XCTAssertEqual(all.filter { $0.stream == 0 && $0.isKeyframe }.map { $0.pts.seconds }, [0, 1, 2])
        XCTAssertFalse(all.filter { $0.stream == 1 }.isEmpty)
    }

    func testMatroskaHEVCAC3() throws {
        let info = try open("hevc-ac3.mkv", .matroska).info
        XCTAssertEqual(info.streams.map(\.codec), [.hevc, .ac3])
        XCTAssertEqual(info.streams[0].extradata.first, 1, "hvcC")
        XCTAssertEqual(info.streams[1].channels, 1)
    }

    func testWebMVP9OpusBuildsVPCodecConfiguration() throws {
        let info = try open("vp9-opus.webm", .matroska).info
        XCTAssertEqual(info.formatName, "WebM")
        XCTAssertEqual(info.streams.map(\.codec), [.vp9, .opus])
        let vpcC = info.streams[0].extradata
        XCTAssertEqual(vpcC.count, 12)
        XCTAssertEqual(vpcC[4], 0, "profile 0")
        XCTAssertEqual(vpcC[6] >> 4, 8, "8-bit")
        XCTAssertEqual(Array(info.streams[1].extradata.prefix(8)), Array("OpusHead".utf8))
    }

    func testMatroskaSeekUsesCues() throws {
        let demuxer = try open("h264-aac.mkv", .matroska)
        try demuxer.seek(to: 2.3)
        let next = try packets(demuxer, limit: 200).first { $0.stream == 0 }
        XCTAssertEqual(next?.pts.seconds, 2)
        XCTAssertEqual(next?.isKeyframe, true)
    }

    /// Live WebM: no Cues, no duration, clusters of unknown size.
    func testLiveWebMWithoutCues() throws {
        let demuxer = try open("vp9-live.webm", .matroska)
        XCTAssertEqual(demuxer.info.duration ?? 0, 2.96, accuracy: 0.05, "read from the last cluster")
        XCTAssertEqual(times(try packets(demuxer), stream: 0).count, 75)
        try demuxer.seek(to: 1.5)
        let next = try packets(demuxer, limit: 200).first { $0.stream == 0 }
        XCTAssertEqual(next?.pts.seconds ?? -1, 1, accuracy: 0.001, "bisected to the cluster holding 1.5 s")
        XCTAssertEqual(next?.isKeyframe, true)
    }

    func testMatroskaAudioOnly() throws {
        let info = try open("audio.mka", .matroska).info
        XCTAssertEqual(info.title, "Test tone")
        XCTAssertEqual(info.duration ?? 0, 3, accuracy: 0.05)
        XCTAssertEqual(info.streams.map(\.codec), [.flac])
        XCTAssertEqual(info.streams[0].sampleRate, 44100)
        XCTAssertEqual(info.streams[0].extradata.count, 38, "STREAMINFO block without the fLaC marker")
    }

    func testUnlacing() {
        // Xiph lacing: 3 frames of 2, 300 and 1 bytes.
        let xiph: [UInt8] = [2, 2, 255, 45] + [UInt8](repeating: 1, count: 2) + [UInt8](repeating: 2, count: 300) + [3]
        XCTAssertEqual(MatroskaDemuxer.unlace(xiph, from: 0, lacing: 1)?.map(\.count), [2, 300, 1])
        // EBML lacing: first size 4, then a signed vint of +2 (0xC1: 65 less the
        // one-byte bias of 63); the last frame gets the rest.
        let ebml: [UInt8] = [2, 0x84, 0xC1] + [UInt8](repeating: 0, count: 4 + 6 + 5)
        XCTAssertEqual(MatroskaDemuxer.unlace(ebml, from: 0, lacing: 3)?.map(\.count), [4, 6, 5])
        // Fixed lacing splits evenly and refuses uneven data.
        XCTAssertEqual(MatroskaDemuxer.unlace([1] + [UInt8](repeating: 0, count: 8), from: 0, lacing: 2)?.map(\.count), [4, 4])
        XCTAssertNil(MatroskaDemuxer.unlace([1] + [UInt8](repeating: 0, count: 7), from: 0, lacing: 2))
    }

    // MARK: AVI

    /// Frames come in decode order with no timestamps; display order is
    /// rebuilt from H.264 picture order counts (B-pyramid here).
    func testAVIH264DisplayOrderFromPictureOrderCount() throws {
        let demuxer = try open("h264.avi", .avi)
        let info = demuxer.info
        XCTAssertEqual(info.formatName, "AVI")
        XCTAssertEqual(info.duration ?? 0, 3, accuracy: 0.01)
        XCTAssertEqual(info.streams.map(\.codec), [.h264])
        XCTAssertEqual(info.streams[0].extradata.first, 1, "Annex B parameter sets turned into avcC")
        let all = try packets(demuxer)
        let videoTimes = times(all, stream: 0)
        XCTAssertEqual(videoTimes.sorted(), frameSlots)
        XCTAssertNotEqual(videoTimes, videoTimes.sorted())
        // Samples are length-prefixed for the decoder.
        let first = try XCTUnwrap(all.first?.data)
        XCTAssertEqual(Int(first.be32(at: 0)) + 4 <= first.count, true)
        XCTAssertFalse(AnnexB.looksLikeAnnexB(first))
    }

    /// Simple Profile MPEG-4 Part 2 (what macOS decodes) with chunked MP3.
    func testAVIMPEG4SimpleProfileAndMP3() throws {
        let demuxer = try open("mpeg4-mp3.avi", .avi)
        let info = demuxer.info
        XCTAssertEqual(info.streams.map(\.codec), [.mpeg4Part2, .mp3])
        XCTAssertEqual(info.streams[0].codecTag, "FMP4")
        XCTAssertEqual(info.streams[0].profileName, "Simple")
        XCTAssertEqual(info.streams[1].sampleRate, 48000)
        guard case .decodable = MediaDecoding.prepare(info.streams[0]) else { return XCTFail("Simple Profile decodes") }
        let all = try packets(demuxer)
        // The encoder left the second chunk empty (a repeated frame) and
        // wrote 76 slots.
        XCTAssertEqual(times(all, stream: 0), (frameSlots + [3.0]).filter { $0 != 0.04 })
        XCTAssertEqual(all.filter { $0.stream == 0 && $0.isKeyframe }.count, 3)
        let audio = all.filter { $0.stream == 1 }
        let mp3Frames = audio.reduce(0) { $0 + max($1.frameSizes.count, 1) }
        XCTAssertEqual(Double(mp3Frames) * 1152 / 48000, 3, accuracy: 0.1)
    }

    /// Xvid-style Advanced Simple Profile (B-frames): listed, named, and
    /// reported as undecodable instead of showing garbage.
    func testAVIMPEG4AdvancedSimpleIsUndecodable() throws {
        let stream = try XCTUnwrap(open("mpeg4-asp.avi", .avi).info.videoStreams.first)
        XCTAssertEqual(stream.codecTag, "XVID")
        XCTAssertEqual(stream.profileName, "Advanced Simple")
        guard case .undecodable = MediaDecoding.prepare(stream) else { return XCTFail("macOS has no ASP decoder") }
    }

    func testAVISeekUsesIndex() throws {
        let demuxer = try open("mpeg4-mp3.avi", .avi)
        XCTAssertTrue(demuxer.seeksCheaply)
        try demuxer.seek(to: 2.5)
        let after = try packets(demuxer, limit: 100)
        let video = try XCTUnwrap(after.first { $0.stream == 0 })
        XCTAssertTrue(video.isKeyframe)
        XCTAssertLessThanOrEqual(video.pts.seconds, 2.5)
        XCTAssertGreaterThan(video.pts.seconds, 1.5)
        let audio = try XCTUnwrap(after.first { $0.stream == 1 })
        XCTAssertEqual(audio.pts.seconds, video.pts.seconds, accuracy: 0.2, "audio clock picks up at the same spot")
    }

    // MARK: FLV

    func testFLVH264AACWithKeyframeIndex() throws {
        let demuxer = try open("h264-aac.flv", .flv)
        let info = demuxer.info
        XCTAssertEqual(info.formatName, "Flash Video")
        XCTAssertEqual(info.duration ?? 0, 3.08, accuracy: 0.05)
        XCTAssertEqual(info.streams.map(\.codec), [.h264, .aac])
        XCTAssertEqual(info.streams[0].extradata.first, 1)
        XCTAssertEqual(info.streams[1].sampleRate, 48000)
        XCTAssertTrue(demuxer.seeksCheaply, "onMetaData lists keyframes")
        let all = try packets(demuxer)
        XCTAssertEqual(times(all, stream: 0).sorted(), frameSlots.map { (($0 + 0.08) * 1000).rounded() / 1000 })
        try demuxer.seek(to: 2.5)
        let next = try packets(demuxer, limit: 100).first { $0.stream == 0 }
        XCTAssertEqual(next?.isKeyframe, true)
        XCTAssertEqual(next?.pts.seconds ?? 0, 2.08, accuracy: 0.001)
    }

    /// Nothing in this file decodes: the renderer shows the info card.
    func testFLVSorensonAndNellymoserAreListedButUndecodable() throws {
        let demuxer = try open("sorenson.flv", .flv)
        let video = try XCTUnwrap(demuxer.info.videoStreams.first)
        let audio = try XCTUnwrap(demuxer.info.audioStreams.first)
        XCTAssertEqual(video.codecName, "Sorenson Spark")
        XCTAssertEqual(audio.codecName, "Nellymoser")
        XCTAssertEqual(audio.sampleRate, 22050)
        guard case .undecodable = MediaDecoding.prepare(video) else { return XCTFail("Sorenson has no system decoder") }
        guard case .undecodable = MediaDecoding.prepare(audio) else { return XCTFail("Nellymoser has no system decoder") }
        XCTAssertFalse(demuxer.seeksCheaply)
        try demuxer.seek(to: 1.5)
        let next = try packets(demuxer, limit: 100).first { $0.stream == video.index }
        XCTAssertEqual(next?.isKeyframe, true, "keyframes found by scanning tag headers")
        XCTAssertEqual(next?.pts.seconds ?? 0, 1.006, accuracy: 0.001)
    }

    // MARK: Decoding

    func testThumbnailsForEveryDecodableSample() {
        let decodable: [(String, MediaContainer)] = [
            ("h264-aac.mkv", .matroska), ("hevc-ac3.mkv", .matroska), ("vp9-opus.webm", .matroska),
            ("vp9-live.webm", .matroska), ("mpeg4-mp3.avi", .avi), ("h264.avi", .avi), ("h264-aac.flv", .flv),
        ]
        for (name, container) in decodable {
            let image = MediaThumbnail.firstFrame(of: sample(name), container: container, maxPixelSize: 200)
            XCTAssertNotNil(image, name)
            XCTAssertLessThanOrEqual(max(image?.width ?? 0, image?.height ?? 0), 200, name)
        }
        XCTAssertNil(MediaThumbnail.firstFrame(of: sample("sorenson.flv"), container: .flv, maxPixelSize: 200))
        XCTAssertNil(MediaThumbnail.firstFrame(of: sample("audio.mka"), container: .matroska, maxPixelSize: 200))
    }

    /// Every audio codec in the samples decodes to sound, through the same
    /// format descriptions and sample buffers the player enqueues.
    func testAudioDecodesToSound() throws {
        let files: [(String, MediaContainer, MediaCodec)] = [
            ("h264-aac.mkv", .matroska, .aac), ("hevc-ac3.mkv", .matroska, .ac3), ("vp9-opus.webm", .matroska, .opus),
            ("audio.mka", .matroska, .flac), ("mpeg4-mp3.avi", .avi, .mp3), ("h264-aac.flv", .flv, .aac),
        ]
        for (name, container, codec) in files {
            let demuxer = try open(name, container)
            let stream = try XCTUnwrap(demuxer.info.audioStreams.first, name)
            XCTAssertEqual(stream.codec, codec, name)
            guard case .decodable(let format) = MediaDecoding.prepare(stream) else {
                XCTFail("\(name): \(codec) should be decodable")
                continue
            }
            let packets = try packets(demuxer, limit: 400).filter { $0.stream == stream.index }.prefix(40)
            let peak = try decodePeak(Array(packets), format: format)
            XCTAssertGreaterThan(peak, 0.05, "\(name) decodes to silence")
        }
    }

    /// The loudest sample after decoding `packets` with AudioConverter.
    private func decodePeak(_ packets: [MediaPacket], format: CMFormatDescription) throws -> Float {
        var source = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee)
        let channels = source.mChannelsPerFrame
        var destination = AudioStreamBasicDescription(
            mSampleRate: source.mSampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4 * channels,
            mFramesPerPacket: 1, mBytesPerFrame: 4 * channels, mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
        var converter: AudioConverterRef?
        XCTAssertEqual(AudioConverterNew(&source, &destination, &converter), noErr)
        let audioConverter = try XCTUnwrap(converter)
        defer { AudioConverterDispose(audioConverter) }
        var cookieSize = 0
        if let cookie = CMAudioFormatDescriptionGetMagicCookie(format, sizeOut: &cookieSize), cookieSize > 0 {
            AudioConverterSetProperty(audioConverter, kAudioConverterDecompressionMagicCookie, UInt32(cookieSize), cookie)
        }

        /// Holds the packet the converter is reading until it asks for the next.
        final class Feed {
            var buffers: [CMSampleBuffer]
            var bytes: UnsafeMutableRawPointer?
            var descriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
            init(_ buffers: [CMSampleBuffer]) { self.buffers = buffers }
            func release() {
                bytes?.deallocate()
                descriptions?.deallocate()
                bytes = nil
                descriptions = nil
            }
            deinit { release() }
        }
        let feed = Feed(packets.compactMap { MediaDecoding.sampleBuffer(for: $0, format: format) })
        var peak: Float = 0
        let frames: UInt32 = 4096
        var output = [Float](repeating: 0, count: Int(frames * channels))
        while true {
            var count = frames
            let status = output.withUnsafeMutableBytes { raw -> OSStatus in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: channels, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
                return AudioConverterFillComplexBuffer(audioConverter, { _, packetCount, data, descriptions, user in
                    let feed = Unmanaged<Feed>.fromOpaque(user!).takeUnretainedValue()
                    guard !feed.buffers.isEmpty else { packetCount.pointee = 0; return -1 }
                    let buffer = feed.buffers.removeFirst()
                    feed.release()
                    let block = CMSampleBufferGetDataBuffer(buffer)!
                    let length = CMBlockBufferGetDataLength(block)
                    let bytes = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: 16)
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: bytes)
                    feed.bytes = bytes
                    var byteSize = 0
                    CMSampleBufferGetAudioStreamPacketDescriptions(buffer, allocatedSize: 0, packetDescriptionsOut: nil,
                                                                   packetDescriptionsSizeNeededOut: &byteSize)
                    let size = byteSize / MemoryLayout<AudioStreamPacketDescription>.size
                    if size > 0 {
                        let list = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: size)
                        CMSampleBufferGetAudioStreamPacketDescriptions(buffer, allocatedSize: byteSize, packetDescriptionsOut: list,
                                                                       packetDescriptionsSizeNeededOut: nil)
                        feed.descriptions = list
                        packetCount.pointee = UInt32(size)
                    } else {
                        packetCount.pointee = UInt32(CMSampleBufferGetNumSamples(buffer))
                    }
                    data.pointee.mBuffers.mData = bytes
                    data.pointee.mBuffers.mDataByteSize = UInt32(length)
                    descriptions?.pointee = feed.descriptions
                    return noErr
                }, Unmanaged.passUnretained(feed).toOpaque(), &count, &list, nil)
            }
            for value in output.prefix(Int(count * channels)) { peak = max(peak, abs(value)) }
            if count == 0 || (status != noErr && status != -1) { break }
            if status == -1 && count < frames { break }
        }
        return peak
    }
}
