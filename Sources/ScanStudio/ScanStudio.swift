import SwiftUI
import AppKit
import RealityKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import SceneKit

@main
@MainActor
struct ScanStudioApp: App {
    var body: some SwiftUI.Scene {
        WindowGroup("Scan Studio") { ContentView().frame(minWidth: 900, minHeight: 650) }
            .defaultSize(width: 1120, height: 760)
    }
}

enum Quality: String, CaseIterable, Identifiable {
    case preview = "プレビュー", medium = "標準", full = "高精細", raw = "最高精細"
    var id: String { rawValue }
    var detail: PhotogrammetrySession.Request.Detail {
        switch self {
        case .preview: return .preview
        case .medium: return .medium
        case .full: return .full
        case .raw: return .raw
        }
    }
}
enum ScanFailure: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let s) = self { return s }; return nil }
}
struct ScanResult {
    let folder: URL
    let usdz: URL
}
struct ScanSettings {
    let source: URL
    let quality: Quality
    let masking: Bool
    let sensitivity: Bool
    let framesPerSecond: Double
    let minimumImages: Int
    let cleanFolder: Bool
    let aiPlan: AIPlan?
}
enum InputKind {
    static let photoExtensions: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff"]
    static func images(in folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
            .filter { photoExtensions.contains($0.pathExtension.lowercased()) && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
    static func isPhoto(_ url: URL) -> Bool { photoExtensions.contains(url.pathExtension.lowercased()) }
    static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }
}
@MainActor
final class ScanModel: ObservableObject {
    @Published var source: URL?
    @Published private(set) var lastSavedFolder: URL?
    @Published var cleanFolder = false
    @Published var useAI = false
    @Published var aiCount = 12
    @Published var aiInstructions = ""
    @Published var supplementedFolder: URL?
    @Published var hasAPIKey = (try? GeminiKeychain.read()) != nil
    @Published var quality: Quality = .medium
    @Published var masking = true
    @Published var sensitivity = false
    @Published var fps = 2.0
    @Published var progress = 0.0
    @Published var stage = "入力ファイルを選択"
    @Published var messages: [String] = []
    @Published var busy = false
    @Published var exporting = false
    @Published var cancelling = false
    @Published var result: ScanResult?
    @Published var issue: String?
    @Published var count: Int?
    @Published var thumbnail: NSImage?
    @Published var targetMM = ""
    @Published var exportAxis = "Z"
    @Published var wantUSDZ = true
    @Published var wantOBJ = true
    @Published var wantSTL = true
    private var session: PhotogrammetrySession?
    private var task: Task<Void, Never>?
    private var preparation: Task<URL, Error>?
    var supported: Bool { PhotogrammetrySession.isSupported }
    var canStart: Bool { supported && !busy && !exporting && source != nil }
    var canSave: Bool { result != nil && !busy && !exporting && (wantUSDZ || wantOBJ || wantSTL) }
    func log(_ text: String) { messages.append(text) }
    func configureAPIKey() {
        let alert = NSAlert()
        alert.messageText = "Google Gemini APIキー"
        alert.informativeText = "Google AI Studioで取得したキーを入力してください。Macのキーチェーンに保存されます。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "APIキー"
        alert.accessoryView = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "キャンセル")
        alert.addButton(withTitle: "キーを削除")
        let choice = alert.runModal()
        do {
            if choice == .alertFirstButtonReturn {
                let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { return }
                try GeminiKeychain.save(key)
                hasAPIKey = true
            } else if choice == .alertThirdButtonReturn {
                try GeminiKeychain.remove(); hasAPIKey = false
            }
        } catch { issue = error.localizedDescription }
    }

