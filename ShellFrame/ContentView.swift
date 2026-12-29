import SwiftUI
import PhotosUI
import AVKit
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var store = MaterialStore()

    var body: some View {
        TabView {
            FramingView(store: store)
                .tabItem { Label("套壳", systemImage: "iphone") }
            MaterialLibraryView(store: store)
                .tabItem { Label("素材库", systemImage: "square.stack.3d.up") }
            HelpView()
                .tabItem { Label("说明", systemImage: "questionmark.circle") }
        }
    }
}

// MARK: - 套壳页

private struct MovieFile: Transferable {
    var url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("picked-\(UUID().uuidString).\(received.file.pathExtension)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return MovieFile(url: copy)
        }
    }
}

private struct ShareItem: Identifiable {
    var id = UUID()
    var items: [Any]
}

private struct FramingView: View {
    @ObservedObject var store: MaterialStore

    @State private var screenshot: UIImage?
    @State private var videoURL: URL?
    @State private var player: AVPlayer?
    @State private var imagePickerItem: PhotosPickerItem?
    @State private var videoPickerItem: PhotosPickerItem?
    @State private var showingMediaImporter = false
    @State private var showingMaterialImporter = false
    @State private var background: BackgroundChoice = .transparent
    @State private var customColor: Color = .blue
    @State private var contentScale: Double = 1
    @State private var offsetX: Double = 0
    @State private var offsetY: Double = 0
    @State private var isExporting = false
    @State private var exportProgress: Double = 0
    @State private var message: String?
    @State private var shareItem: ShareItem?
    @State private var previewImage: UIImage?
    @State private var videoThumbnail: UIImage?

