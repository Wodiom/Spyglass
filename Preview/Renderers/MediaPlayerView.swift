import AppKit
import AVFoundation
import SwiftUI
import VideoToolbox
import SpyglassKit

/// Player state the SwiftUI controls bind to.
@MainActor
final class MediaPlayerModel: ObservableObject {
    @Published private(set) var time: Double = 0
    @Published private(set) var duration: Double
    @Published private(set) var isPlaying = false
    @Published var isMuted = false {
        didSet { playback.isMuted = isMuted }
    }
    @Published var showsDetails = false {
        didSet { scheduleHide() }
    }
    @Published private(set) var controlsVisible = true
    @Published private(set) var failure: String?
    var hoveringControls = false {
        didSet { if hoveringControls { revealControls() } else { scheduleHide() } }
    }

    let playback: MediaPlayback
    let details: [BundleCard.Section]
    private var scrubbing = false
    private var resumeAfterScrub = false
    private var hideTask: Task<Void, Never>?

    init(playback: MediaPlayback, details: [BundleCard.Section]) {
        self.playback = playback
        self.details = details
        duration = playback.duration ?? 0
        playback.onTime = { [weak self] seconds in self?.update(time: seconds) }
        playback.onEnded = { [weak self] in
            guard let self else { return }
            isPlaying = false
            time = duration
            revealControls()
        }
        playback.onFailure = { [weak self] message in self?.failure = message }
    }

    var hasAudio: Bool { playback.hasAudio }
    var canSeek: Bool { duration > 0 }

    private func update(time seconds: Double) {
        if !scrubbing {
            // Files without a declared duration grow it as they play.
            if seconds > duration, playback.duration == nil { duration = seconds }
            time = duration > 0 ? min(seconds, duration) : seconds
        }
        let playing = playback.isPlaying || (scrubbing && resumeAfterScrub)
        if playing != isPlaying {
            isPlaying = playing
            if playing { scheduleHide() } else { revealControls() }
        }
    }

    func togglePlay() {
        if playback.isPlaying {
            playback.pause()
            isPlaying = false
            revealControls()
        } else {
            playback.play()
            isPlaying = true
            scheduleHide()
        }
    }

    func scrubbingChanged(_ editing: Bool) {
        if editing {
            if !scrubbing { resumeAfterScrub = playback.isPlaying }
            scrubbing = true
            revealControls()
        } else {
            scrubbing = false
            playback.seek(to: time, thenPlay: resumeAfterScrub)
            scheduleHide()
        }
    }

    func scrub(to seconds: Double) {
        time = seconds
        playback.seek(to: seconds, thenPlay: false)
    }

    func skip(by seconds: Double) {
        guard canSeek else { return }
        let target = min(max(time + seconds, 0), duration)
        time = target
        playback.seek(to: target)
        revealControls()
    }

    func revealControls() {
        if !controlsVisible { withAnimation(.easeOut(duration: 0.15)) { controlsVisible = true } }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard isPlaying, playback.displayLayer != nil else { return }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, !Task.isCancelled, isPlaying, !scrubbing, !hoveringControls, !showsDetails else { return }
            withAnimation(.easeIn(duration: 0.3)) { self.controlsVisible = false }
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }

    nonisolated static func clock(_ seconds: Double, reference: Double) -> String {
        let total = Int(max(seconds, 0).rounded(.down))
        let hours = total / 3600, minutes = total / 60 % 60, secs = total % 60
        if reference >= 3600 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%d:%02d", total / 60, secs)
    }
}

// MARK: - Host view

/// The player: video with floating controls, or a centered audio layout.
/// Starts playing once it's on screen and stops for good shortly after it
/// leaves its window, which is how Quick Look closes a preview.
@MainActor
final class MediaPlayerView: NSView {
    private let model: MediaPlayerModel
    private let playback: MediaPlayback
    private var surface: VideoSurfaceView?
    private var started = false
    private var stopped = false

    init(playback: MediaPlayback, details: [BundleCard.Section], title: String, subtitle: String, icon: NSImage) {
        self.playback = playback
        model = MediaPlayerModel(playback: playback, details: details)
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 400))

        let overlay: NSView
        if let layer = playback.displayLayer {
            wantsLayer = true
            layer.frame = bounds
            let surface = VideoSurfaceView(displayLayer: layer)
            self.surface = surface
            pin(surface)
            overlay = NSHostingView(rootView: MediaVideoOverlay(model: model))
            loadPoster(for: playback.media)
        } else {
            overlay = NSHostingView(rootView: MediaAudioLayout(model: model, title: title, subtitle: subtitle, icon: icon))
        }
        pin(overlay)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    private func pin(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    private func loadPoster(for media: PreparedMedia) {
        let url = media.url
        let container = media.info.container
        Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) {
                MediaThumbnail.posterFrame(of: url, container: container, maxPixelSize: 1920)
            }.value
            self?.surface?.poster = image
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard !stopped else { return }
        if window != nil {
            if !started {
                started = true
                playback.start(playing: true)
            }
            window?.makeFirstResponder(self)
        } else if started {
            playback.pause()
            // Quick Look can move a preview between windows (full screen);
            // only a view that stays off-screen is finished.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, window == nil, !stopped else { return }
                stopped = true
                playback.stop()
            }
        }
    }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49: model.togglePlay()                      // space
        case 123: model.skip(by: -5)                     // left arrow
        case 124: model.skip(by: 5)                      // right arrow
        default:
            if event.charactersIgnoringModifiers?.lowercased() == "m", model.hasAudio {
                model.isMuted.toggle()
            } else {
                super.keyDown(with: event)
            }
        }
    }
}

