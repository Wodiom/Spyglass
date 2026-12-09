import Foundation

// Xcode's build products: XCFrameworks, archives, dSYMs, and the loadable
// bundles that aren't apps (extensions, kexts, plug-ins…). Every field is
// optional where the bundle might not say: rows that can't be read are
// left out, never guessed.

// MARK: - .xcframework

/// An `.xcframework`: one library per platform slice, from its Info.plist.
public struct XCFrameworkInfo: Sendable {
    public struct Library: Equatable, Sendable {
        public enum Kind: String, Sendable {
            case framework = "Framework"
            case staticFramework = "Static framework"
            case staticLibrary = "Static library"
            case dynamicLibrary = "Dynamic library"
        }

        /// The slice's folder name, such as "ios-arm64_x86_64-simulator".
        public var identifier: String
        /// The library inside that folder, such as "Foo.framework" or "libFoo.a".
        public var path: String
        /// "iOS Simulator", "Mac Catalyst", "macOS"…
        public var platform: String
        public var architectures: [String]
        /// nil when the library's file name doesn't say.
        public var kind: Kind?
        public var hasDebugSymbols: Bool
    }

    public var name: String
    public var formatVersion: String?
    /// Sorted by platform, then slice folder.
    public var libraries: [Library]
    /// nil when the folder holds too many files to add up quickly.
    public var totalSize: UInt64?
    /// Only read when the XCFramework carries a signature of its own.
    public var signing: CodeSignature.Status?

    public static func read(at url: URL) throws -> XCFrameworkInfo {
        try requireFolder(url, kind: "an XCFramework")
        guard let plist = BundleInfo.readPlist(url.appendingPathComponent("Info.plist")),
              let available = plist["AvailableLibraries"] as? [[String: Any]] else {
            throw ArchiveError.corrupt("The XCFramework's Info.plist isn't readable")
        }
        let libraries = available.compactMap { entry -> Library? in
            guard let identifier = entry["LibraryIdentifier"] as? String,
                  let path = entry["LibraryPath"] as? String else { return nil }
            let platform = (entry["SupportedPlatform"] as? String).map {
                platformName($0, variant: entry["SupportedPlatformVariant"] as? String)
            } ?? identifier
            return Library(
                identifier: identifier,
                path: path,
                platform: platform,
                architectures: entry["SupportedArchitectures"] as? [String] ?? [],
                kind: kind(of: url.appendingPathComponent(identifier), path: path,
                           binaryPath: entry["BinaryPath"] as? String),
                hasDebugSymbols: entry["DebugSymbolsPath"] is String)
        }.sorted { ($0.platform.lowercased(), $0.identifier) < ($1.platform.lowercased(), $1.identifier) }

        // Most XCFrameworks aren't signed; one that is has a _CodeSignature folder.
        var signing: CodeSignature.Status?
        if FileManager.default.fileExists(atPath: url.appendingPathComponent("_CodeSignature").path),
           case .signed(let signature)? = CodeSignature.read(at: url) {
            signing = .signed(signature)
        }
        return XCFrameworkInfo(
            name: url.deletingPathExtension().lastPathComponent,
            formatVersion: describe(plist["XCFrameworkFormatVersion"]),
            libraries: libraries,
            totalSize: folderSize(url),
            signing: signing)
    }

    /// `SupportedPlatform` and `SupportedPlatformVariant` as people say them.
    static func platformName(_ platform: String, variant: String?) -> String {
        let names = ["ios": "iOS", "macos": "macOS", "tvos": "tvOS", "watchos": "watchOS",
                     "xros": "visionOS", "visionos": "visionOS", "driverkit": "DriverKit"]
        let name = names[platform.lowercased()] ?? platform
        switch variant?.lowercased() {
        case nil, "": return name
        case "simulator": return "\(name) Simulator"
        case "maccatalyst": return "Mac Catalyst"
        case let other?: return "\(name) (\(other))"
        }
    }

