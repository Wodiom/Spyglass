import Foundation

/// A family of formats the user can switch off as a unit in Settings.
public enum FormatGroup: String, CaseIterable, Codable, Sendable {
    case markdown, notebook, code, structured, diff, table, sqlite, archive, bundle, binary, folder,
         data, ebook, model3d, media, design, devtext

    public var displayName: String {
        switch self {
        case .markdown:   return "Markdown and Mermaid"
        case .notebook:   return "Jupyter notebooks"
        case .code:       return "Source code"
        case .structured: return "JSON, XML, plist, YAML, TOML"
        case .diff:       return "Diffs and patches"
        case .table:      return "TSV, JSON Lines, HAR, string catalogs"
        case .sqlite:     return "SQLite databases"
        case .archive:    return "Archives, packages, ISO images, torrents"
        case .bundle:     return "Apps, frameworks, Xcode bundles, installers, disk images"
        case .binary:     return "Executables, libraries, WebAssembly"
        case .folder:     return "Folders"
        case .data:       return "Parquet, NumPy, safetensors, GGUF"
        case .ebook:      return "EPUB books"
        case .model3d:    return "glTF 3D models"
        case .media:      return "MKV, WebM, AVI, FLV video and subtitles"
        case .design:     return "Procreate, Affinity, Sketch, Krita and other design files"
        case .devtext:    return "Logs, .env files and certificates"
        }
    }

    /// One or two words, for the weekly usage line in Settings.
    public var shortName: String {
        switch self {
        case .markdown:   return "Markdown"
        case .notebook:   return "Notebooks"
        case .code:       return "Code"
        case .structured: return "Data files"
        case .diff:       return "Diffs"
        case .table:      return "Tables"
        case .sqlite:     return "SQLite"
        case .archive:    return "Archives"
        case .bundle:     return "Apps"
        case .binary:     return "Binaries"
        case .folder:     return "Folders"
        case .data:       return "ML & data"
        case .ebook:      return "Books"
        case .model3d:    return "3D models"
        case .media:      return "Video"
        case .design:     return "Design files"
        case .devtext:    return "Logs & keys"
        }
    }
}

public enum StructuredFormat: String, Sendable { case json, xml, plist, yaml, toml }
public enum ArchiveFormat: String, Sendable {
    case zip, tar, gzip, bzip2, xz, iso
    /// Read through the system libarchive.
    case sevenZip, rar, cab, lha, cpio, xar
    /// Linux packages: libarchive listing plus the package's own metadata.
    case deb, rpm
}
public enum BundleFormat: String, Sendable {
    case app, framework, ipa, pkg, dmg
    case xcframework, xcarchive, dsym
    /// Any other loadable bundle: app extensions, kexts, plug-ins, XPC
    /// services, system extensions, screen savers, preference panes.
    case plugin
}
/// Machine-learning tensor and array files.
public enum TensorFormat: String, Sendable { case safetensors, gguf, npy, npz }
/// Video containers AVFoundation can't open; Spyglass demuxes them itself.
public enum MediaContainer: String, Sendable { case matroska, avi, flv }
/// Design app documents that carry a flattened preview image.
public enum DesignFormat: String, Sendable {
    case procreate, affinity, sketch, clipStudio, krita, openRaster, figma
}
public enum SubtitleFormat: String, Sendable { case srt, webvtt, ass }

