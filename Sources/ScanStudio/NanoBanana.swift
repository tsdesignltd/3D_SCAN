import Foundation
import Security
import ImageIO
import UniformTypeIdentifiers

enum GeminiKeychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "jp.tsdesign.scanstudio.local.gemini",
        kSecAttrAccount as String: "api-key"
    ]
    static func read() throws -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data, let key = String(data: data, encoding: .utf8) else {
            throw ScanFailure.message("キーチェーンからAPIキーを取得できませんでした。")
        }
        return key
    }
    static func save(_ key: String) throws {
        let values = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var q = query
            q[kSecValueData as String] = Data(key.utf8)
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ScanFailure.message("キーチェーンにAPIキーを保存できませんでした。") }
    }
    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ScanFailure.message("キーチェーンからAPIキーを削除できませんでした。")
        }
    }
}

struct AIPlan: Sendable {
    let photos: [URL]
    let count: Int
    let apiKey: String
    let instructions: String
}

struct NanoBananaClient {
    static let model = "gemini-nano-banana-3"
    static let outputPriceUSD = 0.0336
    static let maxReferences = 4
    static let counts = [6, 12, 18, 24]
    static func minimumImages(supplemented: Bool) -> Int {
        supplemented ? 6 : 10
    }
    let apiKey: String

    var instructions: String = ""

    static func angles(count: Int) -> [(azimuth: Int, elevation: Int)] {
        guard count >= 3 else { return [] }
        let upper = count / 3
        let level = count - upper
        var result: [(azimuth: Int, elevation: Int)] = []
        let offset = 360 / (2 * level)
        for i in 0..<level {
            let azimuth = 360 * i / level + offset
            result.append((azimuth: azimuth, elevation: 0))
        }
        for i in 0..<upper {
            let azimuth = 360 * i / upper
            result.append((azimuth: azimuth, elevation: 35))
        }
        return result
    }
    static func prompt(azimuth: Int, elevation: Int, instructions: String = "") -> String {
        let base = """
        Create exactly ONE photorealistic reference photograph of the identical physical object in the supplied images, for approximate 3D photogrammetry. The first reference defines the starting camera direction (0 degrees). Move the camera clockwise around the stationary object to azimuth \(azimuth) degrees relative to that first reference, elevation \(elevation) degrees above the horizontal plane. The other reference photos show the same object from other directions; reconcile them. Preserve the exact geometry, proportions, details, materials, colors, markings and component positions wherever visible. Infer unseen surfaces conservatively without redesigning. Use an ordinary approximately 50 mm perspective camera, with the entire object centered, same scale, uniform mid-gray seamless background, no ground plane, no scenery, no cast shadow, soft even lighting, no cropped parts. No collage, text labels, diagrams, overlays, changes to the object, added parts, or multiple copies. Output a single image only.
        """
        let notes = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !notes.isEmpty else { return base }
        return base + """

        Apply these user instructions consistently to the subject in every view. Keep the requested camera angle, framing, single-image format and neutral background. Do not render these instructions as text.
        \(notes)
        """
    }
    func request(references: [Data], azimuth: Int, elevation: Int) throws -> URLRequest {
        let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(Self.model):generateContent")!
        var parts: [[String: Any]] = references.map { ["inlineData": ["mimeType": "image/jpeg", "data": $0.base64EncodedString()]] }
        parts.append(["text": Self.prompt(azimuth: azimuth, elevation: elevation, instructions: instructions)])
        let body: [String: Any] = [
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": [
                "responseModalities": ["IMAGE"],
                "candidateCount": 1,
                "imageConfig": ["aspectRatio": "1:1", "imageSize": "1K"],
                "thinkingConfig": ["thinkingLevel": "MINIMAL"]
            ]
        ]
        var req = URLRequest(url: url, timeoutInterval: 180)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    struct Response: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable {
                struct Part: Decodable {
                    struct Inline: Decodable { let mimeType: String; let data: String }
                    let inlineData: Inline?
                    let thought: Bool?
                }
                let parts: [Part]?
            }
            let content: Content?
        }
        let candidates: [Candidate]?
    }
    static func image(from data: Data) throws -> Data {
        let response = try JSONDecoder().decode(Response.self, from: data)
        for candidate in response.candidates ?? [] {
            for part in candidate.content?.parts ?? [] where part.thought != true {
                if let inline = part.inlineData, inline.mimeType.hasPrefix("image/"),
                   let bytes = Data(base64Encoded: inline.data), !bytes.isEmpty { return bytes }
            }
        }
        throw ScanFailure.message("Nano Banana 3から画像が返りませんでした。生成が拒否された可能性があります。")
    }
    func generate(references: [Data], azimuth: Int, elevation: Int, session: URLSession) async throws -> Data {
        let (data, response) = try await session.data(for: request(references: references, azimuth: azimuth, elevation: elevation))
        guard let http = response as? HTTPURLResponse else { throw ScanFailure.message("Googleから応答がありません。") }
        guard (200..<300).contains(http.statusCode) else {
            let reason: String
            switch http.statusCode {
            case 400: reason = "リクエストまたはAPIキーが無効です。"
            case 401, 403: reason = "APIキー、Googleの権限または課金設定を確認してください。"
            case 404: reason = "Nano Banana 3がこのAPIプロジェクトで利用できるか確認してください。"
            case 429: reason = "利用上限・レート制限・課金設定を確認してください。"
            default: reason = "Google APIへの接続に失敗しました。"
            }
            throw ScanFailure.message("Nano Banana 3 (HTTP \(http.statusCode)): \(reason)")
        }
        return try Self.image(from: data)
    }
}

