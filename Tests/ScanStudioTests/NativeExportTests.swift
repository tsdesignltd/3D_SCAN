import Foundation
import SceneKit
import XCTest
@testable import ScanStudio

final class NativeExportTests: XCTestCase {
    func testTriangleScaleAndFileFormats() throws {
        let vertices = [SCNVector3(0,0,0), SCNVector3(1,0,0), SCNVector3(0,1,0)]
        let source = SCNGeometrySource(vertices: vertices)
        let element = SCNGeometryElement(indices: [UInt16(0),1,2], primitiveType: .triangles)
        let node = SCNNode(geometry: SCNGeometry(sources: [source], elements: [element]))
        let scene = SCNScene()
        scene.rootNode.addChildNode(node)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        _ = try exportScene(scene, to: temporary, obj: true, stl: true, axis: "X", dimension: 100)
        let stl = try Data(contentsOf: temporary.appendingPathComponent("model.stl"))
        XCTAssertEqual(stl.count, 134)
        XCTAssertEqual(Array(stl[80..<84]), [1,0,0,0])
        let x = stl.withUnsafeBytes { Float(bitPattern: UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 108, as: UInt32.self))) }
        // Offset 108: second STL vertex X (84+12+12).
        XCTAssertEqual(x, 100, accuracy: 0.0001)
        let obj = try String(contentsOf: temporary.appendingPathComponent("model.obj"), encoding: .utf8)
        XCTAssertTrue(obj.contains("v 0.1 0.0 0.0"))
        XCTAssertTrue(obj.contains("f 1 2 3"))
    }

    func testSaveAfterGenerationCopiesUSDZWithoutOverwriting() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let temporary = root.appendingPathComponent("preview", isDirectory: true)
        let destination = root.appendingPathComponent("chosen", isDirectory: true)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let source = temporary.appendingPathComponent("model.usdz")
        let data = Data("mock USDZ bytes for copy test".utf8)
        try data.write(to: source)
        let result = ScanResult(folder: temporary, usdz: source)
        let first = try saveScan(result: result, destination: destination, usdz: true, obj: false, stl: false, axis: "Z", dimension: nil)
        let second = try saveScan(result: result, destination: destination, usdz: true, obj: false, stl: false, axis: "Z", dimension: nil)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.deletingLastPathComponent(), destination)
        XCTAssertEqual(try Data(contentsOf: first.appendingPathComponent("model.usdz")), data)
        XCTAssertEqual(try Data(contentsOf: second.appendingPathComponent("model.usdz")), data)
        XCTAssertEqual(try Data(contentsOf: source), data)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: destination.path).count, 2)
    }

    func testFailedSaveDoesNotDeletePreview() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("model.usdz")
        try Data("preview".utf8).write(to: source)
        let result = ScanResult(folder: root, usdz: source)
        let missing = root.appendingPathComponent("not-created", isDirectory: true)
        XCTAssertThrowsError(try saveScan(result: result, destination: missing, usdz: true, obj: false, stl: false, axis: "Z", dimension: nil))
        XCTAssertTrue(fm.fileExists(atPath: source.path))
        XCTAssertFalse(fm.fileExists(atPath: missing.path))
    }
}