/// What kind of preview a file gets. Routing is by filename first and UTI
/// second, so a file always lands on the same renderer whichever exact UTI
/// LaunchServices assigned it.
public enum PreviewKind: Equatable, Sendable {
    case googleStub
    /// Any link file: `.webloc`, `.url`, `.inetloc`, `.fileloc`.
    case webloc
    case markdown
    /// highlight.js language id; nil asks the renderer to auto-detect.
    case code(language: String?)
    case structured(StructuredFormat)
    case diff
    case table(separator: Character)
    case sqlite
    case archive(ArchiveFormat)
    case bundle(BundleFormat)
    case notebook
    /// One JSON value per line (`.jsonl`, `.ndjson`).
    case jsonLines
    case torrent
    /// Mach-O executables, dylibs, object files, static libraries, and
    /// extensionless executables (which may turn out to be scripts).
    case binary
    case folder
    /// A Mermaid diagram (`.mermaid`, `.mmd`); MultiMarkdown `.mmd` files
    /// that aren't diagrams render as Markdown.
    case mermaid
    /// Xcode string catalog (`.xcstrings`).
    case stringCatalog
    /// HTTP archive (`.har`).
    case har
    case tensors(TensorFormat)
    case parquet
    case wasm
    case epub
    /// glTF scene (`.gltf`, `.glb`).
    case model3d
    /// Matroska/WebM, AVI and FLV video (and Matroska audio).
    case media(MediaContainer)
    case subtitles(SubtitleFormat)
    case design(DesignFormat)
    /// Comic book archive (`.cbz`, `.cbr`, `.cb7`, `.cbt`); the payload is
    /// the archive format underneath.
    case comic(ArchiveFormat)
    case log
    /// `.env` files; values stay hidden until clicked.
    case env
    /// X.509 certificates, PEM bundles, CSRs and PKCS #12 files.
    case certificate

    public var group: FormatGroup? {
        switch self {
        case .googleStub, .webloc: return nil
        case .markdown, .mermaid:  return .markdown
        case .notebook:            return .notebook
        case .code:                return .code
        case .structured:          return .structured
        case .diff:                return .diff
        case .table, .jsonLines, .stringCatalog, .har: return .table
        case .sqlite:              return .sqlite
        case .archive, .torrent:   return .archive
        case .bundle:              return .bundle
        case .binary, .wasm:       return .binary
        case .folder:              return .folder
        case .tensors, .parquet:   return .data
        case .epub, .comic:        return .ebook
        case .model3d:             return .model3d
        case .media, .subtitles:   return .media
        case .design:              return .design
        case .log, .env, .certificate: return .devtext
        }
    }

    /// nil means Spyglass has no rich preview for the file; the caller falls
    /// back to plain text or a file card.
    public static func route(filename: String, uti: String?) -> PreviewKind? {
        // A folder's name says nothing about its contents ("notes.md/").
        if uti == "public.folder" { return .folder }
        if let kind = route(filename: filename) { return kind }
        guard let uti else { return nil }
        if let kind = byUTI[uti] { return kind }
        if let language = codeUTIs[uti] { return .code(language: language) }
        if WorkspaceType.allCases.contains(where: { $0.uti == uti }) { return .googleStub }
        return nil
    }

    private static func route(filename: String) -> PreviewKind? {
        let name = filename.lowercased()
        let ext = (name as NSString).pathExtension
        if WorkspaceType(fileExtension: ext) != nil { return .googleStub }
        // `.env` and `.env.local` have no extension of their own to key on.
        if name == ".env" || name.hasPrefix(".env.") { return .env }
        if let kind = byExtension[ext] { return kind }
        if let lang = CodeLanguage.language(forFilename: name) { return .code(language: lang) }
        return nil
    }

