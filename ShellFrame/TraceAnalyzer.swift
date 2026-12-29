import Foundation
import AVFoundation
import CoreGraphics

/// 自动识别录屏里的滑动 / 点击，生成后期轨迹标记。
///
/// 原理：按约 12fps 抽帧并降采样成小尺寸灰度图，相邻帧做块匹配估计
/// 全局内容位移（方向 + 速度）。持续的全局位移判定为滑动手势，手指
/// 方向与内容位移相反；速度曲线由逐帧速度积分得出，轨迹动画按真实
/// 速度播放。手指离屏后的惯性滚动是平滑衰减的长尾，会被截断，只保留
/// 手指接触期，这样轨迹和画面动画才同步。无全局运动但出现局部突变
/// （按钮高亮等）时，在变化质心处生成点击标记。整屏转场不误判为滑动。
/// 阈值保守，宁缺毋滥；识别结果可单删、清空、手动补充。
enum TraceAnalyzer {

    enum AnalyzeError: LocalizedError {
        case noVideoTrack
        case unreadable
        var errorDescription: String? {
            switch self {
            case .noVideoTrack: return "这个文件里没有视频轨道"
            case .unreadable: return "读取视频帧失败，换一段录屏试试"
            }
        }
    }

    /// 一帧降采样灰度图。
    private struct GrayFrame {
        var pixels: [UInt8]
        var width: Int
        var height: Int
    }

    /// 相邻两帧之间的一次运动估计。
    private struct MotionSample {
        var time: Double          // 区间起始时间（秒）
        var dt: Double
        var vx: Double            // 内容位移速度，屏宽/秒（右为正）
        var vy: Double            // 内容位移速度，屏高/秒（下为正）
        var quality: Double       // 块匹配改善率 0~1，越大越可信
        var changedBest: Double   // 最优位移下仍变化的像素比例
        var changedZero: Double   // 零位移下变化的像素比例
        var localFrac: Double     // 局部突变像素比例（零位移差分）
        var localCentroid: CGPoint?
        var localBoxW: Double     // 突变区域包围盒宽（相对屏宽）
        var localBoxH: Double
        var motionCentroidX: Double // 变化区域质心 x（相对屏宽），放轨迹位置用

        var isSceneChange: Bool { changedZero > 0.55 && changedBest > 0.45 }
    }

    /// 分析整段录屏，返回识别出的轨迹标记（按时间排序）。
    /// progress 回调 0~1，在后台线程调用，调用方自行切主线程。
    static func analyze(
        url: URL,
        color: TraceColor,
        size: Double,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [TraceMark] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw AnalyzeError.noVideoTrack
        }
        let duration = try await asset.load(.duration).seconds
        guard duration > 0.3 else { return [] }
        let natural = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let displayed = CGSize(
            width: abs(natural.applying(transform).width),
            height: abs(natural.applying(transform).height))
        guard displayed.width > 0, displayed.height > 0 else {
            throw AnalyzeError.unreadable
        }

        // 分析帧率：长视频降一点，帧数封顶防爆内存/耗时过长
        let fps = duration > 90 ? 8.0 : 12.0
        let frameCount = min(1800, max(2, Int(duration * fps)))
        let dt = duration / Double(frameCount)

