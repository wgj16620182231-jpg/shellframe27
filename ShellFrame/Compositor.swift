import Foundation
import UIKit
import AVFoundation
import CoreImage
import Photos
import ImageIO

/// 截图 / 视频与外壳的合成与导出。
enum Compositor {

    // MARK: - 截图套壳

    static func renderImage(
        screenshot: UIImage,
        frameImage: UIImage,
        config: FrameConfig,
        background: UIColor?,
        contentScale: Double,
        contentOffsetX: Double,
        contentOffsetY: Double,
        maxDimension: Double = 4096
    ) -> UIImage {
        // 限制最大边长，避免超大素材爆内存；预览传小尺寸快速渲染
        let longest = max(config.canvasWidth, config.canvasHeight)
        let factor = longest > maxDimension ? maxDimension / longest : 1
        let cfg = config.scaled(by: factor)
        let canvas = cfg.canvasSize

        let ciContext = CIContext()
        let canvasRect = CGRect(origin: .zero, size: canvas)
        var composed = background.map {
            CIImage(color: CIColor(cgColor: $0.cgColor)).cropped(to: canvasRect)
        } ?? CIImage.empty().cropped(to: canvasRect)
        if let shotCG = screenshot.cgImage {
            let content = warpedContent(
                CIImage(cgImage: shotCG), config: cfg, canvasHeight: canvas.height,
                scale: contentScale,
                offsetX: contentOffsetX * factor, offsetY: contentOffsetY * factor
            )
            composed = content.composited(over: composed)
        }
        if let frameCG = frameImage.cgImage {
            let frameCI = CIImage(cgImage: frameCG).transformed(by: CGAffineTransform(
                scaleX: canvas.width / CGFloat(frameCG.width),
                y: canvas.height / CGFloat(frameCG.height)
            ))
            composed = frameCI.composited(over: composed)
        }
        composed = composed.cropped(to: canvasRect)
        if let cg = ciContext.createCGImage(composed, from: canvasRect) {
            return UIImage(cgImage: cg)
        }
        return screenshot
    }

    /// 把画面 aspect-fill 到屏幕区；素材带四角坐标（手机斜放）时做透视变形贴合，
    /// 否则放进屏幕矩形并向外扩一点藏到边框下防白边。返回 CoreImage 坐标的结果。
    static func warpedContent(
        _ content: CIImage, config: FrameConfig, canvasHeight: CGFloat,
        scale: Double, offsetX: Double, offsetY: Double
    ) -> CIImage {
        let extent = content.extent
        guard extent.width > 0, extent.height > 0 else { return CIImage.empty() }
        // 屏幕的实际宽高（四角边长平均），画面先填满这个尺寸再变形
        var screenW = config.screenWidth
        var screenH = config.screenHeight
        if let q = config.quad, q.count == 8 {
            func dist(_ a: Int, _ b: Int) -> Double {
                hypot(q[a * 2] - q[b * 2], q[a * 2 + 1] - q[b * 2 + 1])
            }
            screenW = (dist(0, 1) + dist(3, 2)) / 2
            screenH = (dist(0, 3) + dist(1, 2)) / 2
        }
        let target = CGRect(x: 0, y: 0, width: screenW, height: screenH)
        let fill = aspectFillRect(
            contentSize: extent.size, in: target,
            scale: scale, offsetX: offsetX, offsetY: -offsetY
        )
        var placed = content
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(
                scaleX: fill.width / extent.width, y: fill.height / extent.height))
            .transformed(by: CGAffineTransform(translationX: fill.minX, y: fill.minY))
            .cropped(to: target)

