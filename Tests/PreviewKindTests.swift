import XCTest
@testable import SpyglassKit

final class PreviewKindTests: XCTestCase {

    func testRoutesByExtension() {
        let cases: [(String, PreviewKind)] = [
            ("Notes.gdoc", .googleStub),
            ("link.webloc", .webloc),
            ("README.md", .markdown),
            ("post.MDX", .markdown),
            ("main.swift", .code(language: "swift")),
            ("app.tsx", .code(language: "typescript")),
            ("data.json", .structured(.json)),
            ("Info.plist", .structured(.plist)),
            ("ci.yml", .structured(.yaml)),
            ("Cargo.toml", .structured(.toml)),
            ("feed.xml", .structured(.xml)),
            ("fix.patch", .diff),
            ("fix.diff", .diff),
            ("export.tsv", .table(separator: "\t")),
            ("app.sqlite3", .sqlite),
            ("cache.db", .sqlite),
            ("src.zip", .archive(.zip)),
            ("src.tar", .archive(.tar)),
            ("src.tgz", .archive(.gzip)),
            ("src.tar.gz", .archive(.gzip)),
            ("dump.sql.gz", .archive(.gzip)),
            ("src.tar.bz2", .archive(.bzip2)),
            ("Safari.app", .bundle(.app)),
            ("Game.ipa", .bundle(.ipa)),
            ("Install.pkg", .bundle(.pkg)),
            ("Disk.dmg", .bundle(.dmg)),
        ]
        for (name, kind) in cases {
            XCTAssertEqual(PreviewKind.route(filename: name, uti: nil), kind, name)
        }
    }

    func testExtensionlessBuildFilesRouteAsCode() {
        XCTAssertEqual(PreviewKind.route(filename: "Makefile", uti: nil), .code(language: "makefile"))
        XCTAssertEqual(PreviewKind.route(filename: "GNUmakefile", uti: nil), .code(language: "makefile"))
        XCTAssertEqual(PreviewKind.route(filename: "nginx.conf", uti: nil), .code(language: "nginx"))
    }

    func testExtensionWinsOverUTI() {
        // A .json file LaunchServices typed as plain source code still gets the
        // pretty-printer: the router and the claim list never disagree.
        XCTAssertEqual(PreviewKind.route(filename: "a.json", uti: "public.source-code"), .structured(.json))
    }

    func testRenamedSourceFileRoutesByItsUTI() {
        XCTAssertEqual(PreviewKind.route(filename: "thing.weird", uti: "public.shell-script"), .code(language: "bash"))
        XCTAssertEqual(PreviewKind.route(filename: "thing.weird", uti: "com.spyglass.source.kotlin"), .code(language: "kotlin"))
    }

    func testPlainTextAndUnknownFilesAreUnrouted() {
        XCTAssertNil(PreviewKind.route(filename: "notes.txt", uti: "public.plain-text"))
        XCTAssertNil(PreviewKind.route(filename: "photo.heic", uti: "public.heic"))
        XCTAssertNil(PreviewKind.route(filename: "noextension", uti: nil))
    }

    func testGroupsCoverEveryFormatKind() {
        XCTAssertNil(PreviewKind.googleStub.group)
        XCTAssertNil(PreviewKind.webloc.group)
        XCTAssertEqual(PreviewKind.code(language: nil).group, .code)
        XCTAssertEqual(PreviewKind.archive(.bzip2).group, .archive)
        XCTAssertEqual(PreviewKind.bundle(.dmg).group, .bundle)
        XCTAssertEqual(PreviewKind.folder.group, .folder)
        XCTAssertEqual(PreviewKind.notebook.group, .notebook)
        XCTAssertEqual(PreviewKind.jsonLines.group, .table)
        XCTAssertEqual(PreviewKind.torrent.group, .archive)
        XCTAssertEqual(PreviewKind.binary.group, .binary)
        XCTAssertEqual(PreviewKind.mermaid.group, .markdown)
        XCTAssertEqual(PreviewKind.har.group, .table)
        XCTAssertEqual(PreviewKind.stringCatalog.group, .table)
        XCTAssertEqual(PreviewKind.wasm.group, .binary)
        XCTAssertEqual(PreviewKind.tensors(.gguf).group, .data)
        XCTAssertEqual(PreviewKind.parquet.group, .data)
        XCTAssertEqual(PreviewKind.epub.group, .ebook)
        XCTAssertEqual(PreviewKind.model3d.group, .model3d)
        XCTAssertEqual(PreviewKind.media(.avi).group, .media)
        XCTAssertEqual(PreviewKind.subtitles(.srt).group, .media)
        XCTAssertEqual(PreviewKind.design(.krita).group, .design)
        XCTAssertEqual(PreviewKind.comic(.rar).group, .ebook)
        XCTAssertEqual(PreviewKind.log.group, .devtext)
        XCTAssertEqual(PreviewKind.env.group, .devtext)
        XCTAssertEqual(PreviewKind.certificate.group, .devtext)
    }

