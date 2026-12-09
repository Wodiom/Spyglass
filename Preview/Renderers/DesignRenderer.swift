import AppKit
import SwiftUI
import SpyglassKit

/// Procreate, Sketch, Krita, OpenRaster, Figma, Clip Studio Paint and
/// Affinity documents: the flattened preview the app saved, with the
/// canvas size, layers and pages beside it. Files without an embedded
/// image get a card with the same details.
@MainActor
struct DesignRenderer: PreviewRenderer {
    /// Decoded no larger than this, so a huge canvas can't eat memory.
    nonisolated static let maxPixelSize = 2_400

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        guard case .design(let format) = kind else { throw RenderError.unsupported("Not a design file") }
        let (file, image, size) = try await Task.detached(priority: .userInitiated) {
            let file = try DesignFile.read(at: url, format: format)
            let image = file.previewImage.flatMap { downsampledImage($0, maxPixelSize: Self.maxPixelSize) }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(UInt64.init)
            return (file, image, size)
        }.value
        return NSHostingView(rootView: DesignView(file: file, image: image, size: size,
                                                  filename: url.deletingPathExtension().lastPathComponent,
                                                  icon: NSWorkspace.shared.icon(forFile: url.path)))
    }
}

private struct DesignView: View {
    let file: DesignFile
    let image: CGImage?
    let size: UInt64?
    let filename: String
    let icon: NSImage

    /// Narrower than this, the details go under the image.
    private static let sideBySideWidth: CGFloat = 640
    private static let sidebarWidth: CGFloat = 250

    var body: some View {
        if let image {
            GeometryReader { geometry in
                if geometry.size.width >= Self.sideBySideWidth {
                    HStack(spacing: 0) {
                        artwork(image)
                        Divider()
                        ScrollView {
                            details(alignment: .leading)
                                .padding(20)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(width: Self.sidebarWidth)
                    }
                } else {
                    VStack(spacing: 0) {
                        artwork(image)
                        Divider()
                        details(alignment: .leading)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        } else {
            ScrollView {
                VStack(spacing: 10) {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 96, height: 96)
                    details(alignment: .center)
                }
                .padding(32)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.center)
        }
    }

    private func artwork(_ image: CGImage) -> some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .overlay(Rectangle().strokeBorder(.separator))
            .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
            // A small thumbnail is enlarged at most twice over, past that it just blurs.
            .frame(maxWidth: CGFloat(image.width) * 2, maxHeight: CGFloat(image.height) * 2)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel("Preview")
    }

    private func details(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 4) {
            Text(file.title ?? filename)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(alignment == .center ? .center : .leading)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text(file.application)
                .foregroundStyle(.secondary)
            if image == nil {
                Text("This file has no embedded preview")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            }
            let facts = self.facts
            if !facts.isEmpty {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                    ForEach(facts, id: \.label) { fact in
                        GridRow {
                            Text(fact.label)
                                .foregroundStyle(.secondary)
                                .gridColumnAlignment(.trailing)
                            Text(fact.value)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(.callout)
                .padding(.top, 10)
            }
        }
    }

    private struct Fact {
        var label: String
        var value: String
    }

    private var facts: [Fact] {
        var facts: [Fact] = []
        if let width = file.width, let height = file.height {
            facts.append(Fact(label: "Dimensions", value: "\(width.formatted()) × \(height.formatted()) px"))
        }
        if let resolution = file.resolution {
            facts.append(Fact(label: "Resolution", value: "\(resolution.formatted(.number.precision(.fractionLength(0...1)))) ppi"))
        }
        if let colorSpace = file.colorSpace {
            facts.append(Fact(label: "Color", value: colorSpace))
        }
        if let layers = file.layerCount {
            facts.append(Fact(label: "Layers", value: layers.formatted()))
        }
        if !file.pageNames.isEmpty {
            let names = file.pageNames
            facts.append(Fact(label: "Pages", value: names.count <= 8
                ? names.joined(separator: ", ")
                : "\(names.count.formatted()) pages"))
        }
        if let artboards = file.artboardCount, artboards > 0 {
            facts.append(Fact(label: "Artboards", value: artboards.formatted()))
        }
        if let size {
            facts.append(Fact(label: "Size", value: byteCountText(size)))
        }
        return facts
    }
}
