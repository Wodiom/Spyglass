import AppKit
import SwiftUI
import SpyglassKit

/// Matroska/WebM, AVI and FLV: containers AVFoundation won't open even when
/// macOS has decoders for what's inside. The file is demuxed here and the
/// frames go to the system decoders; streams nothing can decode are named
/// instead of played.
@MainActor
struct MediaRenderer: PreviewRenderer {

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        guard case .media(let container) = kind else { throw RenderError.unsupported("not a media file") }
        let media = try await Task.detached(priority: .userInitiated) {
            try PreparedMedia(url: url, container: container)
        }.value
        let info = media.info
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        let title = info.title ?? url.lastPathComponent
        var sections = MediaDescription.sections(for: info)

        guard media.video != nil || media.audio != nil else {
            var card = BundleCard(title: title, subtitle: MediaDescription.subtitle(for: info))
            let playable = info.streams.contains { $0.kind == .video || $0.kind == .audio }
            let reason = playable
                ? MediaDescription.unplayableSentence(media.undecodable)
                : "This file has no video or audio to play."
            sections[0].rows.insert(BundleCard.Row(label: "Playback", value: reason, isWarning: true), at: 0)
            card.sections = sections
            return NSHostingView(rootView: BundleCardView(card: card, icon: icon, contents: nil))
        }

        let playback = MediaPlayback(media: media)
        let subtitle = media.video == nil
            ? MediaDescription.audioSubtitle(for: media.audio!.stream, duration: info.duration)
            : MediaDescription.subtitle(for: info)
        let view = MediaPlayerView(playback: playback, details: sections, title: title, subtitle: subtitle, icon: icon)
        let note = media.undecodable.isEmpty ? nil : MediaDescription.unplayableSentence(media.undecodable)
        return FallbackViews.withNote(view, note: note)
    }
}

/// Human-readable descriptions of a media file and its streams.
enum MediaDescription {

    /// "Matroska · 1:02:03 · 1.4 GB"
    static func subtitle(for info: MediaInfo) -> String {
        var parts = [info.formatName]
        if let duration = info.duration { parts.append(MediaPlayerModel.clock(duration, reference: duration)) }
        parts.append(byteCountText(info.fileSize))
        return parts.joined(separator: " · ")
    }

    /// "FLAC · Stereo · 44.1 kHz · 3:12"
    static func audioSubtitle(for stream: MediaStream, duration: Double?) -> String {
        var parts = [codecLabel(stream)]
        if let channels = stream.channels { parts.append(channelText(channels)) }
        if let rate = stream.sampleRate { parts.append(sampleRateText(rate)) }
        if let duration { parts.append(MediaPlayerModel.clock(duration, reference: duration)) }
        return parts.joined(separator: " · ")
    }

    static func sections(for info: MediaInfo) -> [BundleCard.Section] {
        var general: [BundleCard.Row] = [BundleCard.Row(label: "Format", value: info.formatName)]
        if let duration = info.duration {
            general.append(BundleCard.Row(label: "Duration", value: MediaPlayerModel.clock(duration, reference: duration)))
        }
        general.append(BundleCard.Row(label: "Size", value: byteCountText(info.fileSize)))
        if let title = info.title { general.append(BundleCard.Row(label: "Title", value: title)) }

        var tracks: [BundleCard.Row] = []
        for kind in [MediaStream.Kind.video, .audio, .subtitle] {
            let streams = info.streams.filter { $0.kind == kind }
            for (index, stream) in streams.enumerated() {
                var label: String
                switch kind {
                case .video: label = "Video"
                case .audio: label = "Audio"
                default: label = "Subtitles"
                }
                if streams.count > 1 { label += " \(index + 1)" }
                tracks.append(BundleCard.Row(label: label, value: summary(of: stream)))
            }
        }
        var sections = [BundleCard.Section(title: "General", rows: general)]
        if !tracks.isEmpty { sections.append(BundleCard.Section(title: "Tracks", rows: tracks)) }
        return sections
    }

    /// One line per stream: "H.264 (High) · 1920×1080 · 23.976 fps · English".
    static func summary(of stream: MediaStream) -> String {
        var parts = [codecLabel(stream)]
        switch stream.kind {
        case .video:
            if let width = stream.width, let height = stream.height, width > 0, height > 0 {
                parts.append("\(width)×\(height)")
            }
            if let rate = stream.frameRate, rate > 0, rate < 1000 { parts.append("\(decimal(rate)) fps") }
        case .audio:
            if let channels = stream.channels { parts.append(channelText(channels)) }
            if let rate = stream.sampleRate { parts.append(sampleRateText(rate)) }
        case .subtitle, .other:
            break
        }
        if let language = stream.language { parts.append(languageName(language)) }
        if let name = stream.name { parts.append("“\(name)”") }
        return parts.joined(separator: " · ")
    }

    /// "Sorenson Spark video can't be played on this Mac."
    static func unplayableSentence(_ streams: [MediaStream]) -> String {
        var seen: [String] = []
        for stream in streams {
            let noun = stream.kind == .video ? "video" : "audio"
            let phrase = "\(codecLabel(stream)) \(noun)"
            if !seen.contains(phrase) { seen.append(phrase) }
        }
        let list = ListFormatter.localizedString(byJoining: seen)
        return "\(list) can't be played on this Mac."
    }

    static func codecLabel(_ stream: MediaStream) -> String {
        guard let profile = stream.profileName else { return stream.codecName }
        return "\(stream.codecName) (\(profile))"
    }

    static func channelText(_ channels: Int) -> String {
        switch channels {
        case 1: return "Mono"
        case 2: return "Stereo"
        case 6: return "5.1"
        case 8: return "7.1"
        default: return "\(channels) channels"
        }
    }

    static func sampleRateText(_ rate: Double) -> String {
        "\(decimal(rate / 1000)) kHz"
    }

    private static func decimal(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...3)))
    }

    private static func languageName(_ code: String) -> String {
        Locale.current.localizedString(forLanguageCode: code) ?? code
    }
}
