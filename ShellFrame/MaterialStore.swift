import Foundation
import UIKit

/// 素材库：导入（zip / png+cfg 成对 / 单 png）、持久化、内置壳生成、透明挖孔识别。
@MainActor
final class MaterialStore: ObservableObject {
    @Published private(set) var materials: [FrameMaterial] = []
    @Published var selectedID: UUID?

    private var imageCache: [UUID: UIImage] = [:]

    private var framesDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Frames", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var indexURL: URL { framesDirectory.appendingPathComponent("index.json") }

    var selected: FrameMaterial? {
        materials.first { $0.id == selectedID } ?? materials.first
    }

    init() {
        load()
        ensureBuiltIns()
        if selectedID == nil { selectedID = materials.first?.id }
    }

    // MARK: - 图片读取

    func image(for material: FrameMaterial) -> UIImage? {
        if let cached = imageCache[material.id] { return cached }
        let url = framesDirectory.appendingPathComponent(material.fileName)
        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        imageCache[material.id] = image
        return image
    }

    // MARK: - 导入

    /// 导入用户选中的文件：zip 素材包、png+cfg 成对文件、单个 png 均可，一次可选多个。
    /// 返回给用户看的结果说明。
    func importFiles(urls: [URL]) -> String {
        var pngs: [String: (name: String, data: Data)] = [:] // stem -> 文件
        var cfgs: [String: Data] = [:]
        var errors: [String] = []

        func collect(name: String, data: Data) {
            let ext = (name as NSString).pathExtension.lowercased()
            let stem = ((name as NSString).deletingPathExtension).lowercased()
            switch ext {
            case "png", "jpg", "jpeg", "heic", "webp":
                pngs[stem] = (name: (name as NSString).deletingPathExtension, data: data)
            case "cfg", "json", "plist", "txt", "ini":
                cfgs[stem] = data
            default:
                break
            }
        }

        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                errors.append("\(url.lastPathComponent) 读取失败")
                continue
            }
            if url.pathExtension.lowercased() == "zip" {
                do {
                    for entry in try ZipReader.entries(in: data) {
                        collect(name: entry.name, data: entry.data)
                    }
                } catch {
                    errors.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            } else {
                collect(name: url.lastPathComponent, data: data)
            }
        }

        // 只有一个 png 和一个 cfg 时，哪怕名字对不上也当成一套
        if pngs.count == 1, cfgs.count == 1,
           let pngStem = pngs.keys.first, let cfgStem = cfgs.keys.first,
           pngStem != cfgStem, let cfgData = cfgs[cfgStem] {
            cfgs[pngStem] = cfgData
            cfgs[cfgStem] = nil
        }

        var imported: [String] = []
        var autoDetected: [String] = []
        for (stem, png) in pngs.sorted(by: { $0.key < $1.key }) {
            guard let image = UIImage(data: png.data),
                  let cgImage = image.cgImage else {
                errors.append("\(png.name) 不是有效图片")
                continue
            }
            let pixelSize = CGSize(width: cgImage.width, height: cgImage.height)
            var config: FrameConfig?
            if let cfgData = cfgs[stem] {
                config = CFGParser.parse(data: cfgData, imageSize: pixelSize)
            }
            if config == nil {
                // 没 cfg 或 cfg 解析失败：按 PNG 透明挖孔自动识别屏幕区域
                config = Self.detectScreenConfig(image: image)
                autoDetected.append(png.name)
            }
            guard let finalConfig = config else {
                errors.append("\(png.name) 无法确定屏幕区域")
                continue
            }
            // 有些素材屏幕区是白屏而不是透明挖孔（如手握场景图），
            // 导入时把屏幕区挖成透明，否则合成时白屏会盖住截图。
            let storedImage = Self.punchScreenHoleIfOpaque(image: image, config: finalConfig)
            // 统一存成 PNG（保留透明通道）
            guard let pngData = storedImage.pngData() else {
                errors.append("\(png.name) 转换 PNG 失败")
                continue
            }
            if saveMaterial(name: png.name, pngData: pngData, config: finalConfig) {
                imported.append(png.name)
            } else {
                errors.append("\(png.name) 保存失败")
            }
        }