    func testRoutesMediaDesignComicAndDevFiles() {
        let cases: [(String, String?, PreviewKind)] = [
            ("Movie.MKV", nil, .media(.matroska)),
            ("clip.webm", "org.webmproject.webm", .media(.matroska)),
            ("old.avi", nil, .media(.avi)),
            ("stream.flv", nil, .media(.flv)),
            ("x", "org.videolan.mkv", .media(.matroska)),
            ("Movie.en.srt", "com.spyglass.source.srt", .subtitles(.srt)),
            ("captions.vtt", nil, .subtitles(.webvtt)),
            ("styled.ssa", nil, .subtitles(.ass)),
            ("Sketchbook.procreate", nil, .design(.procreate)),
            ("logo.afdesign", nil, .design(.affinity)),
            ("x", "com.bohemiancoding.sketch.drawing.single", .design(.sketch)),
            ("Issue 01.cbr", nil, .comic(.rar)),
            ("x", "cx.c3.cbz-archive", .comic(.zip)),
            ("server.log", "com.apple.log", .log),
            (".env", nil, .env),
            (".env.production", nil, .env),
            ("staging.env", "com.spyglass.source.bash", .env),
            ("chain.pem", "public.x509-certificate", .certificate),
            ("identity.p12", nil, .certificate),
            ("x", "com.spyglass.csr", .certificate),
        ]
        for (name, uti, kind) in cases {
            XCTAssertEqual(PreviewKind.route(filename: name, uti: uti), kind, name)
        }
    }

    func testRoutesNewFormats() {
        let cases: [(String, String?, PreviewKind)] = [
            ("analysis.ipynb", nil, .notebook),
            ("events.jsonl", nil, .jsonLines),
            ("events.ndjson", nil, .jsonLines),
            ("data.xz", nil, .archive(.xz)),
            ("src.tar.xz", nil, .archive(.xz)),
            ("src.txz", nil, .archive(.xz)),
            ("app.jar", nil, .archive(.zip)),
            ("site.war", nil, .archive(.zip)),
            ("app.apk", nil, .archive(.zip)),
            ("pkg-1.0-py3-none-any.whl", nil, .archive(.zip)),
            ("Lib.1.0.nupkg", nil, .archive(.zip)),
            ("ext.vsix", nil, .archive(.zip)),
            ("addon.xpi", nil, .archive(.zip)),
            ("ubuntu.iso", nil, .archive(.iso)),
            ("linux.torrent", nil, .torrent),
            ("Wifi.mobileconfig", nil, .structured(.plist)),
            ("libz.dylib", nil, .binary),
            ("libfoo.so", nil, .binary),
            ("main.o", nil, .binary),
            ("libfoo.a", nil, .binary),
            ("mytool", "public.unix-executable", .binary),
            ("Sparkle.framework", nil, .bundle(.framework)),
            ("Home.url", nil, .webloc),
            ("Home.inetloc", nil, .webloc),
            ("Notes.fileloc", nil, .webloc),
            ("analysis.Rmd", nil, .markdown),
            ("report.qmd", nil, .markdown),
            ("Draft.textbundle", "org.textbundle.package", .markdown),
            ("flow.mermaid", nil, .mermaid),
            ("Localizable.stringsdict", nil, .structured(.plist)),
            ("config.json5", nil, .structured(.json)),
            ("site.webmanifest", nil, .structured(.json)),
            ("Localizable.xcstrings", nil, .stringCatalog),
            ("session.har", nil, .har),
            ("ext.crx", nil, .archive(.zip)),
            ("src.7z", nil, .archive(.sevenZip)),
            ("src.rar", nil, .archive(.rar)),
            ("setup.cab", nil, .archive(.cab)),
            ("old.lzh", nil, .archive(.lha)),
            ("initrd.cpio", nil, .archive(.cpio)),
            ("Payload.xar", nil, .archive(.xar)),
            ("tool_1.0_amd64.deb", nil, .archive(.deb)),
            ("tool-1.0-1.x86_64.rpm", nil, .archive(.rpm)),
            ("Kit.xcframework", nil, .bundle(.xcframework)),
            ("App 2026-10-20.xcarchive", nil, .bundle(.xcarchive)),
            ("App.app.dSYM", nil, .bundle(.dsym)),
            ("Widget.appex", nil, .bundle(.plugin)),
            ("Driver.kext", nil, .bundle(.plugin)),
            ("Flipper.prefPane", nil, .bundle(.plugin)),
            ("model.safetensors", nil, .tensors(.safetensors)),
            ("llama-3-8b.Q4_K_M.gguf", nil, .tensors(.gguf)),
            ("weights.npy", nil, .tensors(.npy)),
            ("weights.npz", nil, .tensors(.npz)),
            ("events.parquet", nil, .parquet),
            ("app.wasm", nil, .wasm),
            ("Novel.epub", nil, .epub),
            ("scene.gltf", nil, .model3d),
            ("scene.glb", nil, .model3d),
            ("main.go", nil, .code(language: "go")),
            ("lib.rs", nil, .code(language: "rust")),
            ("Module.vb", nil, .code(language: "vbnet")),
            ("Token.sol", nil, .code(language: "plaintext")),
        ]
        for (name, uti, kind) in cases {
            XCTAssertEqual(PreviewKind.route(filename: name, uti: uti), kind, name)
        }
    }

