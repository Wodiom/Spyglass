import AVFoundation
import CoreMedia
import OSLog
import SpyglassKit

private let log = Logger(subsystem: "com.spyglass.app.preview", category: "media")

/// A demuxer plus the streams chosen to play, worked out off the main thread.
final class PreparedMedia: @unchecked Sendable {
    struct Track {
        var stream: MediaStream
        var format: CMFormatDescription
    }

    let url: URL
    let info: MediaInfo
    let demuxer: MediaDemuxer
    let video: Track?
    let audio: Track?
    /// Video and audio streams nothing on this Mac can decode.
    let undecodable: [MediaStream]

    init(url: URL, container: MediaContainer) throws {
        self.url = url
        let demuxer = try MediaFile.open(url, container: container)
        let info = demuxer.info
        self.demuxer = demuxer
        self.info = info
        var formats: [Int: CMFormatDescription] = [:]
        var undecodable: [MediaStream] = []
        for stream in info.streams where stream.kind == .video || stream.kind == .audio {
            if case .decodable(let format) = MediaDecoding.prepare(stream) {
                formats[stream.index] = format
            } else {
                undecodable.append(stream)
            }
        }
        func pick(_ kind: MediaStream.Kind) -> Track? {
            let candidates = info.streams.filter { $0.kind == kind && formats[$0.index] != nil }
            guard let stream = candidates.first(where: \.isDefault) ?? candidates.first else { return nil }
            return Track(stream: stream, format: formats[stream.index]!)
        }
        let video = pick(.video)
        let audio = pick(.audio)
        self.video = video
        self.audio = audio
        // A second audio track that can't play matters less when one can.
        self.undecodable = undecodable.filter { stream in
            stream.kind == .video ? video == nil : audio == nil
        }
    }
}

/// Plays a `PreparedMedia` through AVSampleBufferDisplayLayer and
/// AVSampleBufferAudioRenderer on one synchronizer clock; the system
/// decoders do the decoding. Packets are read and enqueued on a private
/// serial queue as the renderers ask for them, so the main thread never
/// waits on the file, and at most `maxQueuedBytes` of packets read ahead
/// for one stream sit waiting for the other.
final class MediaPlayback: @unchecked Sendable {

    let media: PreparedMedia
    let displayLayer: AVSampleBufferDisplayLayer?
    private let videoRenderer: AVSampleBufferVideoRenderer?
    private let audioRenderer: AVSampleBufferAudioRenderer?
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let queue = DispatchQueue(label: "com.spyglass.app.preview.media", qos: .userInitiated)
    private var timeObserver: Any?

    /// Main-thread callbacks.
    var onTime: ((Double) -> Void)?
    var onEnded: (() -> Void)?
    var onFailure: ((String) -> Void)?

    // Everything below belongs to `queue`.
    private var videoPackets: [MediaPacket] = []
    private var audioPackets: [MediaPacket] = []
    private var queuedBytes = 0
    private var reachedEnd = false
    private var needsKeyframe = true
    /// Frames ending before this time decode but don't show (after a seek).
    private var skipUntil: CMTime = .zero
    /// The rate to start the clock at once the renderers hold some data.
    private var pendingStart: (rate: Float, time: CMTime)?
    private var enqueuedSincePreroll = 0
    private var videoStalled = false
    private var audioStalled = false
    private var stopped = false
    private var failed = false

    private let lock = NSLock()
    private var pendingSeek: Double?
    /// The latest presentation end enqueued, for spotting the end of playback.
    private var lastEnd: Double = 0
    private var endIsQueued = false

    private static let maxQueuedBytes = 48 << 20
    private static let maxQueuedPackets = 3000

    init(media: PreparedMedia) {
        self.media = media
        if media.video != nil {
            let layer = AVSampleBufferDisplayLayer()
            layer.videoGravity = .resizeAspect
            layer.backgroundColor = .clear
            displayLayer = layer
            videoRenderer = layer.sampleBufferRenderer
            synchronizer.addRenderer(layer.sampleBufferRenderer)
        } else {
            displayLayer = nil
            videoRenderer = nil
        }
        // The initializer can return nil when CoreMedia's routing service is
        // out of reach (a sandbox without the mach-lookup exception). Swift
        // treats the plain initializer as non-failable, so go through
        // `perform` to see the nil and fall back to silent video.
        if media.audio != nil,
           let renderer = AVSampleBufferAudioRenderer.perform(NSSelectorFromString("new"))?
               .takeRetainedValue() as? AVSampleBufferAudioRenderer {
            audioRenderer = renderer
            synchronizer.addRenderer(renderer)
        } else {
            audioRenderer = nil
        }
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
    }

    var duration: Double? { media.info.duration }

