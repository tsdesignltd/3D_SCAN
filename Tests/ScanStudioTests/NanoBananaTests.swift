import XCTest
import SceneKit
@testable import ScanStudio

final class LocalHullTests: XCTestCase {
    func testOfflineRoundTrip() throws {
        let side = try Outline([UInt8](repeating:255,count:200),width:20,height:10)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        for n in 1...3 {
            let mesh = try LocalHull.build(Array(repeating:side,count:n),depth:0.4,resolution:32)
            XCTAssertGreaterThan(mesh.indices.count, 100)
            XCTAssertTrue(mesh.indices.allSatisfy { $0 >= 0 && Int($0) < mesh.points.count })
            let file = dir.appendingPathComponent("mesh\(n).usdz")
            try mesh.write(file)
            let result = ScanResult(folder:dir,usdz:file)
            let out = try saveScan(result:result,destination:dir,usdz:true,obj:true,stl:true,axis:"X",dimension:100)
            XCTAssertTrue(FileManager.default.fileExists(atPath:out.appendingPathComponent("model.usdz").path))
        }
    }
    func testEmpty() {
        XCTAssertThrowsError(try Outline([UInt8](repeating:0,count:100),width:10,height:10))
    }
}
