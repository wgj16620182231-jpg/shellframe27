import Foundation
import CoreGraphics

/// 一套套壳素材的几何参数，单位均为素材 PNG 的像素坐标。
struct FrameConfig: Codable, Equatable {
    var canvasWidth: Double
    var canvasHeight: Double
    var screenX: Double
    var screenY: Double
    var screenWidth: Double
    var screenHeight: Double
    var cornerRadius: Double
    /// 屏幕四角坐标 [左上x,左上y, 右上x,右上y, 右下x,右下y, 左下x,左下y]，
    /// 手机斜放/透视的素材用它做透视贴合；正放素材为 nil。
    var quad: [Double]?

    var canvasSize: CGSize { CGSize(width: canvasWidth, height: canvasHeight) }
    var screenRect: CGRect {
        CGRect(x: screenX, y: screenY, width: screenWidth, height: screenHeight)
    }

    var isValid: Bool {
        canvasWidth > 10 && canvasHeight > 10
            && screenWidth > 10 && screenHeight > 10
            && screenX >= -canvasWidth * 0.1 && screenY >= -canvasHeight * 0.1
            && screenX + screenWidth <= canvasWidth * 1.1
            && screenY + screenHeight <= canvasHeight * 1.1
    }

    /// 按比例缩放（导出限尺寸、cfg 尺寸写错自动修复时用）。
    func scaled(by factor: Double) -> FrameConfig {
        FrameConfig(
            canvasWidth: canvasWidth * factor,
            canvasHeight: canvasHeight * factor,
            screenX: screenX * factor,
            screenY: screenY * factor,
            screenWidth: screenWidth * factor,
            screenHeight: screenHeight * factor,
            cornerRadius: cornerRadius * factor,
            quad: quad?.map { $0 * factor }
        )
    }

    /// 导出成越狱素材同款的 cfg 文本（key=value）。
    var cfgText: String {
        """
        canvasWidth=\(Int(canvasWidth.rounded()))
        canvasHeight=\(Int(canvasHeight.rounded()))
        screenX=\(Int(screenX.rounded()))
        screenY=\(Int(screenY.rounded()))
        screenWidth=\(Int(screenWidth.rounded()))
        screenHeight=\(Int(screenHeight.rounded()))
        cornerRadius=\(Int(cornerRadius.rounded()))
        """
    }
}

struct FrameMaterial: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    /// 素材 PNG 在 App Documents/Frames 下的文件名。
    var fileName: String
    var config: FrameConfig
    var isBuiltIn: Bool
}

// MARK: - 后期录屏轨迹

/// 轨迹标记类型：点击（扩散圆圈）/ 滑动（轨迹线）。
enum TraceKind: String, Codable, Equatable {
    case tap = "点击"
    case swipe = "滑动"
}

/// 轨迹颜色预设。存 rawValue，导出与预览共用同一套 RGB。
enum TraceColor: String, CaseIterable, Identifiable, Codable, Equatable {
    case red = "红"
    case orange = "橙"
    case yellow = "黄"
    case green = "绿"
    case blue = "蓝"
    case white = "白"

    var id: String { rawValue }

    /// 0~1 的 RGB 分量。
    var rgb: (r: Double, g: Double, b: Double) {
        switch self {
        case .red: return (1.0, 0.23, 0.19)
        case .orange: return (1.0, 0.58, 0.0)
        case .yellow: return (1.0, 0.84, 0.04)
        case .green: return (0.20, 0.84, 0.29)
        case .blue: return (0.04, 0.52, 1.0)
        case .white: return (1.0, 1.0, 1.0)
        }
    }
}

/// 一个后期轨迹标记。
/// points 为归一化坐标（0~1，原点左上），相对原始录屏画面；
/// 导出时再映射到套壳后的屏幕区域（斜放素材走四角透视映射）。
struct TraceMark: Identifiable, Equatable {
    var id = UUID()
    /// 标记出现的视频时间（秒）。
    var time: Double
    var kind: TraceKind
    /// 点击为 1 个点；滑动为手绘路径点列。
    var points: [CGPoint]
    var color: TraceColor = .red
    /// 标记大小，相对画布宽度的比例（0.02~0.09）。
    var size: Double = 0.045

    /// 动画持续秒数：点击扩散 0.7 秒，滑动轨迹渐显 0.9 秒。
    var duration: Double { kind == .tap ? 0.7 : 0.9 }
}

enum BackgroundChoice: String, CaseIterable, Identifiable {
    case transparent = "透明"
    case white = "白色"
    case black = "黑色"
    case custom = "自选颜色"
    var id: String { rawValue }
}
