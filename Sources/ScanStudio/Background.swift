import Foundation
import Vision
import CoreImage
import ImageIO

enum Background {
    static let context = CIContext(options: [.cacheIntermediates: false])
    static func flatten(_ image: CIImage) throws -> CGImage {
        let gray = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: image.extent)
        guard let output = context.createCGImage(image.composited(over: gray), from: image.extent) else {
            throw ScanFailure.message("背景の合成に失敗しました。")
        }
        return output
    }
    static func remove(_ source: CGImageSource, name: String, limit: Int = 4096) throws -> CGImage {
        try autoreleasepool {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: limit
            ]
            guard let input = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw ScanFailure.message("画像を開けませんでした（\(name)）。")
            }
            let handler = VNImageRequestHandler(cgImage: input, options: [:])
            let request = VNGenerateForegroundInstanceMaskRequest()
            do {
                try handler.perform([request])
                guard let mask = request.results?.first, !mask.allInstances.isEmpty else {
                    throw ScanFailure.message("被写体が見つかりません。")
                }
                let cutout = try mask.generateMaskedImage(ofInstances: mask.allInstances, from: handler, croppedToInstancesExtent: false)
                return try flatten(CIImage(cvPixelBuffer: cutout))
            } catch {
                throw ScanFailure.message("背景削除に失敗しました（\(name)）。被写体がはっきりした写真を使用してください。\n" + error.localizedDescription)
            }
        }
    }

    static func localFolder(_ files: [URL], output: URL) throws -> URL {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for (i, file) in files.enumerated() {
            try Task.checkCancellation()
            guard let src = CGImageSourceCreateWithURL(file as CFURL, nil) else {
                throw ScanFailure.message("読み込めません: " + file.lastPathComponent)
            }
            let image = try remove(src, name: file.lastPathComponent)
            try encodeJPEG(image).write(to: output.appendingPathComponent(String(format: "clean_%04d.jpg", i)), options: .atomic)
        }
        return output
    }
}