    /// A folder is a folder whatever its name looks like.
    func testFolderUTIWinsOverItsName() {
        XCTAssertEqual(PreviewKind.route(filename: "Projects", uti: "public.folder"), .folder)
        XCTAssertEqual(PreviewKind.route(filename: "notes.md", uti: "public.folder"), .folder)
        XCTAssertEqual(PreviewKind.route(filename: "backup.zip", uti: "public.folder"), .folder)
    }

    /// `.mmd` is both Mermaid and MultiMarkdown; Looq types it as Markdown, but
    /// the Mermaid renderer decides (and falls back to Markdown itself).
    func testMmdRoutesToMermaidWhateverItsUTI() {
        XCTAssertEqual(PreviewKind.route(filename: "flow.mmd", uti: "com.looq.markdown"), .mermaid)
    }

    /// Go and Rust have no system UTI; Spyglass imports its own so renamed or
    /// UTI-only lookups still land on the right grammar.
    func testImportedSourceTypesRoute() {
        XCTAssertEqual(PreviewKind.route(filename: "x", uti: "com.spyglass.source.go"), .code(language: "go"))
        XCTAssertEqual(PreviewKind.route(filename: "x", uti: "com.spyglass.source.rust"), .code(language: "rust"))
        XCTAssertEqual(PreviewKind.route(filename: "x", uti: "org.golang.go-source"), .code(language: "go"))
    }

    /// A type Spyglass imports for an otherwise untyped extension is useless
    /// unless the extension also claims it: Quick Look matches exact UTIs.
    func testEveryImportedTypeIsClaimed() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let app = try XCTUnwrap(NSDictionary(contentsOf: root.appendingPathComponent("App/Info.plist")))
        let imported = try XCTUnwrap(app["UTImportedTypeDeclarations"] as? [[String: Any]])
            .compactMap { $0["UTTypeIdentifier"] as? String }
        let preview = try XCTUnwrap(NSDictionary(contentsOf: root.appendingPathComponent("Preview/Info.plist")))
        let ext = try XCTUnwrap(preview["NSExtension"] as? [String: Any])
        let attrs = try XCTUnwrap(ext["NSExtensionAttributes"] as? [String: Any])
        let claimed = Set(try XCTUnwrap(attrs["QLSupportedContentTypes"] as? [String]))
        XCTAssertFalse(imported.isEmpty)
        for uti in imported {
            XCTAssertTrue(claimed.contains(uti), "imported but not claimed: \(uti)")
        }
    }

    /// Every type the extension claims in Info.plist must route somewhere,
    /// otherwise Quick Look hands Spyglass a file it then can't place.
    func testEveryClaimedUTIRoutes() throws {
        let plist = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Preview/Info.plist")
        let root = try XCTUnwrap(NSDictionary(contentsOf: plist))
        let ext = try XCTUnwrap(root["NSExtension"] as? [String: Any])
        let attrs = try XCTUnwrap(ext["NSExtensionAttributes"] as? [String: Any])
        let utis = try XCTUnwrap(attrs["QLSupportedContentTypes"] as? [String])
        XCTAssertGreaterThan(utis.count, 10)
        for uti in utis {
            XCTAssertNotNil(PreviewKind.route(filename: "untitled", uti: uti), "claimed but unrouted: \(uti)")
        }
    }
}
