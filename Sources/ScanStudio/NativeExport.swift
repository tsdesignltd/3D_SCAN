import Foundation
import SceneKit
import simd

private struct MeshPart {
    var vertices: [SIMD3<Float>]
    var triangles: [SIMD3<UInt32>]
}

private func positions(from source: SCNGeometrySource, transform: simd_float4x4) throws -> [SIMD3<Float>] {
    guard source.usesFloatComponents, source.componentsPerVector >= 3,
          [4,8].contains(source.bytesPerComponent), source.vectorCount > 0,
          source.dataOffset >= 0, source.dataStride >= 3 * source.bytesPerComponent,
          source.dataOffset + (source.vectorCount - 1) * source.dataStride + 3 * source.bytesPerComponent <= source.data.count else {
        throw ScanFailure.message("対応していない頂点データ形式です。")
    }
    return try source.data.withUnsafeBytes { raw in
        try (0..<source.vectorCount).map { i in
            let base = source.dataOffset + i * source.dataStride
            func component(_ j: Int) -> Float {
                let offset = base + j * source.bytesPerComponent
                if source.bytesPerComponent == 4 {
                    return raw.loadUnaligned(fromByteOffset: offset, as: Float.self)
                }
                return Float(raw.loadUnaligned(fromByteOffset: offset, as: Double.self))
            }
            let v = transform * SIMD4<Float>(component(0), component(1), component(2), 1)
            let p = SIMD3<Float>(v.x, v.y, v.z)
            guard p.x.isFinite && p.y.isFinite && p.z.isFinite else {
                throw ScanFailure.message("無効な頂点座標があります。")
            }
            return p
        }
    }
}

