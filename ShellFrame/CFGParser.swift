import Foundation
import CoreFoundation
import CoreGraphics

/// 越狱套壳素材 cfg 解析器。
///
/// 不同作者的 cfg 写法不统一，这里尽量兼容常见格式：
/// - key=value / key: value（含 [section] 分节、中文键名）
/// - JSON / plist
/// - 纯数字序列：x y w h / 画布宽 画布高 x y w h [圆角]
/// - 0~1 的归一化坐标
/// - cfg 里 png 尺寸写错时，按实际 PNG 尺寸等比自动修复
/// 解析不出来时返回 nil，上层改用透明挖孔自动识别。
enum CFGParser {

    static func parse(data: Data, imageSize: CGSize) -> FrameConfig? {
        let pairs = keyValuePairs(from: data)
        if let config = config(from: pairs, imageSize: imageSize) {
            return config
        }
        // 纯数字序列兜底
        if let text = decodeText(data) {
            let numbers = extractNumbers(text)
            if let config = config(fromNumbers: numbers, imageSize: imageSize) {
                return config
            }
        }
        return nil
    }

    // MARK: - 文本解码

    static func decodeText(_ data: Data) -> String? {
        if let s = String(data: data, encoding: .utf8) { return s }
        let gbEncoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        return String(data: data, encoding: gbEncoding)
    }

    // MARK: - 键值提取