    /// From the library's file name; a framework is static when its binary
    /// is an `ar` archive.
    private static func kind(of slice: URL, path: String, binaryPath: String?) -> Library.Kind? {
        switch (path as NSString).pathExtension.lowercased() {
        case "a": return .staticLibrary
        case "dylib": return .dynamicLibrary
        case "framework":
            let binary = binaryPath ?? "\(path)/\((path as NSString).deletingPathExtension)"
            guard !binary.hasPrefix("/"), !binary.split(separator: "/").contains("..") else { return .framework }
            return isStaticArchive(slice.appendingPathComponent(binary)) ? .staticFramework : .framework
        default: return nil
        }
    }

    /// True for an `ar` archive, or a universal file whose first slice is one.
    static func isStaticArchive(_ url: URL) -> Bool {
        guard let file = try? FileBytes(url: url),
              let head = try? file.read(at: 0, count: FatHeader.maxLength) else { return false }
        let magic = Array("!<arch>\n".utf8)
        if head.starts(with: magic) { return true }
        guard let fat = try? FatHeader(head, fileSize: file.size), let first = fat.slices.first,
              let sliceHead = try? file.read(at: first.offset, count: magic.count) else { return false }
        return sliceHead == magic
    }
}

// MARK: - .xcarchive

/// An Xcode `.xcarchive`: what its Info.plist records about the build,
/// the products inside, and the UUIDs of its dSYMs.
public struct XcodeArchiveInfo: Sendable {
    /// `ApplicationProperties`, present when the archive holds an app.
    public struct Application: Equatable, Sendable {
        public var bundleIdentifier: String?
        public var version: String?
        public var build: String?
        public var signingIdentity: String?
        public var team: String?
        public var architectures: [String]
        /// Relative to `Products/`, such as "Applications/Foo.app".
        public var path: String?
    }

    public struct DebugSymbols: Equatable, Sendable {
        public var name: String
        /// Every architecture of every DWARF file inside; empty when none
        /// could be read.
        public var slices: [DSYMInfo.Slice]
    }

    public var name: String
    public var scheme: String?
    public var created: Date?
    public var archiveVersion: String?
    public var application: Application?
    /// Bundles and loose files under `Products/`, relative to it, sorted.
    public var products: [String]
    /// The first `debugSymbolLimit` dSYMs under `dSYMs/`, by name.
    public var debugSymbols: [DebugSymbols]
    /// How many dSYMs the archive holds, including any not read.
    public var debugSymbolCount: Int

    public static let productLimit = 200
    public static let debugSymbolLimit = 32

    public static func read(at url: URL) throws -> XcodeArchiveInfo {
        try requireFolder(url, kind: "an Xcode archive")
        let manager = FileManager.default
        let productsFolder = url.appendingPathComponent("Products", isDirectory: true)
        let plist = BundleInfo.readPlist(url.appendingPathComponent("Info.plist"))
        guard plist != nil || manager.fileExists(atPath: productsFolder.path) else {
            throw ArchiveError.corrupt("The archive has neither an Info.plist nor a Products folder")
        }
        let values = plist ?? [:]

        var application: Application?
        if let properties = values["ApplicationProperties"] as? [String: Any] {
            application = Application(
                bundleIdentifier: text(properties["CFBundleIdentifier"]),
                version: text(properties["CFBundleShortVersionString"]),
                build: text(properties["CFBundleVersion"]),
                signingIdentity: text(properties["SigningIdentity"]),
                team: text(properties["Team"]),
                architectures: properties["Architectures"] as? [String] ?? [],
                path: text(properties["ApplicationPath"]))
        }

        let symbolsFolder = url.appendingPathComponent("dSYMs", isDirectory: true)
        let symbolNames = ((try? manager.contentsOfDirectory(atPath: symbolsFolder.path)) ?? [])
            .filter { ($0 as NSString).pathExtension.lowercased() == "dsym" }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let debugSymbols = symbolNames.prefix(debugSymbolLimit).map { name in
            let info = try? DSYMInfo.read(at: symbolsFolder.appendingPathComponent(name))
            return DebugSymbols(name: name, slices: info?.files.flatMap(\.slices) ?? [])
        }

        return XcodeArchiveInfo(
            name: text(values["Name"]) ?? url.deletingPathExtension().lastPathComponent,
            scheme: text(values["SchemeName"]),
            created: values["CreationDate"] as? Date,
            archiveVersion: describe(values["ArchiveVersion"]),
            application: application,
            products: products(in: productsFolder),
            debugSymbols: Array(debugSymbols),
            debugSymbolCount: symbolNames.count)
    }