    private var material: FrameMaterial? { store.selected }
    private var frameImage: UIImage? {
        material.flatMap { store.image(for: $0) }
    }
    private var hasContent: Bool { screenshot != nil || videoURL != nil }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    preview
                    contentButtons
                    frameSelector
                    styleControls
                    exportButtons
                }
                .padding()
            }
            .navigationTitle("套壳工坊")
            .overlay { if store.isImporting { ImportProgressView() } }
            .alert("提示", isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )) {
                Button("好", role: .cancel) { message = nil }
            } message: {
                Text(message ?? "")
            }
            .sheet(item: $shareItem) { item in
                ActivityView(items: item.items)
            }
            .sheet(isPresented: $showingMediaImporter) {
                DocumentPicker(contentTypes: [.image, .movie], allowsMultipleSelection: false) { urls in
                    handleMediaImport(.success(urls))
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showingMaterialImporter) {
                DocumentPicker(contentTypes: [.data], allowsMultipleSelection: true) { urls in
                    handleMaterialImport(.success(urls))
                }
                .ignoresSafeArea()
            }
            .onChange(of: imagePickerItem) { _, item in
                Task { await loadScreenshot(item) }
            }
            .onChange(of: videoPickerItem) { _, item in
                Task { await loadVideo(item) }
            }
        }
    }

    // MARK: 预览

    /// 预览直接用导出同一套合成逻辑渲染（透视贴合 + 防白边），
    /// 保证预览看到的样子和保存出来的成品一致。视频用首帧预览。
    private var previewKey: String {
        let contentID = screenshot.map { "\(ObjectIdentifier($0))" }
            ?? videoThumbnail.map { "\(videoURL?.absoluteString ?? "")-\(ObjectIdentifier($0))" }
            ?? videoURL?.absoluteString ?? "none"
        return [material?.id.uuidString ?? "none", contentID,
                String(format: "%.3f|%.1f|%.1f", contentScale, offsetX, offsetY),
                background.rawValue,
                background == .custom ? "\(customColor)" : ""].joined(separator: "|")
    }

    @ViewBuilder
    private var preview: some View {
        if let material, let frameImage {
            let config = material.config
            GeometryReader { geo in
                let scale = min(geo.size.width / config.canvasWidth,
                                geo.size.height / config.canvasHeight)
                let width = config.canvasWidth * scale
                let height = config.canvasHeight * scale
                ZStack {
                    backgroundView
                        .frame(width: width, height: height)
                    if let previewImage {
                        Image(uiImage: previewImage)
                            .resizable()
                            .frame(width: width, height: height)
                    } else {
                        Image(uiImage: frameImage)
                            .resizable()
                            .frame(width: width, height: height)
                        if !hasContent {
                            Text("选一张截图或一段录屏\n就会装进这个壳里")
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if videoURL != nil && previewImage != nil {
                        Text("视频预览为首帧，导出是完整视频")
                            .font(.caption2)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.black.opacity(0.55), in: Capsule())
                            .foregroundStyle(.white)
                            .position(x: width / 2, y: height - 18)
                    }
                }
                .frame(width: width, height: height)
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
            .frame(height: 540)
            .task(id: previewKey) { await renderPreview() }
        } else {
            Text("暂无素材").foregroundStyle(.secondary)
        }
    }

    private func renderPreview() async {
        guard let material, let frameImage else { previewImage = nil; return }
        let content = screenshot ?? videoThumbnail
        guard let content else { previewImage = nil; return }
        let config = material.config
        let bg = backgroundUIColor
        let scale = contentScale, ox = offsetX, oy = offsetY
        // 滑杆拖动时稍等一下再渲染，避免连续渲染卡顿
        try? await Task.sleep(nanoseconds: 120_000_000)
        if Task.isCancelled { return }
        let rendered = await Task.detached(priority: .userInitiated) {
            Compositor.renderImage(
                screenshot: content, frameImage: frameImage, config: config,
                background: bg, contentScale: scale,
                contentOffsetX: ox, contentOffsetY: oy, maxDimension: 1000)
        }.value
        if !Task.isCancelled { previewImage = rendered }
    }

    @ViewBuilder
    private var backgroundView: some View {
        switch background {
        case .transparent:
            Checkerboard()
        case .white:
            Color.white
        case .black:
            Color.black
        case .custom:
            customColor
        }
    }

    // MARK: 控件

    private var contentButtons: some View {
        HStack(spacing: 10) {
            PhotosPicker(selection: $imagePickerItem, matching: .images) {
                Label("选截图", systemImage: "photo")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            PhotosPicker(selection: $videoPickerItem, matching: .videos) {
                Label("选录屏", systemImage: "video")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Button {
                showingMediaImporter = true
            } label: {
                Label("文件", systemImage: "folder")
            }
            .buttonStyle(.bordered)
        }
    }

    private var frameSelector: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("外壳素材").font(.headline)
                Spacer()
                Button {
                    showingMaterialImporter = true
                } label: {
                    Label("导入素材", systemImage: "square.and.arrow.down")
                        .font(.subheadline)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(store.materials) { item in
                        Button {
                            store.selectedID = item.id
                        } label: {
                            VStack(spacing: 4) {
                                if let image = store.image(for: item) {
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 54, height: 110)
                                        .background(Color.gray.opacity(0.15))
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                }
                                Text(item.name)
                                    .font(.caption2)
                                    .lineLimit(1)
                                    .frame(width: 64)
                            }
                            .padding(6)
                            .background(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(
                                        store.selectedID == item.id ? Color.accentColor : Color.clear,
                                        lineWidth: 2
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var styleControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("背景").font(.headline)
                Spacer()
                Picker("背景", selection: $background) {
                    ForEach(BackgroundChoice.allCases) { choice in
                        Text(choice.rawValue).tag(choice)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 280)
            }
            if background == .custom {
                ColorPicker("背景颜色", selection: $customColor)
            }
            if videoURL != nil && background == .transparent {
                Text("视频没有透明通道，导出时透明背景会自动变成黑色。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            sliderRow(title: "画面缩放", value: $contentScale, range: 0.85...1.3)
            sliderRow(title: "左右偏移", value: $offsetX, range: -200...200)
            sliderRow(title: "上下偏移", value: $offsetY, range: -200...200)
            if contentScale != 1 || offsetX != 0 || offsetY != 0 {
                Button("重置画面位置") {
                    contentScale = 1
                    offsetX = 0
                    offsetY = 0
                }
                .font(.subheadline)
            }
        }
    }

    private func sliderRow(title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).font(.subheadline).frame(width: 72, alignment: .leading)
            Slider(value: value, in: range)
        }
    }

    private var exportButtons: some View {
        VStack(spacing: 10) {
            if isExporting {
                ProgressView(value: exportProgress) {
                    Text("正在导出视频… \(Int(exportProgress * 100))%")
                }
            }
            HStack(spacing: 10) {
                Button {
                    Task { await export(saveToPhotos: true) }
                } label: {
                    Label("保存到相册", systemImage: "square.and.arrow.down.on.square")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!hasContent || isExporting)

                Button {
                    Task { await export(saveToPhotos: false) }
                } label: {
                    Label("分享", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!hasContent || isExporting)
            }
        }
    }

    // MARK: 加载内容

    private func loadScreenshot(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        if let data = try? await item.loadTransferable(type: Data.self),
           let image = UIImage(data: data) {
            screenshot = image
            videoURL = nil
            player = nil
            videoThumbnail = nil
        } else {
            message = "这张图片读取失败，换一张试试。"
        }
    }

    private func loadVideo(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        if let movie = try? await item.loadTransferable(type: MovieFile.self) {
            setVideo(movie.url)
        } else {
            message = "这段视频读取失败，换一段试试。"
        }
    }

    private func setVideo(_ url: URL) {
        videoURL = url
        screenshot = nil
        let newPlayer = AVPlayer(url: url)
        newPlayer.isMuted = true
        player = newPlayer
        videoThumbnail = nil
        Task {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            if let cg = try? await generator.image(at: .zero).image {
                videoThumbnail = UIImage(cgImage: cg)
            }
        }
    }

    private func handleMediaImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let type = UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .movie) == true {
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("imported-\(UUID().uuidString).\(url.pathExtension)")
            if (try? FileManager.default.copyItem(at: url, to: copy)) != nil {
                setVideo(copy)
            } else {
                message = "视频文件读取失败。"
            }
        } else if let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
            screenshot = image
            videoURL = nil
            player = nil
            videoThumbnail = nil
        } else {
            message = "这个文件读不出来，请选图片或视频文件。"
        }
    }

    private func handleMaterialImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        Task { message = await store.importFiles(urls: urls) }
    }

    // MARK: 导出

    private var backgroundUIColor: UIColor? {
        switch background {
        case .transparent: return nil
        case .white: return .white
        case .black: return .black
        case .custom: return UIColor(customColor)
        }
    }

    private func export(saveToPhotos: Bool) async {
        guard let material, let frameImage else { return }
        if let screenshot {
            let rendered = Compositor.renderImage(
                screenshot: screenshot, frameImage: frameImage, config: material.config,
                background: backgroundUIColor, contentScale: contentScale,
                contentOffsetX: offsetX, contentOffsetY: offsetY
            )
            if saveToPhotos {
                do {
                    try await Compositor.saveImageToPhotos(rendered)
                    message = "已保存到相册。"
                } catch {
                    message = "保存失败：\(error.localizedDescription)\n请在系统设置里允许本 App 添加照片。"
                }
            } else if let data = rendered.pngData() {
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("套壳截图-\(Int(Date().timeIntervalSince1970)).png")
                try? data.write(to: url)
                shareItem = ShareItem(items: [url])
            }
            return
        }

        guard let videoURL else { return }
        isExporting = true
        exportProgress = 0
        defer { isExporting = false }
        do {
            let output = try await Compositor.exportVideo(
                sourceURL: videoURL, frameImage: frameImage, config: material.config,
                background: backgroundUIColor ?? .black, contentScale: contentScale,
                contentOffsetX: offsetX, contentOffsetY: offsetY
            ) { value in
                Task { @MainActor in exportProgress = value }
            }
            if saveToPhotos {
                try await Compositor.saveVideoToPhotos(output)
                message = "套壳视频已保存到相册。"
            } else {
                shareItem = ShareItem(items: [output])
            }
        } catch {
            message = "视频导出失败：\(error.localizedDescription)"
        }
    }
}

private struct Checkerboard: View {
    var body: some View {
        Canvas { context, size in
            let cell: CGFloat = 16
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
            var y: CGFloat = 0
            var row = 0
            while y < size.height {
                var x: CGFloat = row % 2 == 0 ? 0 : cell
                while x < size.width {
                    context.fill(
                        Path(CGRect(x: x, y: y, width: cell, height: cell)),
                        with: .color(Color.gray.opacity(0.35))
                    )
                    x += cell * 2
                }
                y += cell
                row += 1
            }
        }
    }
}

private struct ActivityView: UIViewControllerRepresentable {
    var items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - 素材库页

private struct MaterialLibraryView: View {
    @ObservedObject var store: MaterialStore
    @State private var showingImporter = false
    @State private var message: String?
    @State private var editing: FrameMaterial?
    @State private var shareItem: ShareItem?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        showingImporter = true
                    } label: {
                        Label("导入套壳素材（v1.5）", systemImage: "square.and.arrow.down")
                    }
                    Text("支持越狱设备用的 cfg+png 成对素材：可多选成对文件一起导入，也可把多套素材打成一个 zip 压缩包导入；只有 png 时会自动识别屏幕挖孔。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("已有素材（\(store.materials.count) 套）") {
                    ForEach(store.materials) { material in
                        HStack(spacing: 12) {
                            if let image = store.image(for: material) {
                                Image(uiImage: image)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 36, height: 72)
                                    .background(Color.gray.opacity(0.15))
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(material.name)
                                Text("画布 \(Int(material.config.canvasWidth))×\(Int(material.config.canvasHeight)) · 屏幕 \(Int(material.config.screenWidth))×\(Int(material.config.screenHeight))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if store.selectedID == material.id {
                                    Text("使用中").font(.caption).foregroundStyle(.tint)
                                }
                            }
                            Spacer()
                            Menu {
                                Button("使用这套") { store.selectedID = material.id }
                                Button("微调屏幕区域") { editing = material }
                                Button("导出素材包") {
                                    if let url = store.exportZip(for: material) {
                                        shareItem = ShareItem(items: [url])
                                    }
                                }
                                if !material.isBuiltIn {
                                    Button("删除", role: .destructive) {
                                        store.delete(material)
                                    }
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { store.selectedID = material.id }
                    }
                }
            }
            .navigationTitle("素材库")
            .overlay { if store.isImporting { ImportProgressView() } }
            .sheet(isPresented: $showingImporter) {
                DocumentPicker(contentTypes: [.data], allowsMultipleSelection: true) { urls in
                    Task { message = await store.importFiles(urls: urls) }
                }
                .ignoresSafeArea()
            }
            .alert("提示", isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )) {
                Button("好", role: .cancel) { message = nil }
            } message: {
                Text(message ?? "")
            }
            .sheet(item: $editing) { material in
                MaterialEditorView(store: store, material: material)
            }
            .sheet(item: $shareItem) { item in
                ActivityView(items: item.items)
            }
        }
    }

    private var materialTypes: [UTType] { [.data] }
}

