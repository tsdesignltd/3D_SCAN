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
    let views: [URL]
    let depth: Float
    let cleanFolder: Bool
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
    @Published var hull = true
    @Published var depth = 0.42
    @Published var files: [URL] = []
    @Published var viewCount = 1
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
    var canStart: Bool { (hull || supported) && !busy && !exporting && source != nil }
    var canSave: Bool { result != nil && !busy && !exporting && (wantUSDZ || wantOBJ || wantSTL) }
    func log(_ text: String) { messages.append(text) }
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
        try? FileManager.default.removeItem(at: previous.folder)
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
        files = []; viewCount = 1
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
            files = images; hull = images.count < 10
        } else if InputKind.isPhoto(url) {
            count = 1; thumbnail = NSImage(contentsOf: url); files = [url]; hull = true; stage = "1 枚の写真"
        } else { hull = false; stage = "動画を選択済み" }
    }
    func chooseSource() {
        let panel = NSOpenPanel()
        panel.title = "写真・フォルダ・動画を選択"
        panel.canChooseFiles = true; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image, .movie, .folder]
        if panel.runModal() == .OK, let url = panel.url { selectSource(url) }
    }
    func start() {
        guard canStart, let source else { return }
        if hull && files.isEmpty { issue = "写真または写真フォルダを選択してください。"; return }
        if !hull && !files.isEmpty && files.count < 10 {
            issue = "少ない写真には「輪郭から立体化」を選んでください。"; return
        }
        guard discardPreviousResult() else { return }
        let settings = ScanSettings(source: source, quality: quality, masking: masking, sensitivity: sensitivity, framesPerSecond: fps, views: hull ? Array(files.prefix(viewCount)) : [], depth: Float(depth), cleanFolder: cleanFolder && InputKind.isFolder(source))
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
            defer { if result?.folder != job { try? FileManager.default.removeItem(at: job) } }
            if !settings.views.isEmpty {
                stage = "Macで輪郭を抽出中"
                progress = 0.1
                log("輪郭からの概算形状です。実寸と凹部は再現されません。")
                let worker = Task.detached(priority: .userInitiated) {
                    let outlines = try settings.views.map { url -> Outline in
                        try Task.checkCancellation()
                        return try Outline.load(url)
                    }
                    let size: Int
                    switch settings.quality {
                    case .preview: size = 64
                    case .medium: size = 112
                    case .full: size = 152
                    case .raw: size = 192
                    }
                    let mesh = try LocalHull.build(outlines, depth: settings.depth, resolution: size)
                    try Task.checkCancellation()
                    let file = job.appendingPathComponent("model.usdz")
                    try mesh.write(file)
                    return file
                }
                preparation = worker
                let file = try await worker.value
                if cancelling { throw CancellationError() }
                result = ScanResult(folder:job,usdz:file)
                progress = 1; stage = "輪郭モデル完成（概算・未保存）"
                return
            }
            let prep: Task<URL, Error>
            if settings.cleanFolder {
                let frames = job.appendingPathComponent("frames", isDirectory: true)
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
            guard number >= 10 else { throw ScanFailure.message("写真が不足しています。輪郭から立体化を選んでください。") }
            count = number
            log("入力写真: \(number) 枚")
            stage = "3D形状を復元中"
            var configuration = PhotogrammetrySession.Configuration()
            configuration.sampleOrdering = InputKind.isFolder(settings.source) ? .unordered : .sequential
            configuration.featureSensitivity = settings.sensitivity ? .high : .normal
            configuration.isObjectMaskingEnabled = settings.masking
            let engine = try PhotogrammetrySession(input: images, configuration: configuration)
            session = engine
            let output = job.appendingPathComponent("model.usdz")
            try engine.process(requests: [.modelFile(url: output, detail: settings.quality.detail, geometry: nil)])
            for try await event in engine.outputs {
                switch event {
                case .requestProgress(_, let fraction):
                    if !cancelling { let f = min(1, max(0, fraction)); progress = f; stage = "3D形状を復元中" }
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
            stage = "中止しました"; log("処理を中止しました。")
        } catch {
            if cancelling { stage = "中止しました"; log("処理を中止しました。") }
            else { stage = "エラー"; issue = error.localizedDescription; log(error.localizedDescription) }
        }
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
                        section("生成方法（Mac内）") {
                            Picker("方法", selection: $model.hull) {
                                Text("輪郭から立体化").tag(true)
                                Text("Object Capture").tag(false)
                            }.labelsHidden().disabled(model.files.isEmpty)
                            if model.hull {
                                if model.files.count > 1 {
                                    Picker("使用枚数", selection: $model.viewCount) {
                                        ForEach(1...min(3,model.files.count), id: \.self) { Text("\($0)枚").tag($0) }
                                    }
                                }
                                Text("横からの写真を使います。複数枚は横・正面・真上の順にファイル名を付けてください。").font(.caption)
                                ForEach(Array(model.files.prefix(model.viewCount).enumerated()), id: \.offset) { item in
                                    Text(["横","正面","真上"][item.offset] + "　" + item.element.lastPathComponent).lineLimit(1).font(.caption)
                                }
                                if model.viewCount == 1 {
                                    Text("奥行き：横幅の \(Int((model.depth*100).rounded()))%")
                                    Slider(value: $model.depth, in: 0.05...1.5, step: 0.01)
                                }
                                Text("外形のみの概算です。凹みや見えない細部は復元できません。").font(.caption).foregroundStyle(.secondary)
                            } else if !model.files.isEmpty {
                                Toggle("復元前に背景を削除", isOn: $model.cleanFolder)
                            }
                        }
                        section("復元設定") {
                            Picker("品質", selection: $model.quality) {
                                ForEach(Quality.allCases) { Text($0.rawValue).tag($0) }
                            }
                            if !model.hull {
                            Toggle("復元時に背景を自動分離", isOn: $model.masking)
                            Toggle("特徴点を高感度で検出", isOn: $model.sensitivity)
                            Text("最初は標準品質・背景分離ONがおすすめ。空間を撮影した場合は背景分離をOFFに。").font(.caption).foregroundStyle(.secondary)
                        }
                        }
                        if !model.supported && !model.hull {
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
                            Button { model.start() } label: { Label(model.hull ? "輪郭から3Dメッシュを生成" : "3Dメッシュを生成", systemImage: "cube").frame(maxWidth: .infinity) }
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
                        Text("生成後に「保存…」で保存先を指定。輪郭モデルは形状のみ。USDZは実寸補正なし。OBJ（m）・STL（mm）は形状のみ。")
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