    /// Bundles count as one product each; their insides aren't listed.
    private static func products(in folder: URL) -> [String] {
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
            options: [.skipsHiddenFiles]) else { return [] }
        let base = folder.standardizedFileURL.path + "/"
        var products: [String] = []
        var visited = 0
        for case let item as URL in enumerator {
            visited += 1
            guard visited <= 5_000, products.count < productLimit else { break }
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            let isBundle = values?.isPackage == true || (values?.isDirectory == true && !item.pathExtension.isEmpty)
            if isBundle { enumerator.skipDescendants() }
            guard isBundle || values?.isDirectory != true else { continue }
            let path = item.standardizedFileURL.path
            products.append(path.hasPrefix(base) ? String(path.dropFirst(base.count)) : item.lastPathComponent)
        }
        return products.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

// MARK: - .dSYM

/// A `.dSYM` bundle: the UUID of each architecture of each DWARF file
/// inside, which is what crash reports are matched against.
public struct DSYMInfo: Sendable {
    public struct Slice: Equatable, Sendable {
        public var architecture: String
        public var uuid: UUID?
    }

    public struct DebugFile: Equatable, Sendable {
        public var name: String
        public var size: UInt64?
        public var slices: [Slice]
        /// Why the file's headers couldn't be read, when they couldn't.
        public var problem: String?
    }

    /// The dSYM's own identifier, "com.apple.xcode.dsym." and the app's.
    public var bundleIdentifier: String?
    public var version: String?
    public var build: String?
    /// The first `fileLimit` files under `Contents/Resources/DWARF/`, by name.
    public var files: [DebugFile]
    public var fileCount: Int
    /// nil when the folder holds too many files to add up quickly.
    public var totalSize: UInt64?

    public static let fileLimit = 64

