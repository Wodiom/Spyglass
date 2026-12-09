import XCTest
@testable import SpyglassKit

final class DeveloperBundleTests: ArchiveTestCase {

    private func plist(_ values: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
    }

    private func copyFixture(_ name: String, to path: String) throws -> URL {
        let destination = dir.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture(name), to: destination)
        return destination
    }

    /// UUIDs as dwarfdump reports them, keyed by architecture.
    private func dwarfdumpUUIDs(_ url: URL) throws -> [String: String] {
        let output = String(decoding: try run("/usr/bin/dwarfdump", ["--uuid", url.path]), as: UTF8.self)
        var uuids: [String: String] = [:]
        for line in output.split(separator: "\n") {
            // "UUID: 71BCA790-… (arm64) /path"
            let parts = line.split(separator: " ")
            guard parts.count >= 3, parts[0] == "UUID:" else { continue }
            uuids[String(parts[2].dropFirst().dropLast())] = String(parts[1])
        }
        return uuids
    }

    // MARK: - .xcframework

    func testReadsTheSampleXCFramework() throws {
        let info = try XCFrameworkInfo.read(at: fixture("Sample.xcframework"))
        XCTAssertEqual(info.name, "Sample")
        XCTAssertEqual(info.formatVersion, "1.0")
        XCTAssertEqual(info.libraries.map(\.platform), ["iOS Simulator", "macOS"])
        XCTAssertEqual(info.libraries.map(\.identifier), ["ios-arm64_x86_64-simulator", "macos-arm64_x86_64"])
        for library in info.libraries {
            XCTAssertEqual(library.path, "libsample.a")
            XCTAssertEqual(library.architectures, ["arm64", "x86_64"])
            XCTAssertEqual(library.kind, .staticLibrary)
            XCTAssertFalse(library.hasDebugSymbols)
        }
        XCTAssertGreaterThan(try XCTUnwrap(info.totalSize), 0)
        XCTAssertNil(info.signing)
    }

    func testXCFrameworkSlicesTellFrameworksFromStaticFrameworks() throws {
        try write("Kit.xcframework/Info.plist", try plist([
            "XCFrameworkFormatVersion": "1.0",
            "AvailableLibraries": [
                [
                    "LibraryIdentifier": "ios-arm64",
                    "LibraryPath": "Kit.framework",
                    "BinaryPath": "Kit.framework/Kit",
                    "DebugSymbolsPath": "dSYMs",
                    "SupportedArchitectures": ["arm64"],
                    "SupportedPlatform": "ios",
                ],
                [
                    "LibraryIdentifier": "ios-arm64_x86_64-maccatalyst",
                    "LibraryPath": "Kit.framework",
                    "SupportedArchitectures": ["arm64", "x86_64"],
                    "SupportedPlatform": "ios",
                    "SupportedPlatformVariant": "maccatalyst",
                ],
                [
                    "LibraryIdentifier": "macos-arm64",
                    "LibraryPath": "libKit.dylib",
                    "SupportedArchitectures": ["arm64"],
                    "SupportedPlatform": "macos",
                ],
                ["LibraryPath": "no-identifier.a"],
            ],
        ]))
        _ = try copyFixture("Sample.appex/Contents/MacOS/SampleExtension", to: "Kit.xcframework/ios-arm64/Kit.framework/Kit")
        _ = try copyFixture("libsample.a", to: "Kit.xcframework/ios-arm64_x86_64-maccatalyst/Kit.framework/Kit")

        let info = try XCFrameworkInfo.read(at: dir.appendingPathComponent("Kit.xcframework"))
        XCTAssertEqual(info.libraries.map(\.platform), ["iOS", "Mac Catalyst", "macOS"])
        XCTAssertEqual(info.libraries.map(\.kind), [.framework, .staticFramework, .dynamicLibrary])
        XCTAssertEqual(info.libraries.map(\.hasDebugSymbols), [true, false, false])
        XCTAssertEqual(info.libraries[1].architectures, ["arm64", "x86_64"])
    }

    func testXCFrameworkPlatformNames() {
        XCTAssertEqual(XCFrameworkInfo.platformName("ios", variant: nil), "iOS")
        XCTAssertEqual(XCFrameworkInfo.platformName("tvos", variant: "simulator"), "tvOS Simulator")
        XCTAssertEqual(XCFrameworkInfo.platformName("ios", variant: "maccatalyst"), "Mac Catalyst")
        XCTAssertEqual(XCFrameworkInfo.platformName("xros", variant: "simulator"), "visionOS Simulator")
        XCTAssertEqual(XCFrameworkInfo.platformName("newos", variant: "odd"), "newos (odd)")
    }

    func testXCFrameworkWithoutAReadablePlistThrows() throws {
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Empty.xcframework"),
                                                withIntermediateDirectories: true)
        XCTAssertThrowsError(try XCFrameworkInfo.read(at: dir.appendingPathComponent("Empty.xcframework")))
        try write("Bad.xcframework/Info.plist", "not a plist")
        XCTAssertThrowsError(try XCFrameworkInfo.read(at: dir.appendingPathComponent("Bad.xcframework")))
        XCTAssertThrowsError(try XCFrameworkInfo.read(at: try write("File.xcframework", "a file")))
    }

    // MARK: - .dSYM

    func testReadsTheSampleDSYMsUUIDs() throws {
        let url = fixture("Sample.app.dSYM")
        let info = try DSYMInfo.read(at: url)
        XCTAssertEqual(info.bundleIdentifier, "com.apple.xcode.dsym.com.example.sample")
        XCTAssertEqual(info.version, "2.1")
        XCTAssertEqual(info.build, "42")
        XCTAssertEqual(info.fileCount, 1)
        let file = try XCTUnwrap(info.files.first)
        XCTAssertEqual(file.name, "Sample")
        XCTAssertNil(file.problem)
        XCTAssertGreaterThan(try XCTUnwrap(file.size), 0)
        let expected = try dwarfdumpUUIDs(url)
        XCTAssertEqual(expected.count, 2)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: file.slices.map { ($0.architecture, $0.uuid?.uuidString ?? "") }),
                       expected)
    }

    func testDSYMWithADamagedDWARFFileReportsIt() throws {
        try write("Broken.dSYM/Contents/Resources/DWARF/Broken", "not mach-o")
        let info = try DSYMInfo.read(at: dir.appendingPathComponent("Broken.dSYM"))
        XCTAssertNil(info.bundleIdentifier)
        XCTAssertEqual(info.files.count, 1)
        XCTAssertEqual(info.files[0].slices, [])
        XCTAssertNotNil(info.files[0].problem)

        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Empty.dSYM"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try DSYMInfo.read(at: dir.appendingPathComponent("Empty.dSYM")))
    }

    // MARK: - .xcarchive

    func testReadsAnXcodeArchive() throws {
        let archive = dir.appendingPathComponent("Sample 2026-10-20.xcarchive")
        let created = Date(timeIntervalSince1970: 1_792_000_000)
        try write("Sample 2026-10-20.xcarchive/Info.plist", try plist([
            "Name": "Sample",
            "SchemeName": "Sample (Release)",
            "CreationDate": created,
            "ArchiveVersion": 2,
            "ApplicationProperties": [
                "ApplicationPath": "Applications/Sample.app",
                "Architectures": ["arm64", "x86_64"],
                "CFBundleIdentifier": "com.example.sample",
                "CFBundleShortVersionString": "2.1",
                "CFBundleVersion": "42",
                "SigningIdentity": "Developer ID Application: Example (ABCDE12345)",
                "Team": "ABCDE12345",
            ],
        ]))
        _ = try copyFixture("Sample.app", to: "Sample 2026-10-20.xcarchive/Products/Applications/Sample.app")
        try write("Sample 2026-10-20.xcarchive/Products/usr/local/bin/sample-tool", "#!/bin/sh\n")
        let symbols = try copyFixture("Sample.app.dSYM", to: "Sample 2026-10-20.xcarchive/dSYMs/Sample.app.dSYM")
        try write("Sample 2026-10-20.xcarchive/dSYMs/notes.txt", "not a dSYM")

        let info = try XcodeArchiveInfo.read(at: archive)
        XCTAssertEqual(info.name, "Sample")
        XCTAssertEqual(info.scheme, "Sample (Release)")
        XCTAssertEqual(info.created, created)
        XCTAssertEqual(info.archiveVersion, "2")
        XCTAssertEqual(info.application, XcodeArchiveInfo.Application(
            bundleIdentifier: "com.example.sample", version: "2.1", build: "42",
            signingIdentity: "Developer ID Application: Example (ABCDE12345)", team: "ABCDE12345",
            architectures: ["arm64", "x86_64"], path: "Applications/Sample.app"))
        XCTAssertEqual(info.products, ["Applications/Sample.app", "usr/local/bin/sample-tool"])
        XCTAssertEqual(info.debugSymbolCount, 1)
        XCTAssertEqual(info.debugSymbols.map(\.name), ["Sample.app.dSYM"])
        let expected = try dwarfdumpUUIDs(symbols)
        XCTAssertEqual(Set(info.debugSymbols[0].slices.compactMap { $0.uuid?.uuidString }), Set(expected.values))
    }

    func testArchiveWithoutPlistStillListsProducts() throws {
        try write("Bare.xcarchive/Products/Library/Sample.bundle/Contents/Info.plist", try plist([:]))
        let info = try XcodeArchiveInfo.read(at: dir.appendingPathComponent("Bare.xcarchive"))
        XCTAssertEqual(info.name, "Bare")
        XCTAssertNil(info.scheme)
        XCTAssertNil(info.application)
        XCTAssertEqual(info.products, ["Library/Sample.bundle"])
        XCTAssertEqual(info.debugSymbolCount, 0)

        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Empty.xcarchive"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try XcodeArchiveInfo.read(at: dir.appendingPathComponent("Empty.xcarchive")))
    }

    // MARK: - Plug-ins

    func testReadsTheSampleAppExtension() throws {
        let info = try PluginInfo.read(at: fixture("Sample.appex"))
        XCTAssertEqual(info.kind, .appExtension)
        XCTAssertEqual(info.kind.displayName, "App extension")
        XCTAssertEqual(info.bundle.name, "Sample Preview")
        XCTAssertEqual(info.bundle.bundleIdentifier, "com.example.sample.preview")
        XCTAssertEqual(info.bundle.version, "2.1")
        XCTAssertEqual(info.bundle.build, "42")
        XCTAssertEqual(info.bundle.minimumSystem, "14.0")
        XCTAssertEqual(info.bundle.platform, "macOS")
        XCTAssertEqual(info.bundle.architectures, ["arm64"])
        XCTAssertEqual(info.extensionPoint, "com.apple.quicklook.preview")
        XCTAssertEqual(info.principalClass, "SampleExtension.PreviewViewController")
        XCTAssertEqual(info.contentTypes, ["com.example.sample-document"])
        XCTAssertNil(info.kernelLibraryCount)
        XCTAssertNotNil(info.bundle.signing)
    }

    func testKindSpecificKeys() throws {
        try write("Driver.kext/Contents/Info.plist", try plist([
            "CFBundleIdentifier": "com.example.driver",
            "OSBundleLibraries": ["com.apple.kpi.libkern": "8.0", "com.apple.kpi.iokit": "8.0"],
        ]))
        let kext = try PluginInfo.read(at: dir.appendingPathComponent("Driver.kext"))
        XCTAssertEqual(kext.kind.displayName, "Kernel extension")
        XCTAssertEqual(kext.kernelLibraryCount, 2)
        XCTAssertEqual(kext.bundle.name, "Driver")
        XCTAssertEqual(kext.bundle.architectures, [])
        XCTAssertNil(kext.extensionPoint)

        try write("Filter.systemextension/Contents/Info.plist", try plist([
            "NSSystemExtensionPointIdentifier": "com.apple.system_extension.network_extension",
            "NetworkExtension": ["NEProviderClasses": [:]],
        ]))
        let system = try PluginInfo.read(at: dir.appendingPathComponent("Filter.systemextension"))
        XCTAssertEqual(system.kind, .systemExtension)
        XCTAssertEqual(system.extensionPoint, "com.apple.system_extension.network_extension")

        try write("Helper.xpc/Contents/Info.plist", try plist(["XPCService": ["ServiceType": "Application"]]))
        let xpc = try PluginInfo.read(at: dir.appendingPathComponent("Helper.xpc"))
        XCTAssertEqual(xpc.kind.displayName, "XPC service")
        XCTAssertEqual(xpc.serviceType, "Application")

        try write("Kit.appex/Info.plist", try plist([
            "EXAppExtensionAttributes": ["EXExtensionPointIdentifier": "com.example.point", "EXPrincipalClass": "Kit.Main"],
        ]))
        let kit = try PluginInfo.read(at: dir.appendingPathComponent("Kit.appex"))
        XCTAssertEqual(kit.bundle.platform, "iOS")
        XCTAssertEqual(kit.extensionPoint, "com.example.point")
        XCTAssertEqual(kit.principalClass, "Kit.Main")

        try write("Importer.mdimporter/Contents/Info.plist", try plist([
            "CFBundleDocumentTypes": [["LSItemContentTypes": ["public.a", "public.b"]], ["LSItemContentTypes": ["public.a"]]],
        ]))
        let importer = try PluginInfo.read(at: dir.appendingPathComponent("Importer.mdimporter"))
        XCTAssertEqual(importer.kind.displayName, "Spotlight importer")
        XCTAssertEqual(importer.contentTypes, ["public.a", "public.b"])

        XCTAssertThrowsError(try PluginInfo.read(at: try write("Flat.bundle", "not a folder")))
    }

    func testKindsFromPathExtensions() {
        let kinds: [String: PluginInfo.Kind] = [
            "appex": .appExtension, "kext": .kernelExtension, "bundle": .loadableBundle, "plugin": .plugIn,
            "xpc": .xpcService, "systemextension": .systemExtension, "qlgenerator": .quickLookGenerator,
            "mdimporter": .spotlightImporter, "saver": .screenSaver, "prefPane": .preferencePane,
        ]
        for (pathExtension, kind) in kinds {
            XCTAssertEqual(PluginInfo.Kind(pathExtension: pathExtension), kind, pathExtension)
        }
    }

    func testReadsASystemScreenSaver() throws {
        let url = URL(fileURLWithPath: "/System/Library/Screen Savers/Random.saver")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path))
        let info = try PluginInfo.read(at: url)
        XCTAssertEqual(info.kind, .screenSaver)
        XCTAssertNotNil(info.bundle.bundleIdentifier)
        XCTAssertFalse(info.bundle.architectures.isEmpty)
        guard case .signed(let signature)? = info.bundle.signing else {
            return XCTFail("\(String(describing: info.bundle.signing))")
        }
        XCTAssertFalse(signature.authorities.isEmpty)
    }
}
