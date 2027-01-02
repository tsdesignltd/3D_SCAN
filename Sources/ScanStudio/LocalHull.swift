import Foundation
import Vision
import CoreImage
import SceneKit
import simd

struct Outline {
    let w: Int, h: Int
    let pixels: [UInt8]
    init(_ raw: [UInt8], width: Int, height: Int) throws {
        var left = width, right = -1, bottom = height, top = -1
        for i in raw.indices where raw[i] >= 128 {
            left = min(left,i % width); right = max(right,i % width)
            bottom = min(bottom,i / width); top = max(top,i / width)
        }
        guard right-left >= 3, top-bottom >= 3 else { throw ScanFailure.message("輪郭が小さすぎます。被写体が大きく写った写真を選んでください。") }
        w = right-left+1; h = top-bottom+1
        var data = [UInt8]()
        for y in bottom...top { data.append(contentsOf: raw[(y*width+left)...(y*width+right)]) }
        pixels = data
    }
    func inside(_ u: Float, _ v: Float) -> Bool {
        guard u >= 0, v >= 0, u < 1, v < 1 else { return false }
        return pixels[Int(v*Float(h))*w+Int(u*Float(w))] >= 128
    }
    static func load(_ url: URL) throws -> Outline {
        try autoreleasepool {
            let opts: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:1600]
            guard let src = CGImageSourceCreateWithURL(url as CFURL,nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(src,0,opts as CFDictionary) else { throw ScanFailure.message("画像を開けません: " + url.lastPathComponent) }
            let handler = VNImageRequestHandler(cgImage:image, options:[:])
            let request = VNGenerateForegroundInstanceMaskRequest()
            try handler.perform([request])
            guard let mask = request.results?.first, !mask.allInstances.isEmpty else { throw ScanFailure.message("被写体を検出できません: " + url.lastPathComponent) }
            let buffer = try mask.generateScaledMaskForImage(forInstances:mask.allInstances, from:handler)
            let ci = CIImage(cvPixelBuffer:buffer)
            let width = Int(ci.extent.width), height = Int(ci.extent.height)
            var bytes = [UInt8](repeating:0,count:width*height)
            bytes.withUnsafeMutableBytes { ptr in
                Background.context.render(ci,toBitmap:ptr.baseAddress!,rowBytes:width,bounds:ci.extent,format:.L8,colorSpace:nil)
            }
            return try Outline(bytes,width:width,height:height)
        }
    }
}

struct LocalHull {
    typealias V = SIMD3<Float>
    var points = [V]()
    var indices = [Int32]()
    // Intersect orthographic silhouettes. Sample at cell centers with an empty border.
    static func build(_ views: [Outline], depth: Float, resolution n: Int) throws -> LocalHull {
        guard let side = views.first, (1...3).contains(views.count), (16...192).contains(n), depth.isFinite else { throw ScanFailure.message("画像を1〜3枚選択してください。") }
        let aspect = Float(side.h)/Float(side.w)
        let ratio = views.count > 1 ? aspect * Float(views[1].w)/Float(views[1].h) : depth
        let scale = Float(n)/max(1,aspect,ratio)
        let nx = max(5,Int(scale.rounded())), ny = max(5,Int((scale*aspect).rounded())), nz = max(5,Int((scale*max(0.02,ratio)).rounded()))
        let a = nx+2, b = a*(ny+2)
        var solid = [Bool](repeating:false,count:b*(nz+2))
        for x in 1...nx {
            try Task.checkCancellation()
            let u = (Float(x)-0.5)/Float(nx)
            let rows = (1...ny).filter { side.inside(u,(Float($0)-0.5)/Float(ny)) }
            guard let low = rows.first, let high = rows.last else { continue }
            for y in rows {
                let v = (Float(y)-0.5)/Float(ny)
                let t = Float(2*y-low-high)/Float(high-low+1)
                for z in 1...nz {
                    let d = (Float(z)-0.5)/Float(nz)
                    if views.count == 1 {
                        let f = 2*d-1
                        let end = 2*u-1
                        if t*t*t*t + f*f*f*f + powf(end,12) > 1 { continue }
                    } else if !views[1].inside(d,v) { continue }
                    if views.count == 3 && !views[2].inside(u,1-d) { continue }
                    solid[x+y*a+z*b] = true
                }
            }
        }
        // Surface nets: one vertex per boundary cell, shared by adjacent quads.
        var mesh = LocalHull()
        var vertices = [Int32](repeating:-1,count:solid.count)
        let offsets = [0,1,a,a+1,b,b+1,a+b,a+b+1]
        let center = V(Float(nx),Float(ny),Float(nz))*0.5
        for z in 0...nz {
            try Task.checkCancellation()
            for y in 0...ny { for x in 0...nx {
                let i = x+y*a+z*b
                let s = solid[i]
                if !offsets.contains(where: { solid[i+$0] != s }) { continue }
                vertices[i] = Int32(mesh.points.count)
                mesh.points.append((V(Float(x),Float(y),Float(z))-center)/Float(nx))
                func face(_ p:Int,_ q:Int) {
                    let m = vertices[i], l = vertices[i-p], k = vertices[i-p-q], j = vertices[i-q]
                    mesh.indices.append(contentsOf:s ? [m,l,k,m,k,j] : [m,j,k,m,k,l])
                }
                if solid[i+1] != s { face(a,b) }
                if solid[i+a] != s { face(b,1) }
                if solid[i+b] != s { face(1,a) }
            }}
        }
        guard !mesh.indices.isEmpty else { throw ScanFailure.message("輪郭の重なりがありません。画像の順番と向きを確認してください。") }
        for _ in 0..<5 {
            var sums = [V](repeating:.zero,count:mesh.points.count)
            var counts = [Float](repeating:0,count:sums.count)
            for i in mesh.indices.indices {
                let j = Int(mesh.indices[i]), k = Int(mesh.indices[i%3 == 2 ? i-2 : i+1])
                sums[j] += mesh.points[k]; counts[j] += 1
            }
            for i in sums.indices where counts[i] > 0 { mesh.points[i] = mesh.points[i]*0.5 + sums[i]*(0.5/counts[i]) }
        }
        return mesh
    }

    func write(_ url: URL) throws {
        let scene = SCNScene()
        let source = SCNGeometrySource(vertices:points.map { SCNVector3($0.x,$0.y,$0.z) })
        let faces = SCNGeometryElement(indices:indices,primitiveType:.triangles)
        let geometry = SCNGeometry(sources:[source],elements:[faces])
        geometry.firstMaterial = SCNMaterial()
        let node = SCNNode(geometry:geometry)
        node.name = "LocalHull"
        scene.rootNode.addChildNode(node)
        guard scene.write(to:url, options:nil, delegate:nil, progressHandler:nil) else { throw ScanFailure.message("ローカルモデルを書き出せませんでした。") }
        let check = try SCNScene(url:url, options:nil)
        guard check.rootNode.childNodes(passingTest: { node,_ in node.geometry != nil }).count > 0 else { throw ScanFailure.message("モデルの読み込みに失敗しました。") }
    }
}