func encodeJPEG(_ cg: CGImage) throws -> Data {
    let bytes = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw ScanFailure.message("JPEGに変換できませんでした。")
    }
    CGImageDestinationAddImage(destination, cg, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw ScanFailure.message("JPEGの書き込みに失敗しました。") }
    return bytes as Data
}

func prepareAI(plan: AIPlan, folder: URL, onProgress: @Sendable (Int, Int) async -> Void) async throws -> URL {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var references: [Data] = []
    for (i, photo) in plan.photos.enumerated() {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithURL(photo as CFURL, nil) else {
            throw ScanFailure.message("参照画像を読み込めません: \(photo.lastPathComponent)")
        }
        let clean = try Background.remove(source, name: photo.lastPathComponent)
        let target = folder.appendingPathComponent(String(format: "real_%02d.jpg", i + 1))
        try encodeJPEG(clean).write(to: target, options: .atomic)
        if i < NanoBananaClient.maxReferences {
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1024]
            guard let processed = CGImageSourceCreateWithURL(target as CFURL, nil),
                  let small = CGImageSourceCreateThumbnailAtIndex(processed, 0, opts as CFDictionary) else {
                throw ScanFailure.message("送信用の画像を縮小できませんでした。")
            }
            references.append(try encodeJPEG(small))
        }
    }
    let client = NanoBananaClient(apiKey: plan.apiKey, instructions: plan.instructions)
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForResource = 240
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    var skipped = 0
    await onProgress(0, plan.count)
    for (i, angle) in NanoBananaClient.angles(count: plan.count).enumerated() {
        try Task.checkCancellation()
        let data = try await client.generate(references: references, azimuth: angle.azimuth, elevation: angle.elevation, session: session)
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw ScanFailure.message("補完画像のデータが無効です。")
        }
        let file = folder.appendingPathComponent(String(format: "ai_%02d_az%03d_el%02d.jpg", i + 1, angle.azimuth, angle.elevation))
        do {
            let clean = try Background.remove(source, name: file.lastPathComponent, limit: 1024)
            try encodeJPEG(clean).write(to: file, options: .atomic)
        } catch {
            let rejected = folder.deletingLastPathComponent().appendingPathComponent("unmasked", isDirectory: true)
            try FileManager.default.createDirectory(at: rejected, withIntermediateDirectories: true)
            let ext = (CGImageSourceGetType(source) as String?) == "public.png" ? "png" : "jpg"
            try data.write(to: rejected.appendingPathComponent(file.deletingPathExtension().lastPathComponent + "." + ext), options: .atomic)
            skipped += 1
        }
        await onProgress(i + 1, plan.count)
    }
    if skipped > 0 && plan.count + plan.photos.count - skipped < NanoBananaClient.minimumImages(supplemented: true) {
        throw ScanFailure.message("背景削除後の画像が6枚未満です。除外画像は補完画像の隣の unmasked フォルダにあります。")
    }
    return folder
}