/// Hosts the display layer, and draws the decoded poster (or, while
/// paused, the frame on screen) underneath it. The drawing is what view
/// snapshots capture; on screen the layer covers it once frames arrive.
final class VideoSurfaceView: NSView {
    private let displayLayer: AVSampleBufferDisplayLayer

    var poster: CGImage? {
        didSet { needsDisplay = true }
    }

    init(displayLayer: AVSampleBufferDisplayLayer) {
        self.displayLayer = displayLayer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(displayLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override var isOpaque: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        guard let image = displayedFrame() ?? poster, let context = NSGraphicsContext.current?.cgContext else { return }
        let size = CGSize(width: image.width, height: image.height)
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let drawn = CGSize(width: size.width * scale, height: size.height * scale)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (bounds.width - drawn.width) / 2, y: (bounds.height - drawn.height) / 2,
                                       width: drawn.width, height: drawn.height))
    }

    /// The frame the layer shows; only available while paused.
    private func displayedFrame() -> CGImage? {
        guard #available(macOS 14.4, *), let buffer = displayLayer.sampleBufferRenderer.displayedPixelBuffer() else {
            return nil
        }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        return image
    }
}

// MARK: - SwiftUI

private struct MediaVideoOverlay: View {
    @ObservedObject var model: MediaPlayerModel

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { model.togglePlay() }
            if let failure = model.failure {
                Text(failure)
                    .font(.callout)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            MediaControls(model: model)
                .frame(maxWidth: 560)
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
                .opacity(model.controlsVisible ? 1 : 0)
                .onHover { model.hoveringControls = $0 }
                .environment(\.colorScheme, .dark)
        }
        .overlay(alignment: .topTrailing) {
            if model.showsDetails {
                MediaDetailsPanel(sections: model.details)
                    .frame(width: 320)
                    .padding(16)
                    .environment(\.colorScheme, .dark)
                    .transition(.opacity)
            }
        }
        .onContinuousHover { _ in model.revealControls() }
    }
}

private struct MediaAudioLayout: View {
    @ObservedObject var model: MediaPlayerModel
    let title: String
    let subtitle: String
    let icon: NSImage

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 96, height: 96)
                VStack(spacing: 4) {
                    Text(title)
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                    Text(subtitle)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                MediaControls(model: model, showsInfoButton: false)
                    .frame(maxWidth: 460)
                MediaDetailsList(sections: model.details)
                    .frame(maxWidth: 460)
                    .padding(.top, 8)
            }
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Play/pause, elapsed time, scrubber, total time, mute and details.
private struct MediaControls: View {
    @ObservedObject var model: MediaPlayerModel
    var showsInfoButton = true

    var body: some View {
        HStack(spacing: 12) {
            Button(action: model.togglePlay) {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 17))
                    .frame(width: 22, height: 22)
                    .contentTransition(.symbolEffect(.replace))
            }
            .help(model.isPlaying ? "Pause" : "Play")
            .accessibilityLabel(model.isPlaying ? "Pause" : "Play")

            Text(MediaPlayerModel.clock(model.time, reference: model.duration))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 36, alignment: .trailing)

            if model.canSeek {
                Slider(value: Binding(get: { model.time }, set: { model.scrub(to: $0) }),
                       in: 0...model.duration, onEditingChanged: model.scrubbingChanged)
                    .controlSize(.small)
                    .accessibilityLabel("Playback position")
                Text(MediaPlayerModel.clock(model.duration, reference: model.duration))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 36, alignment: .leading)
            } else {
                Spacer(minLength: 0)
            }

            if model.hasAudio {
                Button { model.isMuted.toggle() } label: {
                    Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 22, height: 22)
                }
                .help(model.isMuted ? "Unmute" : "Mute")
                .accessibilityLabel(model.isMuted ? "Unmute" : "Mute")
            }
            if showsInfoButton {
                Button { withAnimation(.easeOut(duration: 0.15)) { model.showsDetails.toggle() } } label: {
                    Image(systemName: model.showsDetails ? "info.circle.fill" : "info.circle")
                        .frame(width: 22, height: 22)
                }
                .help("Details")
                .accessibilityLabel("Details")
            }
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .modifier(ControlsBackground())
    }
}

private struct ControlsBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content.background(.ultraThinMaterial, in: Capsule())
        }
    }
}

/// The details as a floating panel over video.
private struct MediaDetailsPanel: View {
    let sections: [BundleCard.Section]

    var body: some View {
        ScrollView {
            MediaDetailsList(sections: sections)
                .padding(14)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: 360)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// Label and value rows per section, compact.
private struct MediaDetailsList: View {
    let sections: [BundleCard.Section]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                VStack(alignment: .leading, spacing: 5) {
                    Text(section.title)
                        .font(.subheadline.weight(.semibold))
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                        ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                            GridRow {
                                Text(row.label)
                                    .foregroundStyle(.secondary)
                                    .gridColumnAlignment(.trailing)
                                Text(row.value)
                                    .foregroundStyle(row.isWarning ? Color(nsColor: .systemRed) : Color.primary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .font(.callout)
                }
            }
        }
    }
}