        // 降采样尺寸：短边约 72px，块匹配足够且快
        let aspect = displayed.height / displayed.width
        let gw = aspect >= 1 ? 72 : min(160, max(72, Int((72 * displayed.width / displayed.height).rounded())))
        let gh = aspect >= 1 ? min(176, max(72, Int((72 * aspect).rounded()))) : 72

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: gw * 2, height: gh * 2)
        generator.requestedTimeToleranceBefore = CMTime(seconds: dt * 0.4, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: dt * 0.4, preferredTimescale: 600)

        // 逐帧抽取并立即与上一帧比对，只保留上一帧灰度图，内存恒定
        var samples: [MotionSample] = []
        samples.reserveCapacity(frameCount)
        var previous: GrayFrame?
        var previousTime = 0.0
        var extracted = 0
        for i in 0...frameCount {
            if Task.isCancelled { break }
            let t = min(duration - 0.01, Double(i) * dt)
            let frame: GrayFrame? = autoreleasepool {
                guard let cg = try? generator.copyCGImage(
                    at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil)
                else { return nil }
                return grayFrame(from: cg, width: gw, height: gh)
            }
            if i % 8 == 0 {
                progress(Double(i) / Double(frameCount + 1))
            }
            guard let frame else { continue }
            extracted += 1
            if let prev = previous, t > previousTime {
                samples.append(motionSample(
                    prev: prev, curr: frame, time: previousTime, dt: t - previousTime))
            }
            previous = frame
            previousTime = t
        }
        progress(1)
        guard extracted >= 3, !samples.isEmpty else { throw AnalyzeError.unreadable }

        let aspectRatio = Double(gw) / Double(gh)
        var marks = swipeMarks(from: samples, aspect: aspectRatio, color: color, size: size)
        marks += tapMarks(from: samples, swipes: marks, color: color, size: size)
        return marks.sorted { $0.time < $1.time }
    }

    // MARK: - 帧提取与运动估计

    private static func grayFrame(from cg: CGImage, width: Int, height: Int) -> GrayFrame? {
        var pixels = [UInt8](repeating: 0, count: width * height)
        let ok = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(
                data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? GrayFrame(pixels: pixels, width: width, height: height) : nil
    }

    private struct ShiftEstimate {
        var dx: Int
        var dy: Int
        var sadBest: Double
        var sadZero: Double
        var changedBest: Double
        var changedZero: Double
        var improvement: Double {
            sadZero > 1 ? max(0, (sadZero - sadBest) / sadZero) : 0
        }
    }

    /// 块匹配估计全局位移：找使 curr(x,y) ≈ prev(x-dx, y-dy) 的 (dx,dy)。
    /// 粗搜 + 精修两步，像素隔点采样，单对帧约几十万次运算。
    private static func estimateShift(
        prev: GrayFrame, curr: GrayFrame, yRange: Range<Int>
    ) -> ShiftEstimate {
        let w = curr.width, h = curr.height
        let maxDx = max(4, w / 5)
        let maxDy = max(6, h / 5)
        let xLo = maxDx, xHi = w - maxDx
        let yLo = max(yRange.lowerBound, maxDy)
        let yHi = min(yRange.upperBound, h - maxDy)
        guard xHi > xLo + 4, yHi > yLo + 4 else {
            return ShiftEstimate(dx: 0, dy: 0, sadBest: 0, sadZero: 0,
                                 changedBest: 0, changedZero: 0)
        }
        func sad(dx: Int, dy: Int) -> Double {
            var sum = 0, count = 0
            var y = yLo
            while y < yHi {
                let rowC = y * w
                let rowP = (y - dy) * w
                var x = xLo
                while x < xHi {
                    sum += abs(Int(curr.pixels[rowC + x]) - Int(prev.pixels[rowP + x - dx]))
                    count += 1
                    x += 3
                }
                y += 3
            }
            return count > 0 ? Double(sum) / Double(count) : 0
        }
        let sadZero = sad(dx: 0, dy: 0)
        var bestDx = 0, bestDy = 0, bestSad = sadZero
        var dy = -maxDy
        while dy <= maxDy {
            var dx = -maxDx
            while dx <= maxDx {
                if dx != 0 || dy != 0 {
                    let s = sad(dx: dx, dy: dy)
                    if s < bestSad { bestSad = s; bestDx = dx; bestDy = dy }
                }
                dx += 2
            }
            dy += 3
        }
        // 精修 ±2
        for rdy in (bestDy - 2)...(bestDy + 2) {
            for rdx in (bestDx - 2)...(bestDx + 2) {
                guard abs(rdx) <= maxDx, abs(rdy) <= maxDy else { continue }
                let s = sad(dx: rdx, dy: rdy)
                if s < bestSad { bestSad = s; bestDx = rdx; bestDy = rdy }
            }
        }
        func changedFrac(dx: Int, dy: Int) -> Double {
            var changed = 0, count = 0
            var y = yLo
            while y < yHi {
                let rowC = y * w
                let rowP = (y - dy) * w
                var x = xLo
                while x < xHi {
                    if abs(Int(curr.pixels[rowC + x]) - Int(prev.pixels[rowP + x - dx])) > 20 {
                        changed += 1
                    }
                    count += 1
                    x += 2
                }
                y += 2
            }
            return count > 0 ? Double(changed) / Double(count) : 0
        }
        return ShiftEstimate(
            dx: bestDx, dy: bestDy, sadBest: bestSad, sadZero: sadZero,
            changedBest: changedFrac(dx: bestDx, dy: bestDy),
            changedZero: changedFrac(dx: 0, dy: 0))
    }

    private static func motionSample(
        prev: GrayFrame, curr: GrayFrame, time: Double, dt: Double
    ) -> MotionSample {
        let w = curr.width, h = curr.height
        // 全屏（去掉状态栏与底部指示条）与中部区域各估一次：
        // 小范围滚动区（横幅轮播等）靠中部区域，全屏滚动靠全屏估计，
        // 取匹配改善率更高的一组。
        let full = estimateShift(prev: prev, curr: curr,
                                 yRange: Int(Double(h) * 0.06)..<Int(Double(h) * 0.97))
        let center = estimateShift(prev: prev, curr: curr,
                                   yRange: Int(Double(h) * 0.25)..<Int(Double(h) * 0.78))
        let useCenter = center.improvement > full.improvement + 0.12
            && (center.dx != 0 || center.dy != 0)
            && center.changedBest < 0.45
        let est = useCenter ? center : full

        // 局部突变统计（零位移差分）：点击高亮等小范围变化
        var changed = 0, count = 0
        var sumX = 0.0, sumY = 0.0
        var minX = w, maxX = 0, minY = h, maxY = 0
        var y = Int(Double(h) * 0.07)
        let yEnd = Int(Double(h) * 0.96)
        while y < yEnd {
            var x = 0
            while x < w {
                if abs(Int(curr.pixels[y * w + x]) - Int(prev.pixels[y * w + x])) > 28 {
                    changed += 1
                    sumX += Double(x); sumY += Double(y)
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
                count += 1
                x += 2
            }
            y += 2
        }
        let localFrac = count > 0 ? Double(changed) / Double(count) : 0
        var centroid: CGPoint?
        if changed >= 3 {
            centroid = CGPoint(x: sumX / Double(changed) / Double(w),
                               y: sumY / Double(changed) / Double(h))
        }
        return MotionSample(
            time: time, dt: dt,
            vx: Double(est.dx) / Double(w) / dt,
            vy: Double(est.dy) / Double(h) / dt,
            quality: est.improvement,
            changedBest: est.changedBest,
            changedZero: est.changedZero,
            localFrac: localFrac,
            localCentroid: centroid,
            localBoxW: changed >= 3 ? Double(maxX - minX) / Double(w) : 0,
            localBoxH: changed >= 3 ? Double(maxY - minY) / Double(h) : 0,
            motionCentroidX: centroid.map { Double($0.x) } ?? 0.5)
    }

    // MARK: - 滑动识别

    /// 物理速度（屏高/秒），横向分量按宽高比换算后比较大小。
    private static func speed(_ s: MotionSample, aspect: Double) -> Double {
        hypot(s.vx * aspect, s.vy)
    }

    private static func isMoving(_ s: MotionSample, aspect: Double) -> Bool {
        guard !s.isSceneChange else { return false }
        guard speed(s, aspect: aspect) > 0.10 else { return false }
        // 匹配要可信：位移后残差小，或相对静止有明显改善
        return s.changedBest < 0.50 && (s.quality > 0.22 || s.changedBest < 0.18)
    }

    private static func swipeMarks(
        from samples: [MotionSample], aspect: Double,
        color: TraceColor, size: Double
    ) -> [TraceMark] {
        // 切分运动段：同向运动合并，允许中间短暂静止/弱运动（手指停顿）
        struct Segment { var indices: [Int] }
        var segments: [Segment] = []
        var current: [Int] = []
        var gap = 0
        func dominantSign(_ s: MotionSample) -> (vertical: Bool, sign: Double) {
            if abs(s.vy) >= abs(s.vx) * aspect { return (true, s.vy >= 0 ? 1 : -1) }
            return (false, s.vx >= 0 ? 1 : -1)
        }
        for (i, s) in samples.enumerated() {
            if isMoving(s, aspect: aspect) {
                if let first = current.first.map({ samples[$0] }) {
                    let a = dominantSign(first), b = dominantSign(s)
                    if a.vertical != b.vertical || a.sign != b.sign {
                        // 方向变了：上一段结束，新开一段
                        if current.count >= 2 { segments.append(Segment(indices: current)) }
                        current = []
                    }
                }
                current.append(i)
                gap = 0
            } else if !current.isEmpty {
                gap += 1
                if gap > 2 || s.isSceneChange {
                    if current.count >= 2 { segments.append(Segment(indices: current)) }
                    current = []
                    gap = 0
                }
            }
        }
        if current.count >= 2 { segments.append(Segment(indices: current)) }

        var marks: [TraceMark] = []
        for segment in segments {
            if let mark = swipeMark(
                indices: segment.indices, samples: samples,
                aspect: aspect, color: color, size: size) {
                marks.append(mark)
            }
        }
        return marks
    }

    private static func swipeMark(
        indices: [Int], samples: [MotionSample], aspect: Double,
        color: TraceColor, size: Double
    ) -> TraceMark? {
        let seg = indices.map { samples[$0] }
        guard seg.count >= 2 else { return nil }
        // 3 点平滑速度，找峰值
        let speeds = seg.map { speed($0, aspect: aspect) }
        let smoothed = speeds.indices.map { i -> Double in
            let lo = max(0, i - 1), hi = min(speeds.count - 1, i + 1)
            return speeds[lo...hi].reduce(0, +) / Double(hi - lo + 1)
        }
        guard let peak = smoothed.max(), peak > 0.14,
              let peakIdx = smoothed.firstIndex(of: peak) else { return nil }

        // 起点：回退到速度刚起来的地方
        var startIdx = peakIdx
        while startIdx > 0, smoothed[startIdx - 1] > max(0.08, peak * 0.15) {
            startIdx -= 1
        }

        // 终点：截断惯性滚动长尾。
        // 手指离屏后内容靠惯性减速：峰值后长时间平滑衰减 = 惯性，
        // 接触期只到峰值后一帧左右；手指按住减速停下则衰减短促、
        // 或速度平台/再加速，那都算接触期，保留到段尾。
        var endIdx = seg.count - 1
        let tailCount = seg.count - 1 - peakIdx
        if tailCount >= 4 {
            let tail = Array(smoothed[(peakIdx + 1)...])
            let tailDuration = seg[(peakIdx + 1)...].reduce(0) { $0 + $1.dt }
            var decreases = 0
            for i in 1..<tail.count where tail[i] <= tail[i - 1] * 1.05 { decreases += 1 }
            let mostlyDecaying = tail.count <= 1
                || Double(decreases) / Double(tail.count - 1) >= 0.7
            let neverRecovers = tail.allSatisfy { $0 < peak * 0.75 }
            if tailDuration >= 0.33, mostlyDecaying, neverRecovers,
               let last = tail.last, last < peak * 0.45 {
                endIdx = min(seg.count - 1, peakIdx + 1)
            }
        }
        guard endIdx > startIdx else { return nil }
        let contact = Array(seg[startIdx...endIdx])
        let contactDuration = contact.reduce(0) { $0 + $1.dt }
        guard contactDuration >= 0.12 else { return nil }

        // 接触期内容位移（积分），手指位移与之反向
        let dispX = contact.reduce(0) { $0 + $1.vx * $1.dt }
        let dispY = contact.reduce(0) { $0 + $1.vy * $1.dt }
        let dispPhys = hypot(dispX * aspect, dispY)
        guard dispPhys > 0.07 else { return nil }

        // 整屏转场（页面推入/弹窗升起）不是手指滑动：短时整屏位移剔除。
        // 真甩动总时长含惯性尾巴会更长，不受影响。
        let segDuration = seg.reduce(0) { $0 + $1.dt }
        if segDuration < 0.6, abs(dispX) > 0.72 || abs(dispY) > 0.8 {
            return nil
        }

        // 速度曲线：累计位移比例，轨迹头部按真实速度推进
        var curve: [Double] = [0]
        var walked = 0.0
        for s in contact {
            walked += speed(s, aspect: aspect) * s.dt
            curve.append(dispPhys > 0 ? min(1, walked / dispPhys) : 1)
        }
        if let last = curve.last, last < 1 { curve[curve.count - 1] = 1 }

        // 轨迹几何：手指方向 = 内容位移反向，长度与位移成比例并封顶，
        // 位置放在屏幕中部（横向按变化质心微调），带一点自然弧度。
        let vertical = abs(dispY) >= abs(dispX) * aspect
        let centroidX = contact.reduce(0) { $0 + $1.motionCentroidX } / Double(contact.count)
        var points: [CGPoint] = []
        let steps = 14
        if vertical {
            let length = min(0.60, max(0.16, abs(dispY) * 0.9))
            // 内容跟随手指：内容上移（dispY<0）是手指上滑，反之亦然
            let fingerDir: Double = dispY > 0 ? 1 : -1
            let cx = min(0.68, max(0.32, centroidX))
            let cy = 0.56
            for i in 0...steps {
                let t = Double(i) / Double(steps)
                let y = cy + fingerDir * length * (t - 0.5)
                let x = cx + sin(t * .pi) * 0.018
                points.append(CGPoint(x: x, y: min(0.94, max(0.06, y))))
            }
        } else {
            let length = min(0.65, max(0.18, abs(dispX) * 0.9))
            let fingerDir: Double = dispX > 0 ? -1 : 1
            let cy = 0.55
            for i in 0...steps {
                let t = Double(i) / Double(steps)
                let x = 0.5 + fingerDir * length * (t - 0.5)
                let y = cy + sin(t * .pi) * 0.02
                points.append(CGPoint(x: min(0.94, max(0.06, x)), y: y))
            }
        }

        var mark = TraceMark(
            time: max(0, contact[0].time - 0.03),
            kind: .swipe,
            points: points,
            color: color,
            size: size)
        // 时长用真实起止时间差（含段内短暂停顿），和画面严格对齐
        let span = contact[contact.count - 1].time + contact[contact.count - 1].dt
            - contact[0].time
        mark.customDuration = min(2.8, max(0.15, span))
        mark.speedCurve = curve
        mark.isAuto = true
        return mark
    }

    // MARK: - 点击识别

    private static func tapMarks(
        from samples: [MotionSample], swipes: [TraceMark],
        color: TraceColor, size: Double
    ) -> [TraceMark] {
        // 候选：无全局运动、无转场、局部小范围突变
        func isCandidate(_ s: MotionSample) -> Bool {
            !s.isSceneChange
                && s.localFrac >= 0.0015 && s.localFrac <= 0.06
                && s.localBoxW < 0.6 && s.localBoxH < 0.4
                && s.localCentroid != nil
                && (s.localCentroid?.y ?? 0) > 0.08
                && (s.localCentroid?.y ?? 1) < 0.92
                && hypot(s.vx, s.vy) < 0.35
        }
        var marks: [TraceMark] = []
        var i = 0
        while i < samples.count {
            guard isCandidate(samples[i]) else { i += 1; continue }
            // 合并相邻候选（高亮动画可能持续几帧）
            var j = i
            var gap = 0
            while j + 1 < samples.count, gap <= 1 {
                if isCandidate(samples[j + 1]) { j += 1; gap = 0 }
                else { gap += 1; j += 1 }
            }
            let group = Array(samples[i...j].filter(isCandidate))
            i = j + 1
            guard let first = group.first else { continue }
            let groupDuration = group.reduce(0) { $0 + $1.dt }
            guard groupDuration <= 0.42 else { continue }

            // 验证：之后短暂静止（开关/选中态变化），或紧接着转场/滚动
            // （点击触发跳转）。两者都不满足多半是视频内容自身动画，放弃。
            let afterStart = first.time + groupDuration
            let following = samples.filter {
                $0.time >= afterStart && $0.time < afterStart + 0.55
            }
            let stillAfter = !following.isEmpty && following.allSatisfy {
                !$0.isSceneChange && $0.localFrac < 0.02 && hypot($0.vx, $0.vy) < 0.2
            }
            let triggersChange = following.contains {
                $0.isSceneChange || hypot($0.vx, $0.vy) > 0.35
            }
            let strongLocal = group.contains { $0.localFrac >= 0.004 }
            guard stillAfter || (triggersChange && strongLocal) else { continue }

            // 质心按变化量加权
            var wx = 0.0, wy = 0.0, wSum = 0.0
            for s in group {
                guard let c = s.localCentroid else { continue }
                wx += Double(c.x) * s.localFrac
                wy += Double(c.y) * s.localFrac
                wSum += s.localFrac
            }
            guard wSum > 0 else { continue }
            let time = max(0, first.time - 0.04)
            // 与滑动重叠/紧邻的、或太密的点击不要
            if swipes.contains(where: {
                time > $0.time - 0.35 && time < $0.time + $0.duration + 0.3
            }) { continue }
            if let last = marks.last, time - last.time < 0.6 { continue }
            var mark = TraceMark(
                time: time, kind: .tap,
                points: [CGPoint(x: wx / wSum, y: wy / wSum)],
                color: color, size: size)
            mark.isAuto = true
            marks.append(mark)
            if marks.count >= 40 { break }
        }
        return marks
    }
}
