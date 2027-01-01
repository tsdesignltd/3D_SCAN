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
    var body: some Scene {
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
    let base: URL
    let quality: Quality
    let masking: Bool
    let sensitivity: Bool
    let framesPerSecond: Double
}
enum InputKind {
    static let photoExtensions: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff"]
    static func images(in folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
            .filter { photoExtensions.contains($0.pathExtension.lowercased()) && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
    static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }
}
@MainActor
final class ScanModel: ObservableObject {
    @Published var source: URL?
    @Published var destination: URL?
    @Published var quality: Quality = .full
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
    @Published var blender: URL? = nil
    @Published var targetMM = ""
    @Published var exportAxis = "Z"
    @Published var wantOBJ = true
    @Published var wantSTL = true
    private var session: PhotogrammetrySession?
    private var task: Task<Void, Never>?
    private var preparation: Task<URL, Error>?
    var supported: Bool { PhotogrammetrySession.isSupported }
    var canStart: Bool { supported && !busy && !exporting && source != nil && destination != nil }
    var blenderURL: URL? {
        if let blender { return blender }
        let url = URL(fileURLWithPath: "/Applications/Blender.app/Contents/MacOS/Blender")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }
    func log(_ text: String) { messages.append(text) }
    func selectSource(_ url: URL) {
        guard !busy && !exporting else { return }
        let folder = InputKind.isFolder(url)
        guard folder || ["mov", "mp4", "m4v"].contains(url.pathExtension.lowercased()) else {
            issue = "写真が入ったフォルダ、または MOV / MP4 動画を選択してください。"; return
        }
        source = url
        result = nil
        count = nil
        thumbnail = nil
        if folder {
            let images = (try? InputKind.images(in: url)) ?? []
            count = images.count
            if let first = images.first { thumbnail = NSImage(contentsOf: first) }
            stage = "\(images.count) 枚の写真"
        } else { stage = "動画を選択済み" }
    }
    func chooseSource() {
        let panel = NSOpenPanel()
        panel.title = "写真フォルダまたは動画を選択"
        panel.canChooseFiles = true; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.movie, .folder]
        if panel.runModal() == .OK, let url = panel.url { selectSource(url) }
    }
    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.title = "保存先フォルダ"
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        if panel.runModal() == .OK { destination = panel.url }
    }
    func chooseBlender() {
        let panel = NSOpenPanel()
        panel.title = "Blender.app を選択"
        panel.canChooseFiles = true; panel.canChooseDirectories = false
        panel.allowedContentTypes = [.applicationBundle]
        if panel.runModal() == .OK, let selected = panel.url {
            let binary = selected.appendingPathComponent("Contents/MacOS/Blender")
            if FileManager.default.isExecutableFile(atPath: binary.path) { blender = binary }
            else { issue = "Blenderの実行ファイルを発見できませんでした。" }
        }
    }
    func start() {
        guard canStart, let source, let destination else { return }
        let settings = ScanSettings(source: source, base: destination, quality: quality, masking: masking, sensitivity: sensitivity, framesPerSecond: fps)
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
            let job = settings.base.appendingPathComponent("Scan-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
            try FileManager.default.createDirectory(at: job, withIntermediateDirectories: false)
            log("保存先: " + job.path)
            let prep = Task.detached(priority: .userInitiated) { try await prepare(settings: settings, job: job) }
            preparation = prep
            let images = try await prep.value
            preparation = nil
            if cancelling { throw CancellationError() }
            let number = try InputKind.images(in: images).count
            guard number >= 10 else { throw ScanFailure.message("写真が不足しています。最低10枚、推奨60枚以上で撮影してください。") }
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
                    if !cancelling { progress = min(1, max(0, fraction)); stage = "3D形状を復元中" }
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
                    progress = 1; stage = "メッシュ生成完了"; log("model.usdz を保存しました。")
                    return
                default: break
                }
            }
            throw ScanFailure.message("復元処理が完了する前に終了しました。")
        } catch is CancellationError {
            stage = "中止しました"; log("処理を中止しました。途中ファイルは保存先に残ります。")
        } catch {
            if cancelling { stage = "中止しました"; log("処理を中止しました。") }
            else { stage = "エラー"; issue = error.localizedDescription; log(error.localizedDescription) }
        }
    }
    func export() {
        guard let result, let blenderURL, !busy, !exporting, wantOBJ || wantSTL else { return }
        let trimmed = targetMM.trimmingCharacters(in: .whitespacesAndNewlines)
        let dimension = Double(trimmed.replacingOccurrences(of: ",", with: "."))
        if !trimmed.isEmpty && (dimension == nil || !(dimension!.isFinite) || dimension! <= 0) {
            issue = "実寸は正の数値（mm）で入力してください。"; return
        }
        let script = Bundle.main.resourceURL?.appendingPathComponent("export_mesh.py")
        guard let script, FileManager.default.fileExists(atPath: script.path) else {
            issue = "変換スクリプトがありません。アプリを build.sh から作成してください。"; return
        }
        let obj = wantOBJ, stl = wantSTL, axis = exportAxis
        exporting = true; issue = nil; stage = "Blenderで変換中"
        Task {
            defer { exporting = false }
            do {
                let report = try await Task.detached(priority: .userInitiated) {
                    try runExport(binary: blenderURL, script: script, result: result, obj: obj, stl: stl, axis: axis, dimension: dimension)
                }.value
                log(report); stage = "書き出し完了"
            } catch { stage = "書き出しエラー"; issue = error.localizedDescription; log(error.localizedDescription) }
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
private func runExport(binary: URL, script: URL, result: ScanResult, obj: Bool, stl: Bool, axis: String, dimension: Double?) throws -> String {
    let exportDir = result.folder.appendingPathComponent("Export-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
    try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: false)
    let logURL = exportDir.appendingPathComponent("blender.log")
    _ = FileManager.default.createFile(atPath: logURL.path, contents: nil)
    let handle = try FileHandle(forWritingTo: logURL)
    defer { try? handle.close() }
    let process = Process()
    process.executableURL = binary
    process.arguments = ["--background", "--factory-startup", "--python-exit-code", "1", "--python", script.path, "--", result.usdz.path, exportDir.path, obj ? "1":"0", stl ? "1":"0", axis, dimension.map { String($0) } ?? ""]
    process.standardOutput = handle; process.standardError = handle
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw ScanFailure.message("Blenderでの変換に失敗しました。詳細: \(logURL.path)") }
    for (enabled, name) in [(obj, "model.obj"), (stl, "model.stl")] where enabled {
        guard FileManager.default.fileExists(atPath: exportDir.appendingPathComponent(name).path) else {
            throw ScanFailure.message("変換後の \(name) が見つかりません。")
        }
    }
    let report = (try? String(contentsOf: exportDir.appendingPathComponent("mesh-report.txt"), encoding: .utf8)) ?? ""
    return "保存先: \(exportDir.path)\n" + report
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
                                    Text(model.source?.lastPathComponent ?? "写真フォルダ・動画を選択")
                                        .font(.callout.weight(.medium)).lineLimit(2)
                                    Text(model.count.map { "\($0) 枚の写真" } ?? "フォルダ / MOV / MP4").font(.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, minHeight: 108)
                                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
                                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(dropTarget ? Color.teal : Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
                            }.buttonStyle(.plain)
                            .dropDestination(for: URL.self) { urls, _ in
                                guard let url = urls.first, urls.count == 1 else { return false }
                                model.selectSource(url); return true
                            } isTargeted: { dropTarget = $0 }
                            if let source = model.source, !InputKind.isFolder(source) {
                                HStack {
                                    Text("動画抽出")
                                    Spacer()
                                    Text("\(model.fps, specifier: "%.1f") 枚/秒").foregroundStyle(.secondary)
                                }.font(.caption)
                                Slider(value: $model.fps, in: 0.5...5, step: 0.5)
                                Text("最大300枚。撮影の速さに合わせて調整。").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        section("復元設定") {
                            Picker("品質", selection: $model.quality) {
                                ForEach(Quality.allCases) { Text($0.rawValue).tag($0) }
                            }
                            Toggle("背景を自動分離", isOn: $model.masking)
                            Toggle("特徴点を高感度で検出", isOn: $model.sensitivity)
                            Text("最初は標準品質・背景分離ONがおすすめ。空間を撮影した場合は背景分離をOFFに。").font(.caption).foregroundStyle(.secondary)
                        }
                        section("保存先") {
                            Button { model.chooseDestination() } label: {
                                Label(model.destination?.lastPathComponent ?? "フォルダを選択", systemImage: "folder")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Text(model.destination?.path ?? "保存先に個別のScanフォルダを作成します。")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(3)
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
                        if let result = model.result {
                            Button { NSWorkspace.shared.open(result.usdz) } label: { Label("モデルを開く", systemImage: "arrow.up.forward.app") }
                            Button { NSWorkspace.shared.activateFileViewerSelecting([result.usdz]) } label: { Label("保存先", systemImage: "folder") }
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
                            Button { model.start() } label: { Label("3Dメッシュを生成", systemImage: "cube").frame(maxWidth: .infinity) }
                                .buttonStyle(.borderedProminent).tint(.teal).controlSize(.large).disabled(!model.canStart)
                            if model.busy {
                                Button("中止") { model.cancel() }.disabled(model.cancelling).controlSize(.large)
                            }
                        }
                    }
                    Divider()
                    section("メッシュ書き出し") {
                        HStack {
                            Toggle("OBJ", isOn: $model.wantOBJ).toggleStyle(.checkbox)
                            Toggle("STL", isOn: $model.wantSTL).toggleStyle(.checkbox)
                            Spacer()
                            if model.blenderURL == nil {
                                Button("Blenderを選択") { model.chooseBlender() }
                            } else {
                                Label("Blender検出済み", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.green)
                            }
                        }
                        HStack {
                            Text("実寸補正（任意）").font(.caption)
                            Picker("軸", selection: $model.exportAxis) {
                                ForEach(["X", "Y", "Z"], id: \.self) { Text($0).tag($0) }
                            }.labelsHidden().frame(width: 64)
                            TextField("寸法", text: $model.targetMM).frame(width: 92)
                            Text("mm").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("書き出す") { model.export() }
                                .disabled(model.result == nil || model.blenderURL == nil || (!model.wantOBJ && !model.wantSTL))
                        }
                        Text("USDZは自動保存。OBJはメートル、STLはmmで出力します。閉じたメッシュは保証しません。")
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
