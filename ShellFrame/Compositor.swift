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
        case noVideoTrack, readerFailed, writerFailed, exportFailed
        var errorDescription: String? {
            switch self {
            case .noVideoTrack: return "这个文件里没有视频轨道"
            case .readerFailed: return "读取视频失败"
            case .writerFailed: return "写入视频失败"
            case .exportFailed: return "导出视频失败"
            }
        }
    }

    /// 逐帧合成：背景 + 视频画面（圆角裁剪）+ 外壳，原声保留。返回导出文件 URL。
    static func exportVideo(
        sourceURL: URL,
        frameImage: UIImage,
        config: FrameConfig,
        background: UIColor,
        contentScale: Double,
        contentOffsetX: Double,
        contentOffsetY: Double,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoError.noVideoTrack
        }
        let duration = try await asset.load(.duration)
        let naturalSize = try await videoTrack.load(.naturalSize)
        let transform = try await videoTrack.load(.preferredTransform)
        let frameRate = try await videoTrack.load(.nominalFrameRate)

        // 输出尺寸：偶数边长，最大边 2560
        let maxDimension = 1920.0
        let longest = max(config.canvasWidth, config.canvasHeight)
        let factor = longest > maxDimension ? maxDimension / longest : 1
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
        let fps = frameRate > 0 ? Double(frameRate) : 30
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

        // 预合成静态层：背景图、外壳图、圆角蒙版
        let ciContext = CIContext(options: [.cacheIntermediates: false])
        let canvasRect = CGRect(origin: .zero, size: outputSize)
        let backgroundImage = CIImage(color: CIColor(cgColor: background.cgColor)).cropped(to: canvasRect)
        guard let frameCG = frameImage.cgImage else { throw VideoError.writerFailed }
        let frameCI = CIImage(cgImage: frameCG)
            .transformed(by: CGAffineTransform(
                scaleX: outputSize.width / CGFloat(frameCG.width),
                y: outputSize.height / CGFloat(frameCG.height)
            ))
        let maskImage = makeMaskImage(config: config, outputSize: outputSize)
        let orientation = exifOrientation(from: transform)
        let displayedSize = CGSize(
            width: abs(naturalSize.applying(transform).width),
            height: abs(naturalSize.applying(transform).height)
        )
        // CoreImage 坐标原点在左下，屏幕区 Y 需要翻转
        let screenRectCI = CGRect(
            x: config.screenX,
            y: outputSize.height - config.screenY - config.screenHeight,
            width: config.screenWidth,
            height: config.screenHeight
        )
        let fillRect = aspectFillRect(
            contentSize: displayedSize, in: screenRectCI,
            scale: contentScale, offsetX: contentOffsetX, offsetY: -contentOffsetY
        )
        let totalSeconds = max(duration.seconds, 0.01)

        guard reader.startReading() else { throw VideoError.readerFailed }
        guard writer.startWriting() else { throw VideoError.writerFailed }
        writer.startSession(atSourceTime: .zero)

        let queue = DispatchQueue(label: "shellframe.video-export")
        var firstPTS: CMTime?
        var failure: Error?
        var finished = false

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writerInput.requestMediaDataWhenReady(on: queue) {
                if finished { return }
                while writerInput.isReadyForMoreMediaData {
                    guard let sample = readerOutput.copyNextSampleBuffer() else {
                        finished = true
                        writerInput.markAsFinished()
                        continuation.resume()
                        return
                    }
                    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                    if firstPTS == nil { firstPTS = pts }
                    let outputPTS = CMTimeSubtract(pts, firstPTS ?? .zero)
                    progress(min(1, max(0, pts.seconds / totalSeconds)))

                    // 视频帧 -> 方向校正 -> 缩放到屏幕区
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
                    guard let buffer = outputBuffer else {
                        failure = VideoError.writerFailed
                        finished = true
                        writerInput.markAsFinished()
                        continuation.resume()
                        return
                    }
                    ciContext.render(composed, to: buffer, bounds: canvasRect,
                                     colorSpace: CGColorSpaceCreateDeviceRGB())
                    let appended = adaptor.append(buffer, withPresentationTime: outputPTS)
                    ciContext.clearCaches()
                    if !appended {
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

    /// 黑底 + 白色圆角屏幕区的蒙版图（CoreImage 坐标）。
    private static func makeMaskImage(config: FrameConfig, outputSize: CGSize) -> CIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: outputSize, format: format)
        let image = renderer.image { _ in
            UIColor.black.setFill()
            UIRectFill(CGRect(origin: .zero, size: outputSize))
            UIColor.white.setFill()
            UIBezierPath(roundedRect: config.screenRect, cornerRadius: config.cornerRadius).fill()
        }
        guard let cgImage = image.cgImage else { return CIImage.empty() }
        // CIImage(cgImage:) 保持图片上下方向，白色区在 CI 坐标里自然落在屏幕区位置
        return CIImage(cgImage: cgImage)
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
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.creationRequestForAsset(from: image)
        }
    }

    static func saveVideoToPhotos(_ url: URL) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }
}