        let orphanCfgs = cfgs.keys.filter { pngs[$0] == nil }
        var message = ""
        if imported.isEmpty {
            message = "没有导入成功。请选择 png+cfg 成对文件、单个 png，或包含它们的 zip 压缩包。"
        } else {
            message = "成功导入 \(imported.count) 套素材：\(imported.joined(separator: "、"))。"
            if !autoDetected.isEmpty {
                message += "\n其中 \(autoDetected.joined(separator: "、")) 没有可用 cfg，已按透明挖孔自动识别屏幕区域，可在素材库里微调。"
            }
        }
        if !orphanCfgs.isEmpty {
            message += "\n有 \(orphanCfgs.count) 个 cfg 没找到同名 png，已忽略。"
        }
        if !errors.isEmpty {
            message += "\n" + errors.joined(separator: "\n")
        }
        return message
    }

    @discardableResult
    private func saveMaterial(name: String, pngData: Data, config: FrameConfig) -> Bool {
        let safeName = name.replacingOccurrences(of: "/", with: "-")
        let fileName = safeName + ".png"
        let url = framesDirectory.appendingPathComponent(fileName)
        do {
            try pngData.write(to: url, options: .atomic)
        } catch {
            return false
        }
        if let index = materials.firstIndex(where: { $0.name == safeName && !$0.isBuiltIn }) {
            materials[index].config = config
            materials[index].fileName = fileName
            imageCache[materials[index].id] = nil
            selectedID = materials[index].id
        } else {
            let material = FrameMaterial(
                id: UUID(), name: safeName, fileName: fileName,
                config: config, isBuiltIn: false
            )
            materials.append(material)
            selectedID = material.id
        }
        persist()
        return true
    }

    func delete(_ material: FrameMaterial) {
        guard !material.isBuiltIn else { return }
        try? FileManager.default.removeItem(
            at: framesDirectory.appendingPathComponent(material.fileName)
        )
        materials.removeAll { $0.id == material.id }
        imageCache[material.id] = nil
        if selectedID == material.id { selectedID = materials.first?.id }
        persist()
    }

    func updateConfig(_ material: FrameMaterial, config: FrameConfig) {
        guard let index = materials.firstIndex(where: { $0.id == material.id }) else { return }
        materials[index].config = config
        persist()
    }

    /// 把一套素材导出为 png+cfg 的 zip，可再分享给越狱设备或其他人导入。
    func exportZip(for material: FrameMaterial) -> URL? {
        let pngURL = framesDirectory.appendingPathComponent(material.fileName)
        guard let pngData = try? Data(contentsOf: pngURL) else { return nil }
        let zipData = ZipWriter.makeZip(files: [
            (name: material.name + ".png", data: pngData),
            (name: material.name + ".cfg", data: Data(material.config.cfgText.utf8)),
        ])
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(material.name + ".zip")
        do {
            try zipData.write(to: outURL, options: .atomic)
            return outURL
        } catch {
            return nil
        }
    }

    // MARK: - 持久化

    private func persist() {
        if let data = try? JSONEncoder().encode(materials) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([FrameMaterial].self, from: data)
        else { return }
        // 只保留文件还在的素材
        materials = decoded.filter {
            FileManager.default.fileExists(
                atPath: framesDirectory.appendingPathComponent($0.fileName).path
            )
        }
    }

    // MARK: - 内置壳

    private func ensureBuiltIns() {
        let builtIns: [(name: String, body: UIColor)] = [
            ("内置·黑钛", UIColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 1)),
            ("内置·白钛", UIColor(red: 0.92, green: 0.92, blue: 0.94, alpha: 1)),
            ("内置·原色钛", UIColor(red: 0.72, green: 0.68, blue: 0.62, alpha: 1)),
        ]
        for builtIn in builtIns where !materials.contains(where: { $0.name == builtIn.name }) {
            let (image, config) = Self.makeBuiltInFrame(bodyColor: builtIn.body)
            guard let pngData = image.pngData() else { continue }
            let fileName = builtIn.name + ".png"
            let url = framesDirectory.appendingPathComponent(fileName)
            guard (try? pngData.write(to: url, options: .atomic)) != nil else { continue }
            materials.insert(
                FrameMaterial(id: UUID(), name: builtIn.name, fileName: fileName,
                              config: config, isBuiltIn: true),
                at: 0
            )
        }
        persist()
    }

    /// 程序绘制的 iPhone 风格外壳：画布 1440×3000，屏幕区 1320×2868（iPhone Pro Max 截图尺寸）。
    static func makeBuiltInFrame(bodyColor: UIColor) -> (UIImage, FrameConfig) {
        let canvas = CGSize(width: 1440, height: 3000)
        let screenRect = CGRect(x: 60, y: 66, width: 1320, height: 2868)
        let config = FrameConfig(
            canvasWidth: canvas.width, canvasHeight: canvas.height,
            screenX: screenRect.minX, screenY: screenRect.minY,
            screenWidth: screenRect.width, screenHeight: screenRect.height,
            cornerRadius: 170
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: canvas, format: format)
        let image = renderer.image { context in
            let cg = context.cgContext
            // 侧边按键
            bodyColor.setFill()
            for rect in [
                CGRect(x: 8, y: 620, width: 14, height: 110),
                CGRect(x: 8, y: 780, width: 14, height: 190),
                CGRect(x: 8, y: 1000, width: 14, height: 190),
                CGRect(x: canvas.width - 22, y: 820, width: 14, height: 300),
            ] {
                UIBezierPath(roundedRect: rect, cornerRadius: 6).fill()
            }
            // 机身
            let bodyRect = CGRect(x: 20, y: 20, width: canvas.width - 40, height: canvas.height - 40)
            bodyColor.setFill()
            UIBezierPath(roundedRect: bodyRect, cornerRadius: 210).fill()
            // 黑色边框（屏幕黑边）
            let bezelRect = CGRect(x: 44, y: 50, width: canvas.width - 88, height: canvas.height - 100)
            UIColor.black.setFill()
            UIBezierPath(roundedRect: bezelRect, cornerRadius: 186).fill()
            // 挖空屏幕区
            cg.setBlendMode(.clear)
            UIBezierPath(roundedRect: screenRect, cornerRadius: 170).fill()
            cg.setBlendMode(.normal)
            // 内描边，增加质感
            UIColor.white.withAlphaComponent(0.18).setStroke()
            let stroke = UIBezierPath(roundedRect: bodyRect.insetBy(dx: 2, dy: 2), cornerRadius: 208)
            stroke.lineWidth = 3
            stroke.stroke()
        }
        return (image, config)
    }

    /// 屏幕区中心不透明时，把屏幕圆角区清成透明；已是透明挖孔则原样返回。
    static func punchScreenHoleIfOpaque(image: UIImage, config: FrameConfig) -> UIImage {
        guard let cgImage = image.cgImage else { return image }
        let pixelSize = CGSize(width: cgImage.width, height: cgImage.height)
        // 采样屏幕区中心像素的 alpha
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let context = CGContext(
            data: &pixel, width: 1, height: 1,
            bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        let centerX = config.screenX + config.screenWidth / 2
        let centerY = config.screenY + config.screenHeight / 2
        // 把中心点画到 1x1 上下文：CG 坐标原点在左下，Y 需翻转
        context.draw(cgImage, in: CGRect(
            x: -centerX, y: -(pixelSize.height - centerY),
            width: pixelSize.width, height: pixelSize.height
        ))
        guard pixel[3] > 200 else { return image } // 已透明，不用挖

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: pixelSize, format: format)
        return renderer.image { rendererContext in
            image.draw(in: CGRect(origin: .zero, size: pixelSize))
            rendererContext.cgContext.setBlendMode(.clear)
            UIBezierPath(
                roundedRect: config.screenRect, cornerRadius: config.cornerRadius
            ).fill()
        }
    }

    // MARK: - 透明挖孔识别

    /// 找 PNG 里被机身包围的透明区域（屏幕挖孔），排除画布边缘的透明区。
    static func detectScreenConfig(image: UIImage) -> FrameConfig? {
        guard let cgImage = image.cgImage else { return nil }
        let pixelWidth = cgImage.width
        let pixelHeight = cgImage.height
        guard pixelWidth > 10, pixelHeight > 10 else { return nil }

        // 缩小采样加速，最高约 400px 宽
        let sampleWidth = min(400, pixelWidth)
        let sampleHeight = max(1, Int(Double(pixelHeight) * Double(sampleWidth) / Double(pixelWidth)))
        var pixels = [UInt8](repeating: 0, count: sampleWidth * sampleHeight * 4)
        guard let context = CGContext(
            data: &pixels, width: sampleWidth, height: sampleHeight,
            bitsPerComponent: 8, bytesPerRow: sampleWidth * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight))

        func isTransparent(_ x: Int, _ y: Int) -> Bool {
            pixels[(y * sampleWidth + x) * 4 + 3] < 16
        }

        // 从边缘洪泛标记外部透明区
        var exterior = [Bool](repeating: false, count: sampleWidth * sampleHeight)
        var stack: [(Int, Int)] = []
        for x in 0..<sampleWidth {
            stack.append((x, 0))
            stack.append((x, sampleHeight - 1))
        }
        for y in 0..<sampleHeight {
            stack.append((0, y))
            stack.append((sampleWidth - 1, y))
        }
        while let (x, y) = stack.popLast() {
            guard x >= 0, x < sampleWidth, y >= 0, y < sampleHeight else { continue }
            let index = y * sampleWidth + x
            if exterior[index] || !isTransparent(x, y) { continue }
            exterior[index] = true
            stack.append((x + 1, y))
            stack.append((x - 1, y))
            stack.append((x, y + 1))
            stack.append((x, y - 1))
        }

        // 剩余透明像素即屏幕挖孔，求包围盒
        var minX = sampleWidth, minY = sampleHeight, maxX = -1, maxY = -1
        for y in 0..<sampleHeight {
            for x in 0..<sampleWidth {
                let index = y * sampleWidth + x
                if isTransparent(x, y) && !exterior[index] {
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }

        let fallback = FrameConfig(
            canvasWidth: Double(pixelWidth), canvasHeight: Double(pixelHeight),
            screenX: Double(pixelWidth) * 0.045, screenY: Double(pixelHeight) * 0.022,
            screenWidth: Double(pixelWidth) * 0.91, screenHeight: Double(pixelHeight) * 0.956,
            cornerRadius: Double(pixelWidth) * 0.12
        )
        guard maxX > minX, maxY > minY else { return fallback }

        let scaleX = Double(pixelWidth) / Double(sampleWidth)
        let scaleY = Double(pixelHeight) / Double(sampleHeight)
        // 位图内存第一行即图片顶部，y 直接对应图片坐标
        let screenX = Double(minX) * scaleX
        let screenWidth = Double(maxX - minX + 1) * scaleX
        let screenHeight = Double(maxY - minY + 1) * scaleY
        let screenY = Double(minY) * scaleY

        let config = FrameConfig(
            canvasWidth: Double(pixelWidth), canvasHeight: Double(pixelHeight),
            screenX: screenX, screenY: screenY,
            screenWidth: screenWidth, screenHeight: screenHeight,
            cornerRadius: screenWidth * 0.135
        )
        // 挖孔太小多半识别错了（比如只有灵动岛透明），退回默认边距
        guard config.isValid,
              screenWidth > Double(pixelWidth) * 0.5,
              screenHeight > Double(pixelHeight) * 0.5
        else { return fallback }
        return config
    }
}