    static let byExtension: [String: PreviewKind] = [
        "webloc": .webloc,
        "md": .markdown, "markdown": .markdown, "mdown": .markdown, "mkd": .markdown,
        "mkdn": .markdown, "mdx": .markdown,
        "json": .structured(.json), "geojson": .structured(.json), "jsonc": .structured(.json),
        "xml": .structured(.xml), "xsd": .structured(.xml), "xsl": .structured(.xml),
        "plist": .structured(.plist),
        "yaml": .structured(.yaml), "yml": .structured(.yaml),
        "toml": .structured(.toml),
        "diff": .diff, "patch": .diff,
        "tsv": .table(separator: "\t"),
        "sqlite": .sqlite, "sqlite3": .sqlite, "db": .sqlite, "db3": .sqlite,
        "zip": .archive(.zip),
        "jar": .archive(.zip), "war": .archive(.zip), "ear": .archive(.zip),
        "apk": .archive(.zip), "aab": .archive(.zip), "whl": .archive(.zip),
        "nupkg": .archive(.zip), "vsix": .archive(.zip), "xpi": .archive(.zip),
        "tar": .archive(.tar),
        "gz": .archive(.gzip), "tgz": .archive(.gzip),
        "bz2": .archive(.bzip2), "tbz": .archive(.bzip2), "tbz2": .archive(.bzip2),
        "xz": .archive(.xz), "txz": .archive(.xz),
        "iso": .archive(.iso),
        "app": .bundle(.app), "framework": .bundle(.framework),
        "ipa": .bundle(.ipa), "pkg": .bundle(.pkg), "dmg": .bundle(.dmg),
        "ipynb": .notebook,
        "jsonl": .jsonLines, "ndjson": .jsonLines,
        "torrent": .torrent,
        "mobileconfig": .structured(.plist),
        "dylib": .binary, "so": .binary, "o": .binary, "a": .binary,
        "url": .webloc, "inetloc": .webloc, "fileloc": .webloc,
        "rmd": .markdown, "qmd": .markdown, "textbundle": .markdown,
        "mermaid": .mermaid, "mmd": .mermaid,
        "stringsdict": .structured(.plist),
        "json5": .structured(.json), "webmanifest": .structured(.json), "map": .structured(.json),
        "xcstrings": .stringCatalog,
        "har": .har,
        "crx": .archive(.zip),
        "7z": .archive(.sevenZip), "rar": .archive(.rar), "cab": .archive(.cab),
        "lha": .archive(.lha), "lzh": .archive(.lha), "cpio": .archive(.cpio), "xar": .archive(.xar),
        "deb": .archive(.deb), "rpm": .archive(.rpm),
        "xcframework": .bundle(.xcframework), "xcarchive": .bundle(.xcarchive), "dsym": .bundle(.dsym),
        "appex": .bundle(.plugin), "kext": .bundle(.plugin), "bundle": .bundle(.plugin),
        "plugin": .bundle(.plugin), "xpc": .bundle(.plugin), "systemextension": .bundle(.plugin),
        "qlgenerator": .bundle(.plugin), "mdimporter": .bundle(.plugin), "saver": .bundle(.plugin),
        "prefpane": .bundle(.plugin),
        "safetensors": .tensors(.safetensors), "gguf": .tensors(.gguf),
        "npy": .tensors(.npy), "npz": .tensors(.npz),
        "parquet": .parquet,
        "wasm": .wasm,
        "epub": .epub,
        "gltf": .model3d, "glb": .model3d,
        "mkv": .media(.matroska), "mk3d": .media(.matroska), "mka": .media(.matroska),
        "webm": .media(.matroska), "avi": .media(.avi), "flv": .media(.flv),
        "srt": .subtitles(.srt), "vtt": .subtitles(.webvtt),
        "ass": .subtitles(.ass), "ssa": .subtitles(.ass),
        "procreate": .design(.procreate),
        "afdesign": .design(.affinity), "afphoto": .design(.affinity), "afpub": .design(.affinity),
        "af": .design(.affinity),
        "sketch": .design(.sketch), "clip": .design(.clipStudio), "kra": .design(.krita),
        "ora": .design(.openRaster), "fig": .design(.figma),
        "cbz": .comic(.zip), "cbr": .comic(.rar), "cb7": .comic(.sevenZip), "cbt": .comic(.tar),
        "log": .log,
        "env": .env,
        "pem": .certificate, "crt": .certificate, "cer": .certificate, "der": .certificate,
        "p12": .certificate, "pfx": .certificate, "csr": .certificate,
        "p7b": .certificate, "p7c": .certificate,
    ]