private func triangles(from element: SCNGeometryElement, count: Int, flip: Bool) throws -> [SIMD3<UInt32>] {
    let n: Int
    switch element.primitiveType {
    case .triangles: n = element.primitiveCount * 3
    case .triangleStrip: n = element.primitiveCount + 2
    default: throw ScanFailure.message("三角形以外のメッシュ形式には対応していません。")
    }
    guard n >= 0, [1,2,4].contains(element.bytesPerIndex),
          n * element.bytesPerIndex <= element.data.count else {
        throw ScanFailure.message("無効なメッシュインデックスです。")
    }
    return try element.data.withUnsafeBytes { raw in
        func index(_ i: Int) -> UInt32 {
            let offset = i * element.bytesPerIndex
            switch element.bytesPerIndex {
            case 1: return UInt32(raw.loadUnaligned(fromByteOffset: offset, as: UInt8.self))
            case 2: return UInt32(raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            default: return raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            }
        }
        return try (0..<element.primitiveCount).compactMap { i -> SIMD3<UInt32>? in
            let j = element.primitiveType == .triangles ? i * 3 : i
            var a = index(j), b = index(j + 1)
            let c = index(j + 2)
            guard Int(a) < count, Int(b) < count, Int(c) < count else {
                throw ScanFailure.message("頂点参照が範囲外です。")
            }
            if a == b || b == c || a == c { return nil }
            if flip != (element.primitiveType == .triangleStrip && i % 2 == 1) { swap(&a, &b) }
            return SIMD3<UInt32>(a,b,c)
        }
    }
}

// Stage on the destination volume, publish only after every requested format succeeds.
func saveScan(result: ScanResult, destination: URL, usdz: Bool, obj: Bool, stl: Bool, axis: String, dimension: Double?) throws -> URL {
    guard usdz || obj || stl else { throw ScanFailure.message("出力形式を選択してください。") }
    let fm = FileManager.default
    let id = UUID().uuidString
    let staging = destination.appendingPathComponent(".ScanStudio-" + id + ".partial", isDirectory: true)
    let target = destination.appendingPathComponent("Scan-" + String(id.prefix(8)), isDirectory: true)
    defer { try? fm.removeItem(at: staging) }
    if obj || stl {
        let scene = try SCNScene(url: result.usdz, options: nil)
        _ = try exportScene(scene, to: staging, obj: obj, stl: stl, axis: axis, dimension: dimension)
    } else {
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
    }
    if usdz { try fm.copyItem(at: result.usdz, to: staging.appendingPathComponent("model.usdz")) }
    try fm.moveItem(at: staging, to: target)
    return target
}

// SceneKit imports the USDZ; export the actual world-space triangles, not a rendered picture.
func exportScene(_ scene: SCNScene, to dir: URL, obj: Bool, stl: Bool, axis: String, dimension: Double?) throws -> String {
    guard obj || stl else { throw ScanFailure.message("出力形式を選択してください。") }
    var parts: [MeshPart] = []
    var lo = SIMD3<Float>(repeating: .infinity)
    var hi = SIMD3<Float>(repeating: -.infinity)
    var nodes = [scene.rootNode]
    while let node = nodes.popLast() {
        nodes.append(contentsOf: node.childNodes)
        guard let geometry = node.geometry, let source = geometry.sources(for: .vertex).first else { continue }
        let transform = node.simdWorldTransform
        let vertices = try positions(from: source, transform: transform)
        var faces: [SIMD3<UInt32>] = []
        for element in geometry.elements {
            faces += try triangles(from: element, count: vertices.count, flip: simd_determinant(transform) < 0)
        }
        faces = faces.filter { t in
            let a = vertices[Int(t.x)], b = vertices[Int(t.y)], c = vertices[Int(t.z)]
            let normal = simd_cross(b-a,c-a)
            let area = simd_length_squared(normal)
            return area.isFinite && area > 0
        }
        guard !faces.isEmpty else { continue }
        // Bounds reflect only vertices referenced by retained faces.
        for face in faces {
            for i in [face.x, face.y, face.z] {
                lo = simd_min(lo, vertices[Int(i)])
                hi = simd_max(hi, vertices[Int(i)])
            }
        }
        parts.append(MeshPart(vertices: vertices, triangles: faces))
    }
    let count = parts.reduce(0) { $0 + $1.triangles.count }
    guard count > 0, count <= Int(UInt32.max) else { throw ScanFailure.message("有効な三角形メッシュがありません。") }
    let extent = hi-lo
    let axisIndex = axis == "X" ? 0 : axis == "Y" ? 1 : 2
    var scale: Float = 1
    if let dimension = dimension {
        guard dimension.isFinite, dimension > 0, extent[axisIndex] > 0 else {
            throw ScanFailure.message("指定軸に有効な寸法がありません。")
        }
        scale = Float(dimension / 1000 / Double(extent[axisIndex]))
        guard scale.isFinite, scale > 0 else { throw ScanFailure.message("寸法が範囲外です。") }
    }
    guard (scale * 1000).isFinite,
          parts.allSatisfy({ part in part.vertices.allSatisfy { p in
              let v = p * (scale * 1000)
              return v.x.isFinite && v.y.isFinite && v.z.isFinite
          }}) else { throw ScanFailure.message("変換後の座標が範囲外です。") }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    if obj {
        let url = dir.appendingPathComponent("model.obj")
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw ScanFailure.message("OBJを作成できません。") }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        try output.write(contentsOf: Data("# Scan Studio geometry-only OBJ; metres; original scene axes\n".utf8))
        var offset = 1
        var buffer = ""
        func emit(_ line: String) throws {
            buffer += line
            if buffer.utf8.count >= 65536 {
                try output.write(contentsOf: Data(buffer.utf8)); buffer = ""
            }
        }
        for part in parts {
            for v in part.vertices {
                let p = v * scale
                try emit("v \(p.x) \(p.y) \(p.z)\n")
            }
            for t in part.triangles {
                try emit("f \(Int(t.x)+offset) \(Int(t.y)+offset) \(Int(t.z)+offset)\n")
            }
            offset += part.vertices.count
        }
        if !buffer.isEmpty { try output.write(contentsOf: Data(buffer.utf8)) }
    }
    if stl {
        let url = dir.appendingPathComponent("model.stl")
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw ScanFailure.message("STLを作成できません。") }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        var buffer = Data(repeating: 0, count: 80)
        func append32(_ value: UInt32) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { buffer.append(contentsOf: $0) }
        }
        append32(UInt32(count))
        for part in parts {
            for t in part.triangles {
                let a = part.vertices[Int(t.x)], b = part.vertices[Int(t.y)], c = part.vertices[Int(t.z)]
                let normal = simd_normalize(simd_cross(b-a,c-a))
                let k = scale * 1000
                for p in [normal, a*k, b*k, c*k] {
                    for value in [p.x,p.y,p.z] { append32(value.bitPattern) }
                }
                buffer.append(0); buffer.append(0)
                if buffer.count >= 65536 {
                    try output.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true)
                }
            }
        }
        if !buffer.isEmpty { try output.write(contentsOf: buffer) }
    }
    let mm = extent * (scale * 1000)
    let report = "三角形数: \(count)\n頂点数: \(parts.reduce(0) { $0 + $1.vertices.count })\n寸法 (mm): X \(mm.x), Y \(mm.y), Z \(mm.z)\nOBJ: m / STL: mm（元の座標軸）\n形状のみ。穴・自己交差・壁厚は未検証。テクスチャは元のUSDZに保持。\n"
    try report.write(to: dir.appendingPathComponent("mesh-report.txt"), atomically: true, encoding: .utf8)
    return "保存先: \(dir.path)\n" + report
}
