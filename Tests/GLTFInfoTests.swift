import XCTest
@testable import SpyglassKit

/// A textured cube: 24 vertices, 36 indices, one material, texture and
/// animation, with its buffer and image in files next to it.
private let cube = #"""
{
  "asset": { "version": "2.0", "generator": "Spyglass test" },
  "scene": 0,
  "scenes": [{ "nodes": [0] }],
  "nodes": [{ "mesh": 0 }],
  "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0, "NORMAL": 1, "TEXCOORD_0": 2 }, "indices": 3, "material": 0 }] }],
  "accessors": [
    { "bufferView": 0, "componentType": 5126, "count": 24, "type": "VEC3" },
    { "bufferView": 1, "componentType": 5126, "count": 24, "type": "VEC3" },
    { "bufferView": 2, "componentType": 5126, "count": 24, "type": "VEC2" },
    { "bufferView": 3, "componentType": 5123, "count": 36, "type": "SCALAR" }
  ],
  "materials": [{ "pbrMetallicRoughness": { "baseColorTexture": { "index": 0 } } }],
  "textures": [{ "source": 0 }],
  "images": [{ "uri": "cube.png" }],
  "buffers": [{ "uri": "cube.bin", "byteLength": 840 }],
  "animations": [{ "channels": [], "samplers": [] }]
}
"""#

private func le(_ value: UInt32) -> Data {
    withUnsafeBytes(of: value.littleEndian) { Data($0) }
}

private let glbMagic: UInt32 = 0x4654_6C67
private let jsonChunk: UInt32 = 0x4E4F_534A
private let binChunk: UInt32 = 0x004E_4942

/// A GLB container: the 12-byte header, the JSON chunk padded with spaces,
/// then the BIN chunk padded with zeros when there is one.
private func glb(_ json: String, bin: Data? = nil) -> Data {
    var text = Data(json.utf8)
    while text.count % 4 != 0 { text.append(0x20) }
    var body = le(UInt32(text.count)) + le(jsonChunk) + text
    if var bin {
        while bin.count % 4 != 0 { bin.append(0) }
        body += le(UInt32(bin.count)) + le(binChunk) + bin
    }
    return le(glbMagic) + le(2) + le(UInt32(12 + body.count)) + body
}

final class GLTFInfoTests: XCTestCase {

    private func parse(_ json: String) throws -> GLTFInfo {
        try GLTFInfo.parse(Data(json.utf8))
    }

    private func temporaryFile(_ name: String, _ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("GLTFInfoTests-\(UUID().uuidString)-\(name)")
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: - Counts

    func testCountsWhatAGLTFDocumentContains() throws {
        let info = try parse(cube)
        XCTAssertEqual(info.version, "2.0")
        XCTAssertEqual(info.generator, "Spyglass test")
        XCTAssertFalse(info.isBinary)
        XCTAssertEqual(info.meshCount, 1)
        XCTAssertEqual(info.triangleCount, 12)
        XCTAssertEqual(info.vertexCount, 24)
        XCTAssertEqual(info.materialCount, 1)
        XCTAssertEqual(info.textureCount, 1)
        XCTAssertEqual(info.animationCount, 1)
    }

    func testTrianglesFollowEachPrimitivesMode() throws {
        let info = try parse(#"""
        {
          "asset": { "version": "2.0" },
          "accessors": [{ "count": 9 }, { "count": 36 }, { "count": 6 }, { "count": 5 }],
          "meshes": [{ "primitives": [
            { "attributes": { "POSITION": 0 }, "indices": 1 },
            { "attributes": { "POSITION": 0 }, "mode": 4 },
            { "attributes": { "POSITION": 0 }, "indices": 2, "mode": 5 },
            { "attributes": { "POSITION": 3 }, "mode": 6 },
            { "attributes": { "POSITION": 0 }, "mode": 0 },
            { "attributes": { "POSITION": 0 }, "indices": 2, "mode": 1 }
          ] }]
        }
        """#)
        // 36 indexed / 3, then 9 / 3, a 6-index strip, a 5-vertex fan, and no
        // triangles from points or lines.
        XCTAssertEqual(info.triangleCount, 12 + 3 + 4 + 3)
    }

    func testVerticesCountEachPositionAccessorOnce() throws {
        let info = try parse(#"""
        {
          "asset": { "version": "2.0" },
          "accessors": [{ "count": 9 }, { "count": 5 }],
          "meshes": [
            { "primitives": [{ "attributes": { "POSITION": 0 } }, { "attributes": { "POSITION": 0 }, "mode": 0 }] },
            { "primitives": [{ "attributes": { "POSITION": 1 }, "mode": 0 }] }
          ]
        }
        """#)
        XCTAssertEqual(info.vertexCount, 14)
        XCTAssertEqual(info.meshCount, 2)
    }

    func testIgnoresCountsThatArentValid() throws {
        let info = try parse(#"""
        {
          "asset": { "version": "2.0" },
          "accessors": [{ "count": -3 }, { "count": "12" }, {}, { "count": 4.5 }],
          "meshes": [{ "primitives": [
            { "attributes": { "POSITION": 0 } },
            { "attributes": { "POSITION": 1 } },
            { "attributes": { "POSITION": 2 } },
            { "attributes": { "POSITION": 3 } },
            { "attributes": { "POSITION": 7 } },
            { "attributes": {} },
            { "attributes": { "POSITION": 0 }, "indices": 9 },
            "not a primitive"
          ] }, "not a mesh"],
          "materials": {}
        }
        """#)
        XCTAssertEqual(info.triangleCount, 0)
        XCTAssertEqual(info.vertexCount, 0)
        XCTAssertEqual(info.meshCount, 2)
        XCTAssertEqual(info.materialCount, 0)
    }

    // MARK: - Summary

    func testSummaryListsTheCountsAndGenerator() throws {
        XCTAssertEqual(try parse(cube).summary,
                       "1 mesh · 12 triangles · 24 vertices · 1 material · 1 texture · 1 animation · Made with Spyglass test")
    }

    func testSummaryLeavesOutWhatTheModelLacks() throws {
        let info = try parse(#"""
        {
          "asset": { "version": "2.0" },
          "accessors": [{ "count": 6 }],
          "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 } }] },
                     { "primitives": [{ "attributes": { "POSITION": 0 } }] }]
        }
        """#)
        XCTAssertEqual(info.summary, "2 meshes · 4 triangles · 6 vertices")
    }

    func testSummaryOfAModelWithoutMeshes() throws {
        let info = try parse(#"{ "asset": { "version": "2.0", "generator": "  " }, "nodes": [{}], "animations": [{}, {}] }"#)
        XCTAssertNil(info.generator)
        XCTAssertEqual(info.summary, "No meshes · 2 animations")
    }

    // MARK: - Extensions and external files

    func testReportsExtensions() throws {
        let info = try parse(#"""
        {
          "asset": { "version": "2.0" },
          "extensionsUsed": ["KHR_draco_mesh_compression", "KHR_materials_unlit", 7],
          "extensionsRequired": ["KHR_draco_mesh_compression"]
        }
        """#)
        XCTAssertEqual(info.extensionsUsed, ["KHR_draco_mesh_compression", "KHR_materials_unlit"])
        XCTAssertEqual(info.extensionsRequired, ["KHR_draco_mesh_compression"])
    }

    func testListsExternalBuffersAndImagesButNotEmbeddedData() throws {
        let info = try parse(#"""
        {
          "asset": { "version": "2.0" },
          "buffers": [
            { "uri": "cube.bin", "byteLength": 4 },
            { "uri": "data:application/octet-stream;base64,AAAAAA==", "byteLength": 4 },
            { "byteLength": 4 }
          ],
          "images": [
            { "uri": "textures/wood%20grain.png" },
            { "uri": "DATA:image/png;base64,iVBORw0KGgo=" },
            { "bufferView": 0, "mimeType": "image/png" },
            { "uri": "cube.bin" },
            { "uri": "" }
          ]
        }
        """#)
        XCTAssertEqual(info.externalURIs, ["cube.bin", "textures/wood%20grain.png"])
    }

    func testResolvesURIsNextToTheModel() {
        let folder = URL(fileURLWithPath: "/models/car", isDirectory: true)
        func path(_ uri: String) -> String? { GLTFInfo.fileURL(for: uri, relativeTo: folder)?.path }
        XCTAssertEqual(path("car.bin"), "/models/car/car.bin")
        XCTAssertEqual(path("textures/wood%20grain.png"), "/models/car/textures/wood grain.png")
        XCTAssertEqual(path("textures/wood grain.png"), "/models/car/textures/wood grain.png")
        XCTAssertEqual(path("./parts/../car.bin"), "/models/car/car.bin")
        XCTAssertEqual(path("../shared/paint.png"), "/models/shared/paint.png")
        XCTAssertEqual(path("car.bin?v=2#wheels"), "/models/car/car.bin")
        XCTAssertNil(path("https://example.com/car.bin"))
        XCTAssertNil(path("data:application/octet-stream;base64,AAAA"))
        XCTAssertNil(path(""))
        XCTAssertNil(path("#only-a-fragment"))
    }

    // MARK: - GLB

    func testReadsTheJSONChunkOfAGLB() throws {
        let info = try GLTFInfo.parse(glb(cube, bin: Data(count: 840)))
        XCTAssertTrue(info.isBinary)
        XCTAssertEqual(info.meshCount, 1)
        XCTAssertEqual(info.triangleCount, 12)
        XCTAssertEqual(info.vertexCount, 24)
        XCTAssertEqual(info.generator, "Spyglass test")
    }

    func testReadsAGLBWithoutABinaryChunk() throws {
        XCTAssertEqual(try GLTFInfo.parse(glb(cube)).textureCount, 1)
    }

    func testRejectsTruncatedGLBs() {
        let file = glb(cube, bin: Data(count: 16))
        // The magic alone, a partial header, a header without chunks, and a
        // JSON chunk cut short.
        for length in [4, 11, 12, 19, 40] {
            XCTAssertThrowsError(try GLTFInfo.parse(file.prefix(length)), "\(length) bytes") { error in
                guard case .malformed = error as? GLTFError else { return XCTFail("\(error)") }
            }
        }
    }

    func testRejectsAGLBThatDoesntStartWithJSON() {
        let file = le(glbMagic) + le(2) + le(28) + le(8) + le(binChunk) + Data(count: 8)
        XCTAssertThrowsError(try GLTFInfo.parse(file)) { error in
            guard case .malformed = error as? GLTFError else { return XCTFail("\(error)") }
        }
    }

    // MARK: - Not glTF 2.0

    func testRejectsGLTF1() {
        XCTAssertThrowsError(try parse(#"{ "asset": { "version": "1.0" }, "meshes": {} }"#)) { error in
            XCTAssertEqual(error as? GLTFError, .unsupportedVersion("1.0"))
        }
    }

    func testRejectsTheGLTF1BinaryContainer() {
        // glTF 1.0's container: version 1, then the content's length and format.
        let content = Data(#"{"asset":{"version":"1.0"}}"#.utf8)
        let file = le(glbMagic) + le(1) + le(UInt32(20 + content.count)) + le(UInt32(content.count)) + le(0) + content
        XCTAssertThrowsError(try GLTFInfo.parse(file)) { error in
            XCTAssertEqual(error as? GLTFError, .unsupportedVersion("1.0"))
        }
    }

    func testRejectsJSONThatIsntGLTF() {
        for json in ["", "not json", "[1, 2]", #"{ "name": "package" }"#, #"{ "asset": {} }"#,
                     #"{ "asset": { "version": 2 } }"#, #"{ "asset": "2.0" }"#] {
            XCTAssertThrowsError(try parse(json), json) { error in
                guard case .notGLTF = error as? GLTFError else { return XCTFail("\(json): \(error)") }
            }
        }
    }

    func testSkipsAByteOrderMark() throws {
        let info = try GLTFInfo.parse(Data([0xEF, 0xBB, 0xBF]) + Data(cube.utf8))
        XCTAssertEqual(info.meshCount, 1)
    }

    // MARK: - Files

    func testReadsAGLTFFile() throws {
        let url = try temporaryFile("cube.gltf", Data(cube.utf8))
        XCTAssertEqual(try GLTFInfo.read(at: url).triangleCount, 12)
    }

    func testReadsOnlyTheJSONChunkOfAGLBFile() throws {
        // The BIN chunk claims far more bytes than the file holds; reading
        // stops after the JSON chunk, so the counts still come through.
        let url = try temporaryFile("cube.glb", glb(cube) + le(1_000_000) + le(binChunk))
        let info = try GLTFInfo.read(at: url)
        XCTAssertTrue(info.isBinary)
        XCTAssertEqual(info.vertexCount, 24)
    }

    func testReportsAGLBFileCutShortInItsJSON() throws {
        let url = try temporaryFile("cut.glb", glb(cube).prefix(40))
        XCTAssertThrowsError(try GLTFInfo.read(at: url)) { error in
            guard case .malformed = error as? GLTFError else { return XCTFail("\(error)") }
        }
    }

    func testRefusesJSONOverTheSizeLimit() throws {
        let gltf = try temporaryFile("cube.gltf", Data(cube.utf8))
        XCTAssertThrowsError(try GLTFInfo.read(at: gltf, maxJSONSize: 100)) { error in
            XCTAssertEqual(error as? GLTFError, .tooLarge)
        }
        let binary = try temporaryFile("cube.glb", glb(cube))
        XCTAssertThrowsError(try GLTFInfo.read(at: binary, maxJSONSize: 100)) { error in
            XCTAssertEqual(error as? GLTFError, .tooLarge)
        }
        XCTAssertNoThrow(try GLTFInfo.read(at: binary, maxJSONSize: cube.utf8.count + 3))
    }

    func testReportsAFileThatCantBeRead() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("GLTFInfoTests-missing.glb")
        XCTAssertThrowsError(try GLTFInfo.read(at: missing)) { error in
            XCTAssertEqual(error as? GLTFError, .unreadable)
        }
    }
}