private struct MaterialEditorView: View {
    @ObservedObject var store: MaterialStore
    var material: FrameMaterial
    @Environment(\.dismiss) private var dismiss
    @State private var config: FrameConfig

    init(store: MaterialStore, material: FrameMaterial) {
        self.store = store
        self.material = material
        _config = State(initialValue: material.config)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("屏幕区域（像素）") {
                    numberRow("X", value: $config.screenX, range: 0...config.canvasWidth)
                    numberRow("Y", value: $config.screenY, range: 0...config.canvasHeight)
                    numberRow("宽", value: $config.screenWidth, range: 10...config.canvasWidth)
                    numberRow("高", value: $config.screenHeight, range: 10...config.canvasHeight)
                    numberRow("圆角", value: $config.cornerRadius, range: 0...400)
                }
                Section {
                    Text("画布 \(Int(config.canvasWidth))×\(Int(config.canvasHeight))。如果截图和壳对不齐，拖动上面滑杆微调，保存后立即生效。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(material.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        store.updateConfig(material, config: config)
                        dismiss()
                    }
                }
            }
        }
    }

    private func numberRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width: 44, alignment: .leading)
            Slider(value: value, in: range)
            Text("\(Int(value.wrappedValue))")
                .font(.caption.monospacedDigit())
                .frame(width: 52, alignment: .trailing)
        }
    }
}