    /// 返回归一化键名（小写、去 _- 空格，可带 section 前缀）到数值的映射。
    private static func keyValuePairs(from data: Data) -> [String: Double] {
        var result: [String: Double] = [:]

        // JSON
        if let obj = try? JSONSerialization.jsonObject(with: data) {
            flatten(obj, prefix: "", into: &result)
            if !result.isEmpty { return result }
        }
        // plist
        if let obj = try? PropertyListSerialization.propertyList(from: data, format: nil) {
            flatten(obj, prefix: "", into: &result)
            if !result.isEmpty { return result }
        }
        // key=value 文本
        guard let text = decodeText(data) else { return result }
        var section = ""
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            // 去注释
            for marker in ["//", "#", ";"] {
                if let range = line.range(of: marker), !line.contains("=") || range.lowerBound < (line.range(of: "=")?.lowerBound ?? line.endIndex) {
                    line = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                }
            }
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = normalize(String(line.dropFirst().dropLast()))
                continue
            }
            // key = value / key: value / key value
            let parts = line.split(whereSeparator: { $0 == "=" || $0 == ":" })
            if parts.count >= 2 {
                let key = normalize(String(parts[0]))
                if let value = firstNumber(in: String(parts[1])) {
                    if !section.isEmpty { result[section + "." + key] = value }
                    if result[key] == nil { result[key] = value }
                }
            }
        }
        return result
    }

    private static func flatten(_ obj: Any, prefix: String, into result: inout [String: Double]) {
        if let dict = obj as? [String: Any] {
            for (key, value) in dict {
                let normalized = normalize(key)
                let full = prefix.isEmpty ? normalized : prefix + "." + normalized
                if let number = value as? NSNumber {
                    result[full] = number.doubleValue
                    if result[normalized] == nil { result[normalized] = number.doubleValue }
                } else if let string = value as? String, let number = firstNumber(in: string) {
                    result[full] = number
                    if result[normalized] == nil { result[normalized] = number }
                } else {
                    flatten(value, prefix: full, into: &result)
                }
            }
        } else if let array = obj as? [Any] {
            for (index, value) in array.enumerated() {
                flatten(value, prefix: prefix + ".\(index)", into: &result)
            }
        }
    }

    private static func normalize(_ key: String) -> String {
        key.lowercased()
            .filter { !$0.isWhitespace && $0 != "_" && $0 != "-" }
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }

    private static func firstNumber(in text: String) -> Double? {
        extractNumbers(text).first
    }

    private static func extractNumbers(_ text: String) -> [Double] {
        var numbers: [Double] = []
        var current = ""
        var hasDigit = false
        func flush() {
            if hasDigit, let value = Double(current) { numbers.append(value) }
            current = ""
            hasDigit = false
        }
        for ch in text {
            if ch.isNumber {
                current.append(ch)
                hasDigit = true
            } else if ch == ".", hasDigit, !current.contains(".") {
                current.append(ch)
            } else if ch == "-", current.isEmpty {
                current.append(ch)
            } else {
                flush()
            }
        }
        flush()
        return numbers
    }

    // MARK: - 键名映射

    private static func config(from pairs: [String: Double], imageSize: CGSize) -> FrameConfig? {
        guard !pairs.isEmpty else { return nil }

        func pick(_ keys: [String]) -> Double? {
            for key in keys {
                if let value = pairs[key] { return value }
            }
            // 分节键兜底：screen.x / frame.width 之类
            for key in keys {
                for (fullKey, value) in pairs where fullKey.hasSuffix("." + key) {
                    return value
                }
            }
            return nil
        }

        let explicitCanvasW = pick(["templatewidth", "canvaswidth", "imagewidth", "pngwidth", "framewidth",
                                    "totalwidth", "画布宽", "图片宽", "素材宽", "frame.w", "canvas.w", "image.w",
                                     "frame.width", "canvas.width", "image.width"])
        let explicitCanvasH = pick(["templateheight", "canvasheight", "imageheight", "pngheight", "frameheight",
                                    "totalheight", "画布高", "图片高", "素材高", "frame.h", "canvas.h", "image.h",
                                     "frame.height", "canvas.height", "image.height"])
        let explicitScreenW = pick(["screenwidth", "screenw", "displaywidth", "屏幕宽", "screen.w", "display.w", "screen.width", "display.width"])
        let explicitScreenH = pick(["screenheight", "screenh", "displayheight", "屏幕高", "screen.h", "display.h", "screen.height", "display.height"])
        let genericW = pick(["width", "w", "宽", "宽度"])
        let genericH = pick(["height", "h", "高", "高度"])

        var cornerOrigin: (Double, Double)?
        var quadCorners: [Double]?
        var canvasW = explicitCanvasW
        var canvasH = explicitCanvasH
        var screenW = explicitScreenW
        var screenH = explicitScreenH

        // 通用 width/height 的归属：已有屏幕尺寸时它是画布，否则有 x/y 时它是屏幕
        if genericW != nil || genericH != nil {
            if screenW != nil || screenH != nil {
                if canvasW == nil { canvasW = genericW }
                if canvasH == nil { canvasH = genericH }
            } else if canvasW != nil || canvasH != nil {
                screenW = genericW
                screenH = genericH
            } else {
                // 只有 width/height：优先当屏幕尺寸，画布用 PNG 实际尺寸
                screenW = genericW
                screenH = genericH
            }
        }

        // 四角坐标写法（越狱素材常见）：left_top / right_top / left_bottom / right_bottom
        // 注意 x、y 可能分别按 template_width / template_height 归一化，
        // 后面的等比修复会按横纵轴分别缩放，正好处理这种情况。
        if let ltX = pick(["lefttopx"]), let ltY = pick(["lefttopy"]) {
            let rtX = pick(["righttopx"]) ?? pick(["rightbottomx"])
            let lbY = pick(["leftbottomy"]) ?? pick(["rightbottomy"])
            if let rtX, let lbY, rtX > ltX, lbY > ltY {
                if screenW == nil { screenW = rtX - ltX }
                if screenH == nil { screenH = lbY - ltY }
            }
            // x/y 在下面赋值，这里先存入待用变量
            cornerOrigin = (ltX, ltY)
            if let rtX = pick(["righttopx"]), let rtY = pick(["righttopy"]),
               let rbX = pick(["rightbottomx"]), let rbY = pick(["rightbottomy"]),
               let lbX = pick(["leftbottomx"]), let lbY = pick(["leftbottomy"]) {
                quadCorners = [ltX, ltY, rtX, rtY, rbX, rbY, lbX, lbY]
            }
        }

        var x = pick(["screenx", "x", "left", "offsetx", "insetleft", "paddingleft",
                      "marginleft", "屏幕x", "左边距", "screen.x"])
        var y = pick(["screeny", "y", "top", "offsety", "insettop", "paddingtop",
                      "margintop", "屏幕y", "上边距", "screen.y"])
        if x == nil, let cornerOrigin { x = cornerOrigin.0 }
        if y == nil, let cornerOrigin { y = cornerOrigin.1 }
        let right = pick(["insetright", "paddingright", "marginright", "右边距", "right"])
        let bottom = pick(["insetbottom", "paddingbottom", "marginbottom", "下边距", "bottom"])
        var radius = pick(["cornerradius", "radius", "screenradius", "圆角", "圆角半径"]) ?? 0

        let cw = canvasW ?? Double(imageSize.width)
        let ch = canvasH ?? Double(imageSize.height)

        if screenW == nil, let xValue = x, let rightValue = right {
            screenW = rightValue > cw * 0.5 ? rightValue - xValue : cw - xValue - rightValue
        }
        if screenH == nil, let yValue = y, let bottomValue = bottom {
            screenH = bottomValue > ch * 0.5 ? bottomValue - yValue : ch - yValue - bottomValue
        }
        // 只有屏幕尺寸没坐标：居中
        if x == nil, let sw = screenW { x = (cw - sw) / 2 }
        if y == nil, let sh = screenH { y = (ch - sh) / 2 }

        guard let sx = x, let sy = y, let sw = screenW, let sh = screenH else {
            return nil
        }

        var config = FrameConfig(
            canvasWidth: cw, canvasHeight: ch,
            screenX: sx, screenY: sy,
            screenWidth: sw, screenHeight: sh,
            cornerRadius: radius
        )

        // 归一化坐标（0~1）
        if sw <= 1.5 && sh <= 1.5 && sx <= 1.5 && sy <= 1.5 && (explicitCanvasW == nil || cw <= 1.5) {
            config = FrameConfig(
                canvasWidth: Double(imageSize.width),
                canvasHeight: Double(imageSize.height),
                screenX: sx * Double(imageSize.width),
                screenY: sy * Double(imageSize.height),
                screenWidth: sw * Double(imageSize.width),
                screenHeight: sh * Double(imageSize.height),
                cornerRadius: radius > 0 ? radius * Double(imageSize.width) : sw * Double(imageSize.width) * 0.135
            )
            return config.isValid ? config : nil
        }

        // cfg 尺寸与 PNG 实际尺寸不一致：等比修复到 PNG 尺寸
        if abs(cw - Double(imageSize.width)) > 2 || abs(ch - Double(imageSize.height)) > 2 {
            let factorX = Double(imageSize.width) / cw
            let factorY = Double(imageSize.height) / ch
            config = FrameConfig(
                canvasWidth: Double(imageSize.width),
                canvasHeight: Double(imageSize.height),
                screenX: sx * factorX,
                screenY: sy * factorY,
                screenWidth: sw * factorX,
                screenHeight: sh * factorY,
                cornerRadius: radius * factorX
            )
            radius = config.cornerRadius
            _ = radius
        }

        if config.cornerRadius <= 0 {
            config.cornerRadius = config.screenWidth * 0.135
        }
        // 四角坐标跟随同样的横纵轴缩放；明显倾斜时保留做透视贴合
        if let quadCorners, quadCorners.count == 8 {
            let fx = Double(imageSize.width) / cw
            let fy = Double(imageSize.height) / ch
            let q = quadCorners.enumerated().map { $0.offset % 2 == 0 ? $0.element * fx : $0.element * fy }
            let tilt = max(abs(q[1] - q[3]), abs(q[7] - q[5]),
                           abs(q[0] - q[6]), abs(q[2] - q[4]))
            if tilt > config.screenWidth * 0.01 {
                config.quad = q
                // 屏幕区改成四角外框，方便预览与微调
                config.screenX = min(q[0], q[2], q[4], q[6])
                config.screenY = min(q[1], q[3], q[5], q[7])
                config.screenWidth = max(q[0], q[2], q[4], q[6]) - config.screenX
                config.screenHeight = max(q[1], q[3], q[5], q[7]) - config.screenY
            }
        }
        return config.isValid ? config : nil
    }

    private static func config(fromNumbers numbers: [Double], imageSize: CGSize) -> FrameConfig? {
        let iw = Double(imageSize.width)
        let ih = Double(imageSize.height)
        var config: FrameConfig?
        switch numbers.count {
        case 4: // x y w h
            config = FrameConfig(canvasWidth: iw, canvasHeight: ih,
                                 screenX: numbers[0], screenY: numbers[1],
                                 screenWidth: numbers[2], screenHeight: numbers[3],
                                 cornerRadius: numbers[2] * 0.135)
        case 6, 7: // 画布宽 画布高 x y w h [圆角]
            let factorX = iw / numbers[0]
            let factorY = ih / numbers[1]
            config = FrameConfig(canvasWidth: iw, canvasHeight: ih,
                                 screenX: numbers[2] * factorX, screenY: numbers[3] * factorY,
                                 screenWidth: numbers[4] * factorX, screenHeight: numbers[5] * factorY,
                                 cornerRadius: numbers.count == 7 ? numbers[6] * factorX : numbers[4] * factorX * 0.135)
        default:
            config = nil
        }
        guard let result = config, result.isValid else { return nil }
        return result
    }
}