        if let q = config.quad, q.count == 8 {
            // 四角向外扩 1.5%，边缘藏到边框底下
            let cx = (q[0] + q[2] + q[4] + q[6]) / 4
            let cy = (q[1] + q[3] + q[5] + q[7]) / 4
            func point(_ i: Int) -> CIVector {
                let px = cx + (q[i * 2] - cx) * 1.015
                let py = cy + (q[i * 2 + 1] - cy) * 1.015
                return CIVector(x: px, y: Double(canvasHeight) - py)
            }
            placed = placed.applyingFilter("CIPerspectiveTransform", parameters: [
                "inputTopLeft": point(0),
                "inputTopRight": point(1),
                "inputBottomRight": point(2),
                "inputBottomLeft": point(3),
            ])
        } else {
            let bleed = max(2, config.screenWidth * 0.012)
            let rectCI = CGRect(
                x: config.screenX - bleed,
                y: Double(canvasHeight) - config.screenY - config.screenHeight - bleed,
                width: config.screenWidth + bleed * 2,
                height: config.screenHeight + bleed * 2
            )
            placed = placed
                .transformed(by: CGAffineTransform(
                    scaleX: rectCI.width / target.width,
                    y: rectCI.height / target.height))
                .transformed(by: CGAffineTransform(
                    translationX: rectCI.minX, y: rectCI.minY))
        }
        return placed
    }

    static func aspectFillRect(
        contentSize: CGSize,
        in target: CGRect,
        scale: Double,
        offsetX: Double,
        offsetY: Double
    ) -> CGRect {
        guard contentSize.width > 0, contentSize.height > 0 else { return target }
        let fillScale = max(target.width / contentSize.width,
                            target.height / contentSize.height) * scale
        let width = contentSize.width * fillScale
        let height = contentSize.height * fillScale
        return CGRect(
            x: target.midX - width / 2 + offsetX,
            y: target.midY - height / 2 + offsetY,
            width: width,
            height: height
        )
    }

    // MARK: - 视频套壳

    enum VideoError: LocalizedError {
        case noVideoTrack, readerFailed, writerFailed, exportFailed, photoAccessDenied
        var errorDescription: String? {
            switch self {
            case .noVideoTrack: return "这个文件里没有视频轨道"
            case .readerFailed: return "读取视频失败"
            case .writerFailed: return "写入视频失败"
            case .exportFailed: return "导出视频失败"
            case .photoAccessDenied: return "没有添加照片的权限，请在系统设置里允许本 App 添加照片"
            }
        }
    }

    /// 逐帧合成：背景 + 视频画面 + 后期轨迹 + 外壳，原声保留。返回导出文件 URL。
    static func exportVideo(
        sourceURL: URL,
        frameImage: UIImage,
        config: FrameConfig,
        background: UIColor,
        contentScale: Double,
        contentOffsetX: Double,
        contentOffsetY: Double,
        traces: [TraceMark] = [],
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        // 导出中切后台也尽量别被系统杀掉
        let bgTask = await MainActor.run {
            UIApplication.shared.beginBackgroundTask(withName: "shellframe-export")
        }
        defer {
            Task { @MainActor in
                if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) }
            }
        }
        let asset = AVURLAsset(url: sourceURL)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoError.noVideoTrack
        }
        let duration = try await asset.load(.duration)
        let naturalSize = try await videoTrack.load(.naturalSize)
        let transform = try await videoTrack.load(.preferredTransform)
        let frameRate = try await videoTrack.load(.nominalFrameRate)

        // 输出尺寸：偶数边长，最大边 1600 且总像素封顶，防内存爆掉被系统杀
        let maxDimension = 1600.0
        let maxPixels = 2_000_000.0
        let longest = max(config.canvasWidth, config.canvasHeight)
        var factor = longest > maxDimension ? maxDimension / longest : 1
        let area = config.canvasWidth * config.canvasHeight * factor * factor
        if area > maxPixels { factor *= sqrt(maxPixels / area) }
        var cfg = config.scaled(by: factor)
        cfg.canvasWidth = (cfg.canvasWidth / 2).rounded() * 2
        cfg.canvasHeight = (cfg.canvasHeight / 2).rounded() * 2
        let outputSize = cfg.canvasSize

        let silentURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("shellframe-silent-\(UUID().uuidString).mp4")
        try await renderSilentVideo(
            asset: asset, videoTrack: videoTrack, duration: duration,
            naturalSize: naturalSize, transform: transform, frameRate: frameRate,
            frameImage: frameImage, config: cfg, outputSize: outputSize,
            background: background, contentScale: contentScale,
            contentOffsetX: contentOffsetX * factor, contentOffsetY: contentOffsetY * factor,
            traces: traces,
            outputURL: silentURL, progress: progress
        )

        // 有原声就把音轨合并回来
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !audioTracks.isEmpty else { return silentURL }
        do {
            let finalURL = try await muxAudio(videoURL: silentURL, audioAsset: asset, duration: duration)
            try? FileManager.default.removeItem(at: silentURL)
            return finalURL
        } catch {
            // 合并失败也把无声版交出去，不让整次导出白费
            return silentURL
        }
    }

    private static func renderSilentVideo(
        asset: AVAsset,
        videoTrack: AVAssetTrack,
        duration: CMTime,
        naturalSize: CGSize,
        transform: CGAffineTransform,
        frameRate: Float,
        frameImage: UIImage,
        config: FrameConfig,
        outputSize: CGSize,
        background: UIColor,
        contentScale: Double,
        contentOffsetX: Double,
        contentOffsetY: Double,
        traces: [TraceMark],
        outputURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let reader = try AVAssetReader(asset: asset)
        let readerOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
        )
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else { throw VideoError.readerFailed }
        reader.add(readerOutput)

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        // 帧率封顶 30：60fps 录屏逐帧透视合成内存/发热都翻倍，是闪退大头
        let fps = min(30.0, frameRate > 0 ? Double(frameRate) : 30)
        let bitRate = Int(min(30_000_000, max(2_000_000,
            outputSize.width * outputSize.height * fps * 0.12)))
        let writerInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: Int(outputSize.width),
                AVVideoHeightKey: Int(outputSize.height),
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitRate,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoExpectedSourceFrameRateKey: Int(fps.rounded()),
                ],
            ]
        )
        writerInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: writerInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(outputSize.width),
                kCVPixelBufferHeightKey as String: Int(outputSize.height),
            ]
        )
        guard writer.canAdd(writerInput) else { throw VideoError.writerFailed }
        writer.add(writerInput)

        // 预合成静态层：背景图、外壳图（先降采样到输出尺寸，别拿全尺寸素材逐帧缩放）
        let ciContext = CIContext(options: [
            .cacheIntermediates: false,
            .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
        ])
        let canvasRect = CGRect(origin: .zero, size: outputSize)
        let backgroundImage = CIImage(color: CIColor(cgColor: background.cgColor)).cropped(to: canvasRect)
        guard let frameCG = downsampled(frameImage, to: outputSize)?.cgImage
                ?? frameImage.cgImage else { throw VideoError.writerFailed }
        let frameCI = CIImage(cgImage: frameCG)
            .transformed(by: CGAffineTransform(
                scaleX: outputSize.width / CGFloat(frameCG.width),
                y: outputSize.height / CGFloat(frameCG.height)
            ))
        let orientation = exifOrientation(from: transform)
        let displayedSize = CGSize(
            width: abs(naturalSize.applying(transform).width),
            height: abs(naturalSize.applying(transform).height)
        )
        let totalSeconds = max(duration.seconds, 0.01)
        // 轨迹点预先映射到画布坐标，逐帧只管画
        let mappedTraces: [(mark: TraceMark, points: [CGPoint])] = traces.map { mark in
            (mark, mark.points.map {
                traceCanvasPoint($0, displayedSize: displayedSize, config: config,
                                 scale: contentScale,
                                 offsetX: contentOffsetX, offsetY: contentOffsetY)
            })
        }
        let outputColorSpace = CGColorSpaceCreateDeviceRGB()

        guard reader.startReading() else { throw VideoError.readerFailed }
        guard writer.startWriting() else { throw VideoError.writerFailed }
        writer.startSession(atSourceTime: .zero)

        let queue = DispatchQueue(label: "shellframe.video-export")
        var firstPTS: CMTime?
        var lastKeptSeconds = -1.0
        var lastProgressPercent = -1
        var failure: Error?
        var finished = false
        let minFrameInterval = 1.0 / fps

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writerInput.requestMediaDataWhenReady(on: queue) {
                if finished { return }
                while writerInput.isReadyForMoreMediaData {
                    // 每帧一个 autoreleasepool：旧版长 while 循环里 CIImage/采样缓冲
                    // 的自动释放对象一直累积，十几秒视频也会内存爆掉闪退。
                    let outcome: Int = autoreleasepool {
                        guard let sample = readerOutput.copyNextSampleBuffer() else { return 1 }
                        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { return 0 }
                        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                        if firstPTS == nil { firstPTS = pts }
                        let outputPTS = CMTimeSubtract(pts, firstPTS ?? .zero)
                        let seconds = outputPTS.seconds
                        // 限帧：60fps 源只保留约 30fps 的帧
                        if lastKeptSeconds >= 0,
                           seconds - lastKeptSeconds < minFrameInterval - 0.001 {
                            return 0
                        }
                        lastKeptSeconds = seconds
                        // 进度只在整数百分比变化时回调，别每帧刷主线程
                        let percent = Int(min(1, max(0, pts.seconds / totalSeconds)) * 100)
                        if percent != lastProgressPercent {
                            lastProgressPercent = percent
                            progress(Double(percent) / 100)
                        }

                        var videoCI = CIImage(cvPixelBuffer: pixelBuffer)
                        if orientation != 1,
                           let exif = CGImagePropertyOrientation(rawValue: UInt32(orientation)) {
                            videoCI = videoCI.oriented(exif)
                        }
                        let warped = warpedContent(
                            videoCI, config: config, canvasHeight: outputSize.height,
                            scale: contentScale,
                            offsetX: contentOffsetX, offsetY: contentOffsetY
                        )
                        let composed = frameCI
                            .composited(over: warped.composited(over: backgroundImage))
                            .cropped(to: canvasRect)

                        var outputBuffer: CVPixelBuffer?
                        if let pool = adaptor.pixelBufferPool {
                            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outputBuffer)
                        }
                        guard let buffer = outputBuffer else { return 2 }
                        ciContext.render(composed, to: buffer, bounds: canvasRect,
                                         colorSpace: outputColorSpace)
                        // 轨迹直接画进输出缓冲（外壳层已合成，轨迹在屏幕区内、
                        // 边框之下效果由坐标映射保证不越界）
                        if !mappedTraces.isEmpty {
                            drawTraces(mappedTraces, at: seconds,
                                       into: buffer, canvasSize: outputSize)
                        }
                        return adaptor.append(buffer, withPresentationTime: outputPTS) ? 0 : 2
                    }
                    if outcome == 1 {
                        finished = true
                        writerInput.markAsFinished()
                        continuation.resume()
                        return
                    }
                    if outcome == 2 {
                        failure = VideoError.writerFailed
                        finished = true
                        writerInput.markAsFinished()
                        continuation.resume()
                        return
                    }
                }
            }
        }

        if let failure {
            writer.cancelWriting()
            throw failure
        }
        if reader.status == .failed {
            writer.cancelWriting()
            throw VideoError.readerFailed
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw VideoError.writerFailed }
        progress(1)
    }

    /// 把图片降采样到目标尺寸（素材 PNG 可能几千像素，别全尺寸参与逐帧合成）。
    static func downsampled(_ image: UIImage, to size: CGSize) -> UIImage? {
        guard size.width > 0, size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    // MARK: - 后期轨迹映射与绘制

    /// 轨迹归一化坐标（相对原始录屏画面，左上原点）→ 套壳画布坐标。
    /// 先按 aspect-fill 规则落到屏幕区参数坐标 (u,v)，
    /// 再经四角双线性映射（斜放素材）或屏幕矩形映射到画布。
    static func traceCanvasPoint(
        _ point: CGPoint,
        displayedSize: CGSize,
        config: FrameConfig,
        scale: Double,
        offsetX: Double,
        offsetY: Double
    ) -> CGPoint {
        var screenW = config.screenWidth
        var screenH = config.screenHeight
        if let q = config.quad, q.count == 8 {
            func dist(_ a: Int, _ b: Int) -> Double {
                hypot(q[a * 2] - q[b * 2], q[a * 2 + 1] - q[b * 2 + 1])
            }
            screenW = (dist(0, 1) + dist(3, 2)) / 2
            screenH = (dist(0, 3) + dist(1, 2)) / 2
        }
        let target = CGRect(x: 0, y: 0, width: screenW, height: screenH)
        let fill = aspectFillRect(
            contentSize: displayedSize, in: target,
            scale: scale, offsetX: offsetX, offsetY: offsetY
        )
        let u = screenW > 0 ? (fill.minX + Double(point.x) * fill.width) / screenW : 0
        let v = screenH > 0 ? (fill.minY + Double(point.y) * fill.height) / screenH : 0
        if let q = config.quad, q.count == 8 {
            func corner(_ i: Int) -> CGPoint { CGPoint(x: q[i * 2], y: q[i * 2 + 1]) }
            func lerp(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
                CGPoint(x: a.x + (b.x - a.x) * CGFloat(t),
                        y: a.y + (b.y - a.y) * CGFloat(t))
            }
            let top = lerp(corner(0), corner(1), u)
            let bottom = lerp(corner(3), corner(2), u)
            return lerp(top, bottom, v)
        }
        return CGPoint(x: config.screenX + u * config.screenWidth,
                       y: config.screenY + v * config.screenHeight)
    }

    /// 把当前时刻活跃的轨迹动画画进输出像素缓冲（BGRA，左上原点）。
    private static func drawTraces(
        _ traces: [(mark: TraceMark, points: [CGPoint])],
        at seconds: Double,
        into buffer: CVPixelBuffer,
        canvasSize: CGSize
    ) {
        let active = traces.filter {
            seconds >= $0.mark.time && seconds <= $0.mark.time + $0.mark.duration
        }
        guard !active.isEmpty else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard let ctx = CGContext(
            data: base, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return }
        // 翻成左上原点，和画布坐标一致
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        for (mark, points) in active where !points.isEmpty {
            let rawProgress = min(1, max(0, (seconds - mark.time) / mark.duration))
            let progress = mark.animationProgress(age: seconds - mark.time)
            let rgb = mark.color.rgb
            let baseRadius = CGFloat(mark.size) * canvasSize.width
            func color(_ alpha: Double) -> CGColor {
                CGColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: alpha)
            }
            if mark.kind == .tap {
                let center = points[0]
                // 扩散圆环
                let ringRadius = baseRadius * CGFloat(0.35 + 0.85 * progress)
                ctx.setStrokeColor(color(0.95 * (1 - progress)))
                ctx.setLineWidth(max(2, baseRadius * 0.14))
                ctx.strokeEllipse(in: CGRect(
                    x: center.x - ringRadius, y: center.y - ringRadius,
                    width: ringRadius * 2, height: ringRadius * 2))
                // 中心实心点
                let dotRadius = baseRadius * 0.32
                ctx.setFillColor(color(0.9 * (1 - progress * 0.6)))
                ctx.fillEllipse(in: CGRect(
                    x: center.x - dotRadius, y: center.y - dotRadius,
                    width: dotRadius * 2, height: dotRadius * 2))
            } else {
                // 滑动：按进度渐显轨迹线 + 流光头部
                let total = polylineLength(points)
                let shown = partialPolyline(points, fraction: progress)
                guard shown.count > 1 else { continue }
                let fade = mark.customDuration != nil && rawProgress > 0.82
                    ? 1 - (rawProgress - 0.82) / 0.18 * 0.75 : 1
                ctx.setStrokeColor(color(0.85 * fade))
                ctx.setLineWidth(max(3, baseRadius * 0.30))
                ctx.beginPath()
                ctx.move(to: shown[0])
                for point in shown.dropFirst() { ctx.addLine(to: point) }
                ctx.strokePath()
                if let head = shown.last, total > 0 {
                    let headRadius = baseRadius * 0.38
                    ctx.setFillColor(color(0.95 * fade))
                    ctx.fillEllipse(in: CGRect(
                        x: head.x - headRadius, y: head.y - headRadius,
                        width: headRadius * 2, height: headRadius * 2))
                }
            }
        }
    }

    private static func polylineLength(_ points: [CGPoint]) -> CGFloat {
        zip(points, points.dropFirst()).reduce(CGFloat(0)) {
            $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y)
        }
    }

    /// 取折线前 fraction 比例的部分（按长度）。
    private static func partialPolyline(_ points: [CGPoint], fraction: Double) -> [CGPoint] {
        guard points.count > 1 else { return points }
        let target = polylineLength(points) * CGFloat(min(1, max(0, fraction)))
        var result: [CGPoint] = [points[0]]
        var walked: CGFloat = 0
        for i in 1..<points.count {
            let segment = hypot(points[i].x - points[i - 1].x,
                                points[i].y - points[i - 1].y)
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

    private static func exifOrientation(from transform: CGAffineTransform) -> Int {
        switch (transform.a, transform.b, transform.c, transform.d) {
        case (0, 1, -1, 0): return 6  // 竖屏录制常见
        case (0, -1, 1, 0): return 8
        case (-1, 0, 0, -1): return 3
        default: return 1
        }
    }

    private static func muxAudio(videoURL: URL, audioAsset: AVAsset, duration: CMTime) async throws -> URL {
        let videoAsset = AVURLAsset(url: videoURL)
        let composition = AVMutableComposition()
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first,
              let compositionVideo = composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw VideoError.exportFailed }
        let videoDuration = try await videoAsset.load(.duration)
        try compositionVideo.insertTimeRange(
            CMTimeRange(start: .zero, duration: videoDuration), of: videoTrack, at: .zero)

        if let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first,
           let compositionAudio = composition.addMutableTrack(
            withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let audioDuration = CMTimeMinimum(duration, videoDuration)
            try compositionAudio.insertTimeRange(
                CMTimeRange(start: .zero, duration: audioDuration), of: audioTrack, at: .zero)
        }

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("shellframe-\(UUID().uuidString).mp4")
        guard let export = AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetPassthrough)
        else { throw VideoError.exportFailed }
        export.outputURL = outputURL
        export.outputFileType = .mp4
        await export.export()
        guard export.status == .completed else { throw VideoError.exportFailed }
        return outputURL
    }

    // MARK: - 保存到相册

    static func saveImageToPhotos(_ image: UIImage) async throws {
        try await ensurePhotoAddAccess()
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.creationRequestForAsset(from: image)
        }
    }

    static func saveVideoToPhotos(_ url: URL) async throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw VideoError.exportFailed
        }
        try await ensurePhotoAddAccess()
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }

    /// 先确认「添加照片」权限，拒绝时抛错弹提示，而不是保存时出问题。
    private static func ensurePhotoAddAccess() async throws {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .authorized || status == .limited { return }
        let granted = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard granted == .authorized || granted == .limited else {
            throw VideoError.photoAccessDenied
        }
    }
}