    var currentTime: Double {
        let time = synchronizer.currentTime()
        return time.isNumeric ? max(time.seconds, 0) : 0
    }

    var isMuted: Bool {
        get { audioRenderer?.isMuted ?? true }
        set { audioRenderer?.isMuted = newValue }
    }

    var hasAudio: Bool { audioRenderer != nil }

    // MARK: Control (main thread)

    /// Starts reading and, when `playing`, the clock once data is in.
    func start(playing: Bool) {
        timeObserver = synchronizer.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) {
            [weak self] _ in self?.tick()
        }
        queue.async { [self] in
            pendingStart = (playing ? 1 : 0, .zero)
            enqueuedSincePreroll = 0
            requestData()
        }
    }

    func play() {
        if isAtEnd {
            seek(to: 0, thenPlay: true)
        } else {
            synchronizer.rate = 1
        }
    }

    func pause() {
        synchronizer.rate = 0
    }

    var isPlaying: Bool { synchronizer.rate != 0 }

    var isAtEnd: Bool {
        lock.lock(); defer { lock.unlock() }
        guard endIsQueued else { return false }
        return currentTime >= lastEnd - 0.05
    }

    /// Seeks to `seconds`. Calls made while an earlier seek is still
    /// running collapse into the latest one, so scrubbing stays responsive.
    func seek(to seconds: Double, thenPlay: Bool? = nil) {
        let playing = isPlaying
        synchronizer.rate = 0
        lock.lock()
        let alreadyPending = pendingSeek != nil
        // A seek that lands while another is pending keeps its play state.
        pendingRate = thenPlay.map { $0 ? 1 : 0 } ?? (alreadyPending ? pendingRate : (playing ? 1 : 0))
        pendingSeek = seconds
        endIsQueued = false
        lock.unlock()
        guard !alreadyPending else { return }
        queue.async { [self] in performSeek() }
    }

    /// The rate to resume at after the pending seek; guarded by `lock`.
    private var pendingRate: Float = 0

    /// Stops everything and lets go of the file. Safe to call twice.
    func stop() {
        guard !stopped else { return }
        stopped = true
        if let timeObserver { synchronizer.removeTimeObserver(timeObserver) }
        timeObserver = nil
        synchronizer.rate = 0
        videoRenderer?.stopRequestingMediaData()
        audioRenderer?.stopRequestingMediaData()
        videoRenderer?.flush()
        audioRenderer?.flush()
        if let videoRenderer { synchronizer.removeRenderer(videoRenderer, at: .zero) }
        if let audioRenderer { synchronizer.removeRenderer(audioRenderer, at: .zero) }
        queue.async { [self] in
            videoPackets.removeAll()
            audioPackets.removeAll()
        }
    }

    private func tick() {
        guard !stopped else { return }
        onTime?(currentTime)
        if let renderer = videoRenderer, renderer.status == .failed, !failed {
            failed = true
            log.error("Video renderer failed for \(self.media.url.lastPathComponent, privacy: .public)")
            onFailure?("This video can't be played.")
        }
        if isPlaying, isAtEnd {
            synchronizer.rate = 0
            onEnded?()
        }
    }

    // MARK: Feeding (queue)

    private func requestData() {
        guard !stopped else { return }
        videoRenderer?.requestMediaDataWhenReady(on: queue) { [weak self] in self?.pump() }
        audioRenderer?.requestMediaDataWhenReady(on: queue) { [weak self] in self?.pump() }
    }

    private func performSeek() {
        lock.lock()
        guard let target = pendingSeek else { lock.unlock(); return }
        pendingSeek = nil
        let rate = pendingRate
        lastEnd = 0
        lock.unlock()
        guard !stopped else { return }
        videoRenderer?.stopRequestingMediaData()
        audioRenderer?.stopRequestingMediaData()
        videoRenderer?.flush()
        audioRenderer?.flush()
        do {
            try media.demuxer.seek(to: target)
        } catch {
            log.error("Seek failed: \(String(describing: error), privacy: .public)")
        }
        videoPackets.removeAll()
        audioPackets.removeAll()
        queuedBytes = 0
        reachedEnd = false
        needsKeyframe = true
        videoStalled = false
        audioStalled = false
        let time = CMTime(seconds: target, preferredTimescale: 90_000)
        skipUntil = time
        pendingStart = (rate, time)
        enqueuedSincePreroll = 0
        synchronizer.setRate(0, time: time)
        requestData()
        // Another seek may have arrived while this one ran.
        lock.lock()
        let again = pendingSeek != nil
        lock.unlock()
        if again { performSeek() }
    }

    private func pump() {
        guard !stopped else { return }
        lock.lock()
        let seeking = pendingSeek != nil
        lock.unlock()
        guard !seeking else { return }

        var enqueuedAudio = false
        if let renderer = videoRenderer, let track = media.video {
            while renderer.isReadyForMoreMediaData, let packet = next(for: track.stream.index) {
                enqueue(packet, format: track.format, on: renderer, isVideo: true)
            }
            if renderer.isReadyForMoreMediaData { idle(video: true) }
        }
        if let renderer = audioRenderer, let track = media.audio {
            while renderer.isReadyForMoreMediaData, let packet = next(for: track.stream.index) {
                enqueue(packet, format: track.format, on: renderer, isVideo: false)
                enqueuedAudio = true
            }
            if renderer.isReadyForMoreMediaData { idle(video: false) }
        }
        // Draining one stream's queue may let the other read on.
        if enqueuedAudio, videoStalled, queuedBytes < Self.maxQueuedBytes {
            videoStalled = false
            videoRenderer?.requestMediaDataWhenReady(on: queue) { [weak self] in self?.pump() }
        }
        startClockIfReady()
    }

    /// A renderer wants data there isn't: at the end, stop asking; when
    /// the other stream's backlog is full, wait for it to drain.
    private func idle(video: Bool) {
        let renderer: AVQueuedSampleBufferRendering? = video ? videoRenderer : audioRenderer
        renderer?.stopRequestingMediaData()
        if reachedEnd, videoPackets.isEmpty, audioPackets.isEmpty {
            lock.lock()
            endIsQueued = true
            lock.unlock()
        } else if video {
            videoStalled = true
        } else {
            audioStalled = true
            // Audio never waits long: video drains as the clock runs.
            queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.audioStalled, !self.stopped else { return }
                self.audioStalled = false
                self.audioRenderer?.requestMediaDataWhenReady(on: self.queue) { [weak self] in self?.pump() }
            }
        }
    }

    private func startClockIfReady() {
        guard let start = pendingStart else { return }
        let enough = media.video != nil ? enqueuedSincePreroll >= 3 : enqueuedSincePreroll >= 8
        guard enough || reachedEnd else { return }
        pendingStart = nil
        synchronizer.setRate(start.rate, time: start.time)
    }

    /// The next packet for `stream`, reading ahead and parking the other
    /// stream's packets as needed.
    private func next(for stream: Int) -> MediaPacket? {
        let isVideo = stream == media.video?.stream.index
        if isVideo, !videoPackets.isEmpty { return take(&videoPackets) }
        if !isVideo, !audioPackets.isEmpty { return take(&audioPackets) }
        while !reachedEnd, queuedBytes < Self.maxQueuedBytes, videoPackets.count + audioPackets.count < Self.maxQueuedPackets {
            let packet: MediaPacket?
            do {
                packet = try media.demuxer.nextPacket()
            } catch {
                log.error("Read failed: \(String(describing: error), privacy: .public)")
                packet = nil
            }
            guard let packet else {
                reachedEnd = true
                break
            }
            if packet.stream == media.video?.stream.index {
                if needsKeyframe {
                    guard packet.isKeyframe else { continue }
                    needsKeyframe = false
                }
                if isVideo { return packet }
                videoPackets.append(packet)
                queuedBytes += packet.data.count
            } else if packet.stream == media.audio?.stream.index {
                // Audio from before a seek target only delays the picture.
                if packet.pts.isNumeric, CMTimeCompare(packet.pts, skipUntil - CMTime(value: 1, timescale: 20)) < 0 { continue }
                if !isVideo { return packet }
                audioPackets.append(packet)
                queuedBytes += packet.data.count
            }
        }
        return nil
    }

    private func take(_ packets: inout [MediaPacket]) -> MediaPacket {
        let packet = packets.removeFirst()
        queuedBytes -= packet.data.count
        return packet
    }

    private func enqueue(_ packet: MediaPacket, format: CMFormatDescription,
                         on renderer: AVQueuedSampleBufferRendering, isVideo: Bool) {
        guard let sample = MediaDecoding.sampleBuffer(for: packet, format: format) else { return }
        if isVideo, packet.pts.isNumeric {
            let end = packet.duration.isNumeric ? packet.pts + packet.duration : packet.pts
            if CMTimeCompare(end, skipUntil) <= 0 {
                setAttachment(kCMSampleAttachmentKey_DoNotDisplay, on: sample)
            }
        }
        renderer.enqueue(sample)
        enqueuedSincePreroll += 1
        if packet.pts.isNumeric {
            let end = (packet.duration.isNumeric ? packet.pts + packet.duration : packet.pts).seconds
            lock.lock()
            lastEnd = max(lastEnd, end)
            lock.unlock()
        }
    }

    private func setAttachment(_ key: CFString, on sample: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0 else { return }
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dictionary, Unmanaged.passUnretained(key).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
}