    /// Exact non-code UTIs Spyglass claims in `Preview/Info.plist`, for files
    /// the filename table can't place (e.g. a renamed file). Code UTIs live in
    /// `codeUTIs`.
    static let byUTI: [String: PreviewKind] = [
        "com.apple.web-internet-location": .webloc,
        "net.daringfireball.markdown": .markdown,
        "public.markdown": .markdown,
        "com.spyglass.markdown": .markdown,
        "com.looq.mkd": .markdown,
        "net.ia.markdown": .markdown,
        "io.typora.markdown": .markdown,
        "com.unknown.md": .markdown,
        "com.looq.markdown": .markdown,
        "com.looq.mdx": .markdown,
        "com.spyglass.mdx": .markdown,
        "public.json": .structured(.json),
        "com.looq.json": .structured(.json),
        "public.geojson": .structured(.json),
        "com.spyglass.jsonc": .structured(.json),
        "public.xml": .structured(.xml),
        "com.looq.xml": .structured(.xml),
        "com.spyglass.xml": .structured(.xml),
        "com.apple.property-list": .structured(.plist),
        "com.apple.xml-property-list": .structured(.plist),
        "com.apple.binary-property-list": .structured(.plist),
        "com.apple.ascii-property-list": .structured(.plist),
        "public.yaml": .structured(.yaml),
        "com.looq.yaml": .structured(.yaml),
        "public.toml": .structured(.toml),
        "io.toml": .structured(.toml),
        "com.looq.toml-mirror": .structured(.toml),
        "public.patch-file": .diff,
        "com.looq.patch": .diff,
        "public.tab-separated-values-text": .table(separator: "\t"),
        "com.looq.tsv": .table(separator: "\t"),
        "org.sqlite.database": .sqlite,
        "com.looq.sqlite": .sqlite,
        "com.spyglass.sqlite": .sqlite,
        "public.zip-archive": .archive(.zip),
        "com.pkware.zip-archive": .archive(.zip),
        "public.tar-archive": .archive(.tar),
        "org.gnu.gnu-zip-archive": .archive(.gzip),
        "org.gnu.gnu-zip-tar-archive": .archive(.gzip),
        "public.bzip2-archive": .archive(.bzip2),
        "public.tar-bzip2-archive": .archive(.bzip2),
        "com.apple.application-bundle": .bundle(.app),
        "com.apple.itunes.ipa": .bundle(.ipa),
        "com.looq.ipa": .bundle(.ipa),
        "com.apple.installer-package-archive": .bundle(.pkg),
        "com.apple.disk-image-udif": .bundle(.dmg),
        "com.apple.framework": .bundle(.framework),
        "public.make-source": .code(language: "makefile"),
        "com.apple.log": .log,
        "public.log": .log,
        "com.spyglass.ipynb": .notebook,
        "public.ndjson": .jsonLines,
        "com.spyglass.jsonl": .jsonLines,
        "org.tukaani.xz-archive": .archive(.xz),
        "org.tukaani.tar-xz-archive": .archive(.xz),
        "com.sun.java-archive": .archive(.zip),
        "com.sun.web-application-archive": .archive(.zip),
        "com.spyglass.ear": .archive(.zip),
        "public.archive.apk": .archive(.zip),
        "com.spyglass.aab": .archive(.zip),
        "com.spyglass.whl": .archive(.zip),
        "com.spyglass.nupkg": .archive(.zip),
        "com.spyglass.vsix": .archive(.zip),
        "com.spyglass.xpi": .archive(.zip),
        "public.iso-image": .archive(.iso),
        "com.looq.iso": .archive(.iso),
        "com.spyglass.torrent": .torrent,
        "com.looq.torrent": .torrent,
        "com.apple.mobileconfig": .structured(.plist),
        "public.unix-executable": .binary,
        "com.apple.mach-o-dylib": .binary,
        "public.object-code": .binary,
        "com.spyglass.shared-object": .binary,
        "com.spyglass.static-library": .binary,
        "com.microsoft.internet-shortcut": .webloc,
        "com.apple.generic-internet-location": .webloc,
        "com.apple.file-internet-location": .webloc,
        "com.looq.rmd": .markdown,
        "com.looq.qmd": .markdown,
        "com.spyglass.rmd": .markdown,
        "com.spyglass.qmd": .markdown,
        "org.textbundle.package": .markdown,
        "com.spyglass.mermaid": .mermaid,
        "com.apple.xcode.strings-dictionary": .structured(.plist),
        "com.spyglass.json5": .structured(.json),
        "com.spyglass.webmanifest": .structured(.json),
        "com.spyglass.map": .structured(.json),
        "com.apple.xcode.xcstrings": .stringCatalog,
        "com.spyglass.har": .har,
        "org.chromium.extension": .archive(.zip),
        "org.7-zip.7-zip-archive": .archive(.sevenZip),
        "com.rarlab.rar-archive": .archive(.rar),
        "com.microsoft.cab": .archive(.cab),
        "public.archive.lha": .archive(.lha),
        "public.cpio-archive": .archive(.cpio),
        "com.apple.xar-archive": .archive(.xar),
        "com.spyglass.deb": .archive(.deb),
        "com.spyglass.rpm": .archive(.rpm),
        "com.apple.xcframework": .bundle(.xcframework),
        "com.apple.xcode.archive": .bundle(.xcarchive),
        "com.apple.xcode.dsym": .bundle(.dsym),
        "com.apple.application-and-system-extension": .bundle(.plugin),
        "com.apple.kernel-extension": .bundle(.plugin),
        "com.apple.generic-bundle": .bundle(.plugin),
        "com.apple.plugin": .bundle(.plugin),
        "com.apple.xpc-service": .bundle(.plugin),
        "com.apple.system-extension": .bundle(.plugin),
        "com.apple.quicklook-generator": .bundle(.plugin),
        "com.apple.metadata-importer": .bundle(.plugin),
        "com.apple.systempreference.screen-saver": .bundle(.plugin),
        "com.apple.systempreference.prefpane": .bundle(.plugin),
        "com.spyglass.safetensors": .tensors(.safetensors),
        "com.spyglass.gguf": .tensors(.gguf),
        "com.spyglass.npy": .tensors(.npy),
        "com.spyglass.npz": .tensors(.npz),
        "com.spyglass.parquet": .parquet,
        "com.spyglass.wasm": .wasm,
        "org.idpf.epub-container": .epub,
        "com.apple.ibooks.epub": .epub,
        "org.khronos.gltf": .model3d,
        "org.khronos.glb": .model3d,
        "org.matroska.mkv": .media(.matroska),
        "org.matroska.mka": .media(.matroska),
        "org.videolan.mkv": .media(.matroska),
        "org.webmproject.webm": .media(.matroska),
        "public.avi": .media(.avi),
        "com.adobe.flash.video": .media(.flv),
        "com.spyglass.source.srt": .subtitles(.srt),
        "org.w3.webvtt": .subtitles(.webvtt),
        "com.spyglass.ass": .subtitles(.ass),
        "com.spyglass.ssa": .subtitles(.ass),
        "com.spyglass.procreate": .design(.procreate),
        "com.spyglass.afdesign": .design(.affinity),
        "com.spyglass.afphoto": .design(.affinity),
        "com.spyglass.afpub": .design(.affinity),
        "com.spyglass.affinity": .design(.affinity),
        "com.spyglass.sketch": .design(.sketch),
        "com.bohemiancoding.sketch.drawing.single": .design(.sketch),
        "com.spyglass.clip": .design(.clipStudio),
        "com.spyglass.kra": .design(.krita),
        "com.spyglass.ora": .design(.openRaster),
        "com.spyglass.fig": .design(.figma),
        "com.spyglass.cbz": .comic(.zip),
        "com.spyglass.cbr": .comic(.rar),
        "com.spyglass.cb7": .comic(.sevenZip),
        "com.spyglass.cbt": .comic(.tar),
        "cx.c3.cbz-archive": .comic(.zip),
        "cx.c3.cbr-archive": .comic(.rar),
        "cx.c3.cb7-archive": .comic(.sevenZip),
        "cx.c3.cbt-archive": .comic(.tar),
        "public.x509-certificate": .certificate,
        "com.rsa.pkcs-12": .certificate,
        "com.spyglass.csr": .certificate,
        "com.spyglass.p7b": .certificate,
    ]
}
