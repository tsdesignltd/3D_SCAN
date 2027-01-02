import Foundation
import ImageIO
import UniformTypeIdentifiers

func encodeJPEG(_ cg: CGImage) throws -> Data {
    let bytes = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw ScanFailure.message("JPEGに変換できませんでした。")
    }
    CGImageDestinationAddImage(destination, cg, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw ScanFailure.message("JPEGの書き込みに失敗しました。") }
    return bytes as Data
}

