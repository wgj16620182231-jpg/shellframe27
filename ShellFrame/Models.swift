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

enum BackgroundChoice: String, CaseIterable, Identifiable {
    case transparent = "透明"
    case white = "白色"
    case black = "黑色"
    case custom = "自选颜色"
    var id: String { rawValue }
}