    // Do not silently discard an unsaved generated model when the input changes.
    private func discardPreviousResult() -> Bool {
        guard let previous = result else { return true }
        if lastSavedFolder == nil {
            let alert = NSAlert()
            alert.messageText = "まだ保存されていない3Dメッシュがあります"
            alert.informativeText = "新しい生成結果に切り替えると、現在のプレビューは破棄されます。"
            alert.addButton(withTitle: "キャンセル")
            alert.addButton(withTitle: "破棄して続ける")
            guard alert.runModal() == .alertSecondButtonReturn else { return false }
        }
        result = nil
        lastSavedFolder = nil
        if supplementedFolder?.deletingLastPathComponent() != previous.folder { try? FileManager.default.removeItem(at: previous.folder) }
        return true
    }
    func selectSource(_ url: URL) {
        guard !busy && !exporting else { return }
        let folder = InputKind.isFolder(url)
        guard folder || InputKind.isPhoto(url) || ["mov", "mp4", "m4v"].contains(url.pathExtension.lowercased()) else {
            issue = "写真、写真フォルダ、または MOV / MP4 動画を選択してください。"; return
        }
        guard discardPreviousResult() else { return }
        cleanFolder = false
        if source != url { aiInstructions = "" }
        source = url
        lastSavedFolder = nil
        progress = 0
        count = nil
        thumbnail = nil
        if folder {
            let images = (try? InputKind.images(in: url)) ?? []
            count = images.count
            if let first = images.first { thumbnail = NSImage(contentsOf: first) }
            stage = "\(images.count) 枚の写真"
            useAI = !images.isEmpty && images.count < 10
        } else if InputKind.isPhoto(url) {
            count = 1; thumbnail = NSImage(contentsOf: url); useAI = true; stage = "1 枚の写真"
        } else { useAI = false; stage = "動画を選択済み" }
    }
    func chooseSource() {
        let panel = NSOpenPanel()
        panel.title = "写真・写真・フォルダ・動画を選択"
        panel.canChooseFiles = true; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image, .movie, .folder]
        if panel.runModal() == .OK, let url = panel.url { selectSource(url) }
    }
    func start() {
        guard canStart, let source else { return }
        let minimum = NanoBananaClient.minimumImages(supplemented: useAI || source == supplementedFolder)
        var aiPlan: AIPlan?
        if useAI {
            let photos = InputKind.isFolder(source) ? ((try? InputKind.images(in: source)) ?? []) : (InputKind.isPhoto(source) ? [source] : [])
            guard !photos.isEmpty else { issue = "AI画像補完には写真を選択してください。"; return }
            let key: String
            do {
                guard let stored = try GeminiKeychain.read(), !stored.isEmpty else { configureAPIKey(); return }
                key = stored
            } catch { issue = error.localizedDescription; return }
            let selected = Array(photos.prefix(NanoBananaClient.maxReferences))
            let estimate = Double(aiCount) * NanoBananaClient.outputPriceUSD
            let alert = NSAlert()
            alert.messageText = "Nano Banana 3で画像を補完しますか？"
            alert.informativeText = "Macで背景を削除後、Googleに参照写真 \(selected.count) 枚（最大4枚・ファイル名順）を送信し、補完画像 \(aiCount) 枚を生成します。画像出力だけの概算は $\(String(format: "%.2f", estimate)) です。入力・推論料金等が別途かかり、実際の料金はGoogle側の請求によります。中止しても送信済みの処理は課金される場合があります。写真のない角度はAIによる推定であり、形状や寸法の正確性は保証されません。"
            alert.addButton(withTitle: "キャンセル")
            if photos.count + aiCount < 10 {
                alert.informativeText += "\n\n元写真と合わせて計\(photos.count + aiCount)枚です。少ない枚数では復元に失敗する場合があります。復元に失敗しても画像生成には料金がかかります。"
            }
            let notes = aiInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
            if !notes.isEmpty {
                alert.informativeText += "\n\n各画像の生成時にGoogleに送信する追加指示：\n" + String(notes.prefix(160)) + (notes.count > 160 ? "…" : "")
            }
            alert.addButton(withTitle: "同意して生成")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            aiPlan = AIPlan(photos: photos, count: aiCount, apiKey: key, instructions: notes)
        } else if InputKind.isFolder(source) {
            let photos = (try? InputKind.images(in: source)) ?? []
            count = photos.count
            guard photos.count >= minimum else {
                issue = "写真が不足しています（\(photos.count)枚）。AI画像補完を選択するか、\(minimum)枚以上の写真を用意してください。"
                return
            }
        } else if InputKind.isPhoto(source) {
            issue = "写真1枚の場合はAI画像補完を選択してください。"; return
        }
        guard discardPreviousResult() else { return }
        let settings = ScanSettings(source: source, quality: quality, masking: masking, sensitivity: sensitivity, framesPerSecond: fps, minimumImages: minimum, cleanFolder: !useAI && cleanFolder && InputKind.isFolder(source), aiPlan: aiPlan)
        lastSavedFolder = nil
        busy = true; cancelling = false; progress = 0; issue = nil; result = nil; messages = []
        stage = "入力を確認中"
        task = Task { await reconstruct(settings) }
    }
    func cancel() {
        guard busy else { return }
        cancelling = true
        stage = "中止しています…"
        preparation?.cancel()
        session?.cancel()
    }
    private func reconstruct(_ settings: ScanSettings) async {
        defer { busy = false; cancelling = false; session = nil; task = nil; preparation = nil }
        do {
            let job = FileManager.default.temporaryDirectory.appendingPathComponent("ScanStudio-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: job, withIntermediateDirectories: false)
            // A completed preview owns the temporary directory. Failed/cancelled jobs are removed.
            defer { if result?.folder != job && supplementedFolder?.deletingLastPathComponent() != job { try? FileManager.default.removeItem(at: job) } }
            log("アプリの一時領域で復元を開始しました。")
            let prep: Task<URL, Error>
            if let plan = settings.aiPlan {
                let frames = job.appendingPathComponent("frames", isDirectory: true)
                supplementedFolder = frames
                stage = "送信前にMacで背景を削除中"
                log("Google APIで参照写真 \(min(plan.photos.count, NanoBananaClient.maxReferences)) 枚から \(plan.count) 枚の補完画像を生成します。")
                let report: @Sendable (Int, Int) async -> Void = { [weak self] done, total in
                    await self?.updateAIProgress(done: done, total: total)
                }
                prep = Task.detached(priority: .userInitiated) {
                    try await prepareAI(plan: plan, folder: frames, onProgress: report)
                }
            } else if settings.cleanFolder {
                let frames = job.appendingPathComponent("frames", isDirectory: true)
                supplementedFolder = frames
                stage = "Macで背景を削除中（API不使用）"
                prep = Task.detached(priority: .userInitiated) {
                    try Background.localFolder(InputKind.images(in: settings.source), output: frames)
                }
            } else {
                prep = Task.detached(priority: .userInitiated) { try await prepare(settings: settings, job: job) }
            }
            preparation = prep
            let images = try await prep.value
            preparation = nil
            if cancelling { throw CancellationError() }
            let number = try InputKind.images(in: images).count
            guard number >= settings.minimumImages else { throw ScanFailure.message("写真が不足しています。最低\(settings.minimumImages)枚、推奨60枚以上で撮影してください。") }
            if let plan = settings.aiPlan {
                let omitted = plan.photos.count + plan.count - number
                if omitted > 0 { log("背景削除に失敗した生成画像 " + String(omitted) + " 枚を除外。補完画像の隣の unmasked フォルダに保持しました。") }
            }
            count = number
            log("入力写真: \(number) 枚")
            stage = "3D形状を復元中"
            var configuration = PhotogrammetrySession.Configuration()
            configuration.sampleOrdering = settings.aiPlan != nil || InputKind.isFolder(settings.source) ? .unordered : .sequential
            configuration.featureSensitivity = settings.sensitivity ? .high : .normal
            configuration.isObjectMaskingEnabled = settings.masking
            let engine = try PhotogrammetrySession(input: images, configuration: configuration)
            session = engine
            let output = job.appendingPathComponent("model.usdz")
            try engine.process(requests: [.modelFile(url: output, detail: settings.quality.detail, geometry: nil)])
            for try await event in engine.outputs {
                switch event {
                case .requestProgress(_, let fraction):
                    if !cancelling { let f = min(1, max(0, fraction)); progress = settings.aiPlan == nil ? f : 0.5 + 0.5 * f; stage = "3D形状を復元中" }
                case .inputComplete: log("画像の読み込み完了")
                case .invalidSample(let id, let reason): log("無効な画像 \(id): \(reason)")
                case .skippedSample(let id): log("使用できなかった画像: \(id)")
                case .automaticDownsampling: log("メモリ制約により画像が縮小されました。")
                case .requestError(_, let error): throw error
                case .processingCancelled: throw CancellationError()
                case .processingComplete:
                    if cancelling { throw CancellationError() }
                    guard FileManager.default.fileExists(atPath: output.path) else {
                        throw ScanFailure.message("USDZファイルが生成されませんでした。")
                    }
                    result = ScanResult(folder: job, usdz: output)
                    progress = 1; stage = "メッシュ生成完了 — 未保存"; log("プレビューが完成しました。「保存」で出力先を選択できます。")
                    return
                default: break
                }
            }
            throw ScanFailure.message("復元処理が完了する前に終了しました。")
        } catch is CancellationError {
            stage = "中止しました"; log("処理を中止しました。AI補完済み画像がある場合は一時領域に保持されています。")
        } catch {
            if cancelling { stage = "中止しました"; log("処理を中止しました。") }
            else { stage = "エラー"; issue = error.localizedDescription; log(error.localizedDescription) }
        }
    }
    private func updateAIProgress(done: Int, total: Int) {
        if !cancelling {
            progress = 0.5 * Double(done) / Double(total)
            stage = "AI画像補完中：\(done) / \(total) 枚"
            if done > 0 { log("AI補完画像 \(done)/\(total) 枚") }
        }
    }
    func reuseAIImages() {
        guard let folder = supplementedFolder, !busy && !exporting else { return }
        guard ((try? InputKind.images(in: folder).count) ?? 0) >= NanoBananaClient.minimumImages(supplemented: true) else {
            issue = "復元に使える画像が6枚以上必要です。補完済み画像はFinderで確認できます。"; return
        }
        selectSource(folder)
        if source == folder { useAI = false }
    }
    func save() {
        guard canSave, let result else { return }
        let trimmed = targetMM.trimmingCharacters(in: .whitespacesAndNewlines)
        let dimension = Double(trimmed.replacingOccurrences(of: ",", with: "."))
        if (wantOBJ || wantSTL) && !trimmed.isEmpty &&
            (dimension == nil || !(dimension!.isFinite) || dimension! <= 0) {
            issue = "実寸は正の数値（mm）で入力してください。"; return
        }
        let panel = NSOpenPanel()
        panel.title = "3Dメッシュの保存先を選択"
        panel.prompt = "保存"
        panel.message = "選択したフォルダに新規Scanフォルダを作成します。"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = lastSavedFolder?.deletingLastPathComponent()
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        let usdz = wantUSDZ, obj = wantOBJ, stl = wantSTL, axis = exportAxis
        exporting = true; issue = nil; stage = "メッシュを保存中"
        Task {
            defer { exporting = false }
            do {
                let saved = try await Task.detached(priority: .userInitiated) {
                    try saveScan(result: result, destination: destination, usdz: usdz, obj: obj, stl: stl, axis: axis, dimension: dimension)
                }.value
                lastSavedFolder = saved
                log("保存先: " + saved.path)
                if let report = try? String(contentsOf: saved.appendingPathComponent("mesh-report.txt"), encoding: .utf8) { log(report) }
                stage = "保存完了"
            } catch { stage = "保存エラー — プレビューは保持されています"; issue = error.localizedDescription; log(error.localizedDescription) }
        }
    }

}
private func prepare(settings: ScanSettings, job: URL) async throws -> URL {
    if InputKind.isFolder(settings.source) { return settings.source }
    let folder = job.appendingPathComponent("frames", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let asset = AVURLAsset(url: settings.source)
    let duration = try await asset.load(.duration).seconds
    guard duration.isFinite, duration > 0 else { throw ScanFailure.message("動画の長さを取得できませんでした。") }
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let step = max(1.0 / settings.framesPerSecond, duration / 300.0)
    let count = min(300, Int(ceil(duration / step)))
    var written = 0
    for index in 0..<count {
        try Task.checkCancellation()
        let time = CMTime(seconds: min(Double(index) * step, max(0, duration - 0.01)), preferredTimescale: 600)
        guard let frame = try? await generator.image(at: time) else { continue }
        let cg = frame.image
        let path = folder.appendingPathComponent(String(format: "frame_%05d.jpg", index))
        guard let dest = CGImageDestinationCreateWithURL(path as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { continue }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        if CGImageDestinationFinalize(dest) { written += 1 }
    }
    guard written >= 10 else { throw ScanFailure.message("動画から十分な画像を取り出せませんでした。長めの動画を使用してください。") }
    return folder
}
@MainActor
struct ContentView: View {
    @StateObject private var model = ScanModel()
    @State private var dropTarget = false
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "cube.transparent").font(.system(size: 27, weight: .medium)).foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SCAN STUDIO").font(.system(size: 19, weight: .semibold, design: .monospaced)).tracking(1.5)
                    Text("写真から3Dメッシュへ").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Label(model.supported ? "Object Capture 対応" : "Object Capture 非対応", systemImage: model.supported ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(model.supported ? Color.green : Color.orange)
            }.padding(20)
            Divider()
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        section("入力") {
                            Button { model.chooseSource() } label: {
                                VStack(spacing: 10) {
                                    Image(systemName: "arrow.down.doc").font(.system(size: 28)).foregroundStyle(.teal)
                                    Text(model.source?.lastPathComponent ?? "写真・フォルダ・動画を選択")
                                        .font(.callout.weight(.medium)).lineLimit(2)
                                    Text(model.count.map { "\($0) 枚の写真" } ?? "写真 / フォルダ / MOV / MP4").font(.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, minHeight: 108)
                                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
                                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(dropTarget ? Color.teal : Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
                            }.buttonStyle(.plain)
                            .dropDestination(for: URL.self) { urls, _ in
                                guard let url = urls.first, urls.count == 1 else { return false }
                                model.selectSource(url); return true
                            } isTargeted: { dropTarget = $0 }
                            if let source = model.source, !InputKind.isFolder(source), !InputKind.isPhoto(source) {
                                HStack {
                                    Text("動画抽出")
                                    Spacer()
                                    Text("\(model.fps, specifier: "%.1f") 枚/秒").foregroundStyle(.secondary)
                                }.font(.caption)
                                Slider(value: $model.fps, in: 0.5...5, step: 0.5)
                                Text("最大300枚。撮影の速さに合わせて調整。").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        section("画像補完") {
                            Toggle("AI画像補完（Nano Banana 3）", isOn: $model.useAI)
                            if !model.useAI, let source = model.source, InputKind.isFolder(source) {
                                Toggle("復元前に背景を削除（Mac内）", isOn: $model.cleanFolder)
                            }
                            if model.useAI {
                                Text("送信前の写真と生成画像の背景をMacで削除し、グレーに統一します。").font(.caption).foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text("追加プロンプト（任意）").font(.callout.weight(.medium))
                                        Spacer()
                                        Button("クリア") { model.aiInstructions = "" }
                                            .controlSize(.small).disabled(model.aiInstructions.isEmpty)
                                    }
                                    TextField("例：幌は開いた状態。ホイールの形とスポークの数を保つ。", text: $model.aiInstructions, axis: .vertical)
                                        .lineLimit(3...8).textFieldStyle(.roundedBorder)
                                        .accessibilityLabel("AI画像補完の追加プロンプト")
                                    Text("全角度に共通の指示を写真と一緒にGoogleへ送信します。空欄なら標準設定で生成します。")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Picker("補完枚数", selection: $model.aiCount) {
                                    ForEach(NanoBananaClient.counts, id: \.self) { Text("\($0) 枚").tag($0) }
                                }
                                Text("出力料金の目安 $\(Double(model.aiCount) * NanoBananaClient.outputPriceUSD, specifier: "%.2f") ＋入力・推論料金等")
                                    .font(.caption).foregroundStyle(.secondary)
                                Button { model.configureAPIKey() } label: {
                                    Label(model.hasAPIKey ? "APIキー設定済み（変更）" : "Google APIキーを設定", systemImage: "key")
                                }
                                Link("Google AI Studioでキーを取得", destination: URL(string: "https://aistudio.google.com/apikey")!)
                                    .font(.caption)
                                Text("写真1枚から利用可能。写真はGoogleに送信されます。未撮影部分は推定形状です。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        section("復元設定") {
                            Picker("品質", selection: $model.quality) {
                                ForEach(Quality.allCases) { Text($0.rawValue).tag($0) }
                            }
                            Toggle("復元時に背景を自動分離", isOn: $model.masking)
                            Toggle("特徴点を高感度で検出", isOn: $model.sensitivity)
                            Text("最初は標準品質・背景分離ONがおすすめ。空間を撮影した場合は背景分離をOFFに。").font(.caption).foregroundStyle(.secondary)
                        }
                        if !model.supported {
                            Text("このMacはRealityKitの形状復元に対応していません。").font(.caption).foregroundStyle(.orange)
                        }
                    }.padding(20).disabled(model.busy || model.exporting)
                }
                .frame(width: 302)
                .background(Color(nsColor: .controlBackgroundColor))
                Divider()
                VStack(alignment: .leading, spacing: 15) {
                    HStack {
                        Text("プレビュー").font(.headline)
                        Spacer()
                        if let folder = model.supplementedFolder, !model.busy {
                            Button { NSWorkspace.shared.open(folder) } label: { Label("補完画像", systemImage: "photo.on.rectangle") }
                            Button("補完画像を入力に使用") { model.reuseAIImages() }
                        }
                        if let result = model.result {
                            Button { NSWorkspace.shared.open(result.usdz) } label: { Label("モデルを開く", systemImage: "arrow.up.forward.app") }
                            if let saved = model.lastSavedFolder {
                                Button { NSWorkspace.shared.activateFileViewerSelecting([saved]) } label: { Label("保存済みファイル", systemImage: "folder") }
                            }
                        }
                    }
                    ZStack {
                        RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor))
                        if let result = model.result {
                            ModelPreview(url: result.usdz).id(result.usdz).clipShape(RoundedRectangle(cornerRadius: 12))
                        } else if let image = model.thumbnail {
                            Image(nsImage: image).resizable().scaledToFit().padding(12)
                        } else {
                            VStack(spacing: 12) {
                                Image(systemName: "view.3d").font(.system(size: 50, weight: .ultraLight)).foregroundStyle(.secondary)
                                Text("3Dモデルを生成するとここに表示します").font(.callout).foregroundStyle(.secondary)
                            }.padding()
                        }
                    }.frame(minHeight: 210, maxHeight: .infinity)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(model.stage).font(.callout.weight(.medium))
                            Spacer()
                            if model.busy { Text("\(Int(model.progress * 100))%").monospacedDigit().font(.callout) }
                        }
                        if model.exporting { ProgressView() }
                        else { ProgressView(value: model.progress).tint(.teal) }
                        HStack {
                            Button { model.start() } label: { Label(model.useAI ? "AI補完して3Dメッシュを生成" : "3Dメッシュを生成", systemImage: "cube").frame(maxWidth: .infinity) }
                                .buttonStyle(.borderedProminent).tint(.teal).controlSize(.large).disabled(!model.canStart)
                            if model.busy {
                                Button("中止") { model.cancel() }.disabled(model.cancelling).controlSize(.large)
                            }
                        }
                    }
                    Divider()
                    section("保存形式") {
                        HStack {
                            Toggle("USDZ", isOn: $model.wantUSDZ).toggleStyle(.checkbox)
                            Toggle("OBJ", isOn: $model.wantOBJ).toggleStyle(.checkbox)
                            Toggle("STL", isOn: $model.wantSTL).toggleStyle(.checkbox)
                            Spacer()

                        }
                        HStack {
                            Text("実寸補正（任意）").font(.caption)
                            Picker("軸", selection: $model.exportAxis) {
                                ForEach(["X", "Y", "Z"], id: \.self) { Text($0).tag($0) }
                            }.labelsHidden().frame(width: 64)
                            TextField("寸法", text: $model.targetMM).frame(width: 92).disabled(!model.wantOBJ && !model.wantSTL)
                            Text("mm").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button { model.save() } label: { Label("保存…", systemImage: "square.and.arrow.down") }
                                .buttonStyle(.borderedProminent).tint(.teal)
                                .disabled(!model.canSave)
                        }
                        Text("生成後に「保存…」で保存先を指定。USDZはテクスチャ付き・実寸補正なし。OBJ（m）・STL（mm）は形状のみ。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.disabled(model.busy || model.exporting)
                    DisclosureGroup("処理ログ") {
                        ScrollView {
                            Text(model.messages.isEmpty ? "まだ処理は実行されていません。" : model.messages.joined(separator: "\n"))
                                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(7)
                        }.frame(height: 90).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                    }.font(.caption)
                }.padding(20)
            }
        }
        .alert("Scan Studio", isPresented: Binding(get: { model.issue != nil }, set: { if !$0 { model.issue = nil } })) {
            Button("OK", role: .cancel) { model.issue = nil }
        } message: { Text(model.issue ?? "") }
    }
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.headline)
            content()
        }
    }
}
struct ModelPreview: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = NSColor.controlBackgroundColor
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = true
        view.antialiasingMode = .multisampling4X
        if let scene = try? SCNScene(url: url, options: nil) {
            view.scene = scene
        }
        return view
    }
    func updateNSView(_ view: SCNView, context: Context) {}
}
