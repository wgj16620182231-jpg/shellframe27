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
    // 后期轨迹
    @State private var traces: [TraceMark] = []
    @State private var traceColor: TraceColor = .red
    @State private var traceSize: Double = 0.045
    @State private var videoDuration: Double = 0
    @State private var videoDisplaySize: CGSize = .zero
    @State private var currentTime: Double = 0
    @State private var isPlaying = false
    @State private var isAnalyzing = false
    @State private var analyzeProgress: Double = 0
    @State private var draftPath: [CGPoint] = []
    @State private var draftStartTime: Double = 0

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
                    if videoURL != nil { traceEditor }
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
                    if videoURL != nil, !traces.isEmpty, let thumb = videoThumbnail {
                        traceOverlay(
                            canvasSize: CGSize(width: width, height: height),
                            config: config, displayedSize: thumb.size)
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

    // MARK: 后期轨迹编辑

    /// 套壳预览上的轨迹叠加（按当前播放时间显示活跃标记）。
    private func traceOverlay(canvasSize: CGSize, config: FrameConfig,
                              displayedSize: CGSize) -> some View {
        Canvas { context, size in
            let sx = size.width / config.canvasWidth
            let sy = size.height / config.canvasHeight
            for mark in traces {
                let age = currentTime - mark.time
                guard age >= 0, age <= mark.duration else { continue }
                let progress = mark.animationProgress(age: age)
                let pts = mark.points.map { point -> CGPoint in
                    let p = Compositor.traceCanvasPoint(
                        point, displayedSize: displayedSize, config: config,
                        scale: contentScale, offsetX: offsetX, offsetY: offsetY)
                    return CGPoint(x: p.x * sx, y: p.y * sy)
                }
                drawTraceMark(mark, points: pts, progress: progress,
                              rawProgress: age / mark.duration,
                              baseRadius: CGFloat(mark.size) * size.width,
                              in: &context)
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .allowsHitTesting(false)
    }

    /// 在 SwiftUI Canvas 里画一个轨迹标记（编辑预览与套壳预览共用）。
    private func drawTraceMark(_ mark: TraceMark, points: [CGPoint], progress: Double,
                               rawProgress: Double,
                               baseRadius: CGFloat, in context: inout GraphicsContext) {
        guard let first = points.first else { return }
        let rgb = mark.color.rgb
        func color(_ alpha: Double) -> Color {
            Color(red: rgb.r, green: rgb.g, blue: rgb.b).opacity(alpha)
        }
        if mark.kind == .tap {
            let ring = baseRadius * CGFloat(0.35 + 0.85 * progress)
            context.stroke(
                Path(ellipseIn: CGRect(x: first.x - ring, y: first.y - ring,
                                       width: ring * 2, height: ring * 2)),
                with: .color(color(0.95 * (1 - progress))),
                lineWidth: max(2, baseRadius * 0.14))
            let dot = baseRadius * 0.32
            context.fill(
                Path(ellipseIn: CGRect(x: first.x - dot, y: first.y - dot,
                                       width: dot * 2, height: dot * 2)),
                with: .color(color(0.9 * (1 - progress * 0.6))))
        } else {
            let shown = partialPoints(points, fraction: progress)
            guard shown.count > 1 else { return }
            var path = Path()
            path.move(to: shown[0])
            for point in shown.dropFirst() { path.addLine(to: point) }
            let fade = mark.customDuration != nil && rawProgress > 0.82
                ? 1 - (rawProgress - 0.82) / 0.18 * 0.75 : 1
            context.stroke(path, with: .color(color(0.85 * fade)),
                           style: StrokeStyle(lineWidth: max(3, baseRadius * 0.30),
                                              lineCap: .round, lineJoin: .round))
            if let head = shown.last {
                let r = baseRadius * 0.38
                context.fill(
                    Path(ellipseIn: CGRect(x: head.x - r, y: head.y - r,
                                           width: r * 2, height: r * 2)),
                    with: .color(color(0.95 * fade)))
            }
        }
    }

    private func partialPoints(_ points: [CGPoint], fraction: Double) -> [CGPoint] {
        guard points.count > 1 else { return points }
        let lengths = zip(points, points.dropFirst()).map {
            hypot($1.x - $0.x, $1.y - $0.y)
        }
        let target = lengths.reduce(0, +) * CGFloat(min(1, max(0, fraction)))
        var result: [CGPoint] = [points[0]]
        var walked: CGFloat = 0
        for i in 1..<points.count {
            let segment = lengths[i - 1]
            if walked + segment >= target {
                let t = segment > 0 ? (target - walked) / segment : 0
                result.append(CGPoint(
                    x: points[i - 1].x + (points[i].x - points[i - 1].x) * t,
                    y: points[i - 1].y + (points[i].y - points[i - 1].y) * t))
                return result
            }
            walked += segment
            result.append(points[i])
        }
        return result
    }

    @ViewBuilder
    private var traceEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("后期轨迹").font(.headline)
                Spacer()
                Text("已加 \(traces.count) 个").font(.caption).foregroundStyle(.secondary)
            }
            Text("点「自动识别轨迹」会分析画面运动，自动生成与滑动速度同步的轨迹；也可以播放或拖动进度到要标记的时刻，在下面画面上点一下加点击圆圈，拖动划线手动加滑动轨迹。导出时轨迹会合成进视频。")
                .font(.caption)
                .foregroundStyle(.secondary)

            if isAnalyzing {
                ProgressView(value: analyzeProgress) {
                    Text("正在识别轨迹… \(Int(analyzeProgress * 100))%")
                        .font(.caption)
                }
            } else {
                Button {
                    runAutoDetect()
                } label: {
                    Label("自动识别轨迹", systemImage: "wand.and.stars")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isExporting)
            }

            // 视频画面 + 手势采集层
            GeometryReader { geo in
                let rect = videoFitRect(in: geo.size)
                ZStack {
                    Color.black
                    if let player {
                        VideoPlayer(player: player)
                            .allowsHitTesting(false)
                    }
                    traceEditOverlay(rect: rect)
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(traceGesture(rect: rect))
                }
            }
            .frame(height: 420)
            .clipShape(RoundedRectangle(cornerRadius: 12))

            // 播放控制
            HStack(spacing: 12) {
                Button {
                    togglePlayback()
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                }
                Text(timeLabel(currentTime)).font(.caption.monospacedDigit())
                Slider(
                    value: Binding(
                        get: { currentTime },
                        set: { seek(to: $0) }
                    ),
                    in: 0...max(videoDuration, 0.01)
                )
                Text(timeLabel(videoDuration)).font(.caption.monospacedDigit())
            }

            // 样式
            HStack(spacing: 10) {
                Text("颜色").font(.subheadline)
                ForEach(TraceColor.allCases) { choice in
                    Button {
                        traceColor = choice
                    } label: {
                        Circle()
                            .fill(Color(red: choice.rgb.r, green: choice.rgb.g,
                                        blue: choice.rgb.b))
                            .frame(width: 26, height: 26)
                            .overlay(
                                Circle().stroke(
                                    traceColor == choice ? Color.primary : Color.gray.opacity(0.4),
                                    lineWidth: traceColor == choice ? 3 : 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: 10) {
                Text("大小").font(.subheadline).frame(width: 40, alignment: .leading)
                Slider(value: $traceSize, in: 0.02...0.09)
            }

            if !traces.isEmpty {
                HStack(spacing: 16) {
                    Button("撤销上一个") { traces.removeLast() }
                    Button("清空轨迹", role: .destructive) { traces.removeAll() }
                }
                .font(.subheadline)
                ForEach(Array(traces.enumerated()), id: \.element.id) { index, mark in
                    HStack {
                        Text("\(index + 1). \(timeLabel(mark.time)) \(mark.kind.rawValue)\(mark.isAuto ? "（自动）" : "")")
                            .font(.caption)
                        Spacer()
                        Button {
                            traces.removeAll { $0.id == mark.id }
                        } label: {
                            Image(systemName: "trash").font(.caption)
                        }
                    }
                }
            }
        }
        .task(id: videoURL) { await trackPlaybackTime() }
    }

    /// 编辑画面里视频的实际显示区域（aspect fit）。
    private func videoFitRect(in size: CGSize) -> CGRect {
        let video = videoDisplaySize.width > 0 ? videoDisplaySize : CGSize(width: 9, height: 16)
        let scale = min(size.width / video.width, size.height / video.height)
        let w = video.width * scale
        let h = video.height * scale
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2,
                      width: w, height: h)
    }

    /// 编辑画面上的轨迹预览：活跃标记动画 + 全部标记淡显 + 正在划的路径。
    private func traceEditOverlay(rect: CGRect) -> some View {
        Canvas { context, _ in
            func toView(_ point: CGPoint) -> CGPoint {
                CGPoint(x: rect.minX + point.x * rect.width,
                        y: rect.minY + point.y * rect.height)
            }
            for mark in traces {
                let pts = mark.points.map(toView)
                let age = currentTime - mark.time
                if age >= 0, age <= mark.duration {
                    drawTraceMark(mark, points: pts,
                                  progress: mark.animationProgress(age: age),
                                  rawProgress: age / mark.duration,
                                  baseRadius: CGFloat(mark.size) * rect.width,
                                  in: &context)
                } else if let first = pts.first {
                    // 非活跃时刻淡显位置，方便核对
                    let rgb = mark.color.rgb
                    let r: CGFloat = 5
                    context.fill(
                        Path(ellipseIn: CGRect(x: first.x - r, y: first.y - r,
                                               width: r * 2, height: r * 2)),
                        with: .color(Color(red: rgb.r, green: rgb.g, blue: rgb.b)
                            .opacity(0.45)))
                    if mark.kind == .swipe, pts.count > 1 {
                        var path = Path()
                        path.move(to: pts[0])
                        for point in pts.dropFirst() { path.addLine(to: point) }
                        context.stroke(
                            path,
                            with: .color(Color(red: rgb.r, green: rgb.g, blue: rgb.b)
                                .opacity(0.35)),
                            style: StrokeStyle(lineWidth: 2, lineCap: .round,
                                               lineJoin: .round))
                    }
                }
            }
            if draftPath.count > 1 {
                var path = Path()
                path.move(to: toView(draftPath[0]))
                for point in draftPath.dropFirst() { path.addLine(to: toView(point)) }
                let rgb = traceColor.rgb
                context.stroke(
                    path,
                    with: .color(Color(red: rgb.r, green: rgb.g, blue: rgb.b)
                        .opacity(0.9)),
                    style: StrokeStyle(lineWidth: max(3, CGFloat(traceSize) * rect.width * 0.3),
                                       lineCap: .round, lineJoin: .round))
            }
        }
        .allowsHitTesting(false)
    }

    private func traceGesture(rect: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let point = normalizedPoint(value.location, in: rect)
                if draftPath.isEmpty {
                    draftStartTime = currentTime
                    draftPath = [point]
                } else if let last = draftPath.last,
                          hypot(point.x - last.x, point.y - last.y) > 0.004,
                          draftPath.count < 240 {
                    draftPath.append(point)
                }
            }
            .onEnded { value in
                defer { draftPath = [] }
                guard let first = draftPath.first else { return }
                let end = normalizedPoint(value.location, in: rect)
                let moved = draftPath.reduce(0.0) { sum, point in
                    sum + hypot(Double(point.x - first.x), Double(point.y - first.y))
                }
                let isSwipe = draftPath.count > 3 && moved > 0.05
                let mark = TraceMark(
                    time: draftStartTime,
                    kind: isSwipe ? .swipe : .tap,
                    points: isSwipe ? draftPath : [end],
                    color: traceColor,
                    size: traceSize
                )
                traces.append(mark)
                traces.sort { $0.time < $1.time }
            }
    }

    private func normalizedPoint(_ location: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(
            x: min(1, max(0, (location.x - rect.minX) / max(rect.width, 1))),
            y: min(1, max(0, (location.y - rect.minY) / max(rect.height, 1)))
        )
    }

    /// 自动识别：分析画面运动生成轨迹，替换旧的自动标记、保留手动标记。
    private func runAutoDetect() {
        guard let videoURL, !isAnalyzing else { return }
        player?.pause()
        isPlaying = false
        isAnalyzing = true
        analyzeProgress = 0
        let color = traceColor
        let size = traceSize
        Task {
            do {
                let found = try await Task.detached(priority: .userInitiated) {
                    try await TraceAnalyzer.analyze(
                        url: videoURL, color: color, size: size
                    ) { value in
                        Task { @MainActor in
                            if abs(value - analyzeProgress) > 0.02 || value >= 1 {
                                analyzeProgress = value
                            }
                        }
                    }
                }.value
                traces.removeAll { $0.isAuto }
                traces.append(contentsOf: found)
                traces.sort { $0.time < $1.time }
                let swipes = found.filter { $0.kind == .swipe }.count
                let taps = found.count - swipes
                message = found.isEmpty
                    ? "没识别到明显的滑动或点击，可以手动在画面上标记。"
                    : "识别到 \(swipes) 次滑动、\(taps) 次点击。播放预览看看同步效果，不对的可以单删，也可以手动补充。"
            } catch {
                message = "自动识别失败：\(error.localizedDescription)"
            }
            isAnalyzing = false
        }
    }

    private func togglePlayback() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if currentTime >= videoDuration - 0.05 { seek(to: 0) }
            player.play()
            isPlaying = true
        }
    }

    private func seek(to seconds: Double) {
        currentTime = seconds
        player?.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func trackPlaybackTime() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let player else { continue }
            if player.rate > 0 {
                currentTime = player.currentTime().seconds
                if currentTime >= videoDuration - 0.05 {
                    isPlaying = false
                }
            }
        }
    }

    private func timeLabel(_ seconds: Double) -> String {
        let total = max(0, seconds)
        let minutes = Int(total) / 60
        let rest = total - Double(minutes * 60)
        return String(format: "%d:%04.1f", minutes, rest)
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
        traces = []
        currentTime = 0
        isPlaying = false
        videoDuration = 0
        videoDisplaySize = .zero
        let newPlayer = AVPlayer(url: url)
        newPlayer.isMuted = true
        player = newPlayer
        videoThumbnail = nil
        Task {
            let asset = AVURLAsset(url: url)
            if let duration = try? await asset.load(.duration) {
                videoDuration = duration.seconds
            }
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let natural = try? await track.load(.naturalSize),
               let transform = try? await track.load(.preferredTransform) {
                videoDisplaySize = CGSize(
                    width: abs(natural.applying(transform).width),
                    height: abs(natural.applying(transform).height))
            }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 720, height: 720)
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

        guard let videoURL, !isExporting else { return }
        player?.pause()
        isPlaying = false
        isExporting = true
        exportProgress = 0
        defer { isExporting = false }
        do {
            let output = try await Compositor.exportVideo(
                sourceURL: videoURL, frameImage: frameImage, config: material.config,
                background: backgroundUIColor ?? .black, contentScale: contentScale,
                contentOffsetX: offsetX, contentOffsetY: offsetY,
                traces: traces
            ) { value in
                Task { @MainActor in
                    if abs(exportProgress - value) >= 0.01 || value >= 1 {
                        exportProgress = value
                    }
                }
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
                        Label("导入套壳素材（v1.7）", systemImage: "square.and.arrow.down")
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
                Section("后期轨迹（v1.7 自动识别）") {
                    Text("选录屏后，在「后期轨迹」区点「自动识别轨迹」，App 会分析画面运动，自动生成与滑动速度同步的点击/滑动轨迹；识别不准的可单删，也可播放或拖动进度后在画面上点一下、拖动划线手动补充。导出时轨迹会按时间合成进套壳视频里。")
                }
                Section("导入越狱套壳素材") {
                    Text("越狱插件（如 ShellX）用的素材是同名的 png + cfg 两个文件：png 是带透明屏幕挖孔的外壳图，cfg 记录屏幕区域坐标。")
                    Text("导入方式任选其一：\n· 把多套 png+cfg 打成一个 zip 压缩包导入\n· 在文件选择器里多选成对的 png 和 cfg\n· 只有 png 也能导入，会自动识别透明挖孔")
                    Text("cfg 兼容 key=value、JSON、plist、纯数字等常见写法；cfg 里尺寸写错会自动按 PNG 实际尺寸修复。识别不准时到素材库里微调屏幕区域。")
                }
                Section("版本") {
                    Text("套壳工坊 v1.7（自动识别轨迹 + 后期轨迹 + 视频导出防闪退）")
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