// MARK: - 说明页

private struct HelpView: View {
    var body: some View {
        NavigationStack {
            List {
                Section("怎么用") {
                    Text("1. 在「套壳」页选一张截图或一段录屏\n2. 选一套外壳素材，调背景和画面位置\n3. 保存到相册或分享")
                }
                Section("导入越狱套壳素材") {
                    Text("越狱插件（如 ShellX）用的素材是同名的 png + cfg 两个文件：png 是带透明屏幕挖孔的外壳图，cfg 记录屏幕区域坐标。")
                    Text("导入方式任选其一：\n· 把多套 png+cfg 打成一个 zip 压缩包导入\n· 在文件选择器里多选成对的 png 和 cfg\n· 只有 png 也能导入，会自动识别透明挖孔")
                    Text("cfg 兼容 key=value、JSON、plist、纯数字等常见写法；cfg 里尺寸写错会自动按 PNG 实际尺寸修复。识别不准时到素材库里微调屏幕区域。")
                }
                Section("版本") {
                    Text("套壳工坊 v1.5（预览与导出一致：白边/斜放贴合）")
                }
                Section("关于 iOS 27") {
                    Text("本 App 用系统公开接口开发，最低支持 iOS 17，在 iOS 27 上可正常运行。非越狱设备安装 IPA 需要用自己的 Apple ID 或证书签名（AltStore / SideStore / 证书签名工具均可）。")
                }
            }
            .navigationTitle("说明")
        }
    }
}


private struct ImportProgressView: View {
    @ObservedObject private var progress = ImportProgress.shared
    var body: some View {
        ZStack {
            Color.black.opacity(0.35).ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                Text(progress.text.isEmpty ? "正在导入素材…" : progress.text)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 40)
        }
    }
}


/// 系统原生文件选择器（UIDocumentPickerViewController）。
/// SwiftUI fileImporter 在 iOS 27 上多处共存时回调可能不触发，故改用 UIKit 版；
/// asCopy: true 把选中文件复制进 App 沙盒，避免安全作用域权限问题。
private struct DocumentPicker: UIViewControllerRepresentable {
    var contentTypes: [UTType]
    var allowsMultipleSelection: Bool
    var onPick: ([URL]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes, asCopy: true
        )
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: DocumentPicker
        init(parent: DocumentPicker) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            parent.dismiss()
            // 等选择器完全收起再回调，避免结果提示被吞
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self.parent.onPick(urls)
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.dismiss()
        }
    }
}