    public static func read(at url: URL) throws -> DSYMInfo {
        try requireFolder(url, kind: "a dSYM bundle")
        let manager = FileManager.default
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        let dwarf = contents.appendingPathComponent("Resources/DWARF", isDirectory: true)
        let plist = BundleInfo.readPlist(contents.appendingPathComponent("Info.plist"))
        let names = try? manager.contentsOfDirectory(atPath: dwarf.path)
        guard plist != nil || names != nil else {
            throw ArchiveError.corrupt("\(url.lastPathComponent) has no Info.plist or DWARF folder")
        }
        let values = plist ?? [:]
        let fileNames = (names ?? []).filter { !$0.hasPrefix(".") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let files = fileNames.prefix(fileLimit).map { name -> DebugFile in
            let file = dwarf.appendingPathComponent(name)
            let size = (try? manager.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.uint64Value
            do {
                let binary = try MachOInfo.read(at: file)
                return DebugFile(name: name, size: size,
                                 slices: binary.slices.map { Slice(architecture: $0.architecture, uuid: $0.uuid) })
            } catch {
                return DebugFile(name: name, size: size, slices: [], problem: String(describing: error))
            }
        }
        return DSYMInfo(
            bundleIdentifier: text(values["CFBundleIdentifier"]),
            version: text(values["CFBundleShortVersionString"]),
            build: text(values["CFBundleVersion"]),
            files: Array(files),
            fileCount: fileNames.count,
            totalSize: folderSize(url))
    }
}

// MARK: - Extensions, kexts and plug-ins

/// A loadable bundle that isn't an app: the same Info.plist fields, binary
/// and signature as an app, plus the few keys particular to its kind.
public struct PluginInfo: Sendable {
    public enum Kind: String, Sendable {
        case appExtension, kernelExtension, loadableBundle, plugIn, xpcService, systemExtension
        case quickLookGenerator, spotlightImporter, screenSaver, preferencePane

        public init(pathExtension: String) {
            switch pathExtension.lowercased() {
            case "appex": self = .appExtension
            case "kext": self = .kernelExtension
            case "plugin": self = .plugIn
            case "xpc": self = .xpcService
            case "systemextension": self = .systemExtension
            case "qlgenerator": self = .quickLookGenerator
            case "mdimporter": self = .spotlightImporter
            case "saver": self = .screenSaver
            case "prefpane": self = .preferencePane
            default: self = .loadableBundle
            }
        }

        public var displayName: String {
            switch self {
            case .appExtension: return "App extension"
            case .kernelExtension: return "Kernel extension"
            case .loadableBundle: return "Bundle"
            case .plugIn: return "Plug-in"
            case .xpcService: return "XPC service"
            case .systemExtension: return "System extension"
            case .quickLookGenerator: return "Quick Look generator"
            case .spotlightImporter: return "Spotlight importer"
            case .screenSaver: return "Screen saver"
            case .preferencePane: return "Preference pane"
            }
        }
    }

    public var kind: Kind
    public var bundle: BundleInfo
    /// `NSExtensionPointIdentifier` for an app extension (or its
    /// ExtensionKit equivalent); `NSSystemExtensionPointIdentifier` for a
    /// system extension.
    public var extensionPoint: String?
    public var principalClass: String?
    /// How many libraries a kext declares in `OSBundleLibraries`.
    public var kernelLibraryCount: Int?
    /// An XPC service's `ServiceType` (Application, User or System).
    public var serviceType: String?
    /// The types a Quick Look or Spotlight plug-in handles.
    public var contentTypes: [String]

    public static func read(at url: URL) throws -> PluginInfo {
        let kind = Kind(pathExtension: url.pathExtension)
        let (bundle, plist) = try BundleInfo.readLoadable(at: url, kind: "a bundle")
        let extensionAttributes = plist["NSExtension"] as? [String: Any]
        let kitAttributes = plist["EXAppExtensionAttributes"] as? [String: Any]

        var contentTypes: [String] = []
        let attributes = extensionAttributes?["NSExtensionAttributes"] as? [String: Any]
        let declared = (attributes?["QLSupportedContentTypes"] as? [String] ?? [])
            + (plist["CFBundleDocumentTypes"] as? [[String: Any]] ?? []).flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
        for type in declared where !contentTypes.contains(type) { contentTypes.append(type) }

        return PluginInfo(
            kind: kind,
            bundle: bundle,
            extensionPoint: text(extensionAttributes?["NSExtensionPointIdentifier"])
                ?? text(kitAttributes?["EXExtensionPointIdentifier"])
                ?? text(plist["NSSystemExtensionPointIdentifier"]),
            principalClass: text(extensionAttributes?["NSExtensionPrincipalClass"])
                ?? text(kitAttributes?["EXPrincipalClass"])
                ?? text(plist["NSPrincipalClass"]),
            kernelLibraryCount: (plist["OSBundleLibraries"] as? [String: Any])?.count,
            serviceType: text((plist["XPCService"] as? [String: Any])?["ServiceType"]),
            contentTypes: contentTypes)
    }
}

// MARK: - Helpers

private func requireFolder(_ url: URL, kind: String) throws {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        throw ArchiveError.unrecognized("\(url.lastPathComponent) isn't \(kind)")
    }
}

/// A non-empty string value.
private func text(_ value: Any?) -> String? {
    (value as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
}

/// A string or number value as text.
private func describe(_ value: Any?) -> String? {
    if let number = value as? NSNumber { return number.stringValue }
    return text(value)
}

/// The total size of the files in a folder; nil past `limit` items, so a
/// huge bundle doesn't stall the preview.
func folderSize(_ url: URL, limit: Int = 20_000) -> UInt64? {
    let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
    guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else { return nil }
    var total: UInt64 = 0
    var count = 0
    for case let item as URL in enumerator {
        count += 1
        guard count <= limit else { return nil }
        guard let values = try? item.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
        total += UInt64(values.fileSize ?? 0)
    }
    return total
}
