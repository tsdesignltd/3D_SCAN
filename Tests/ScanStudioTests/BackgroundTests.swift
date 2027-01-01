import XCTest
import CoreImage
import ImageIO
@testable import ScanStudio

final class BackgroundTests: XCTestCase {
    func testTransparentBackgroundBecomesUniformGrayWithoutCropping() throws {
        let rect = CGRect(x: 0, y: 0, width: 80, height: 40)
        let source = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: rect)
        let out = try Background.flatten(source)
        XCTAssertEqual(out.width, 80)
        XCTAssertEqual(out.height, 40)
        var pixel = [UInt8](repeating: 0, count: 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(out, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertEqual(pixel[3], 255)
        XCTAssertTrue((100...160).contains(Int(pixel[0])))
        XCTAssertLessThan(abs(Int(pixel[0]) - Int(pixel[2])), 4)
        let bytes = try encodeJPEG(out)
        XCTAssertNotNil(CGImageSourceCreateWithData(bytes as CFData, nil))
    }
    func testInvalidPhotoStopsLocalPreparation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertThrowsError(try Background.localFolder([dir.appendingPathComponent("missing.jpg")], output: dir))
    }
}
