import Foundation
import UIKit
import ImageIO

/// 素材库：导入（zip / png+cfg 成对 / 单 png）、持久化、内置壳生成、透明挖孔识别。
@MainActor
final class MaterialStore: ObservableObject {
    @Published private(set) var materials: [FrameMaterial] = []
    @Published var selectedID: UUID?
    @Published private(set) var isImporting = false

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
        // 降采样解码：素材 PNG 可能几千像素，多套全尺寸图常驻内存
        // 会挤占视频导出的内存预算。1800 长边足够预览与导出。
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1800,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as [CFString: Any] as CFDictionary) else {
            guard let image = UIImage(contentsOfFile: url.path) else { return nil }
            imageCache[material.id] = image
            return image
        }
        let image = UIImage(cgImage: cg)
        imageCache[material.id] = image
        return image
    }

    // MARK: - 导入

    /// 导入用户选中的文件：zip 素材包（可达几百 MB）、png+cfg 成对文件、单个 png 均可。
    /// 后台逐套处理并显示进度，不卡界面；zip 分两遍读，不把整个包载入内存。
    func importFiles(urls: [URL]) async -> String {
        isImporting = true
        ImportProgress.shared.text = "正在准备导入…"
        defer { isImporting = false; ImportProgress.shared.text = "" }

        let framesDir = framesDirectory
        let outcome = await Task.detached(priority: .userInitiated) { () -> ImportOutcome in
            var outcome = ImportOutcome()
            var cfgs: [String: Data] = [:]
            var directImages: [(stem: String, name: String, data: Data)] = []
            var zipURLs: [URL] = []
            var imageTotal = 0

            func sniffKind(name: String, data: Data) -> String? {
                let ext = (name as NSString).pathExtension.lowercased()
                if ["png", "jpg", "jpeg", "heic", "webp"].contains(ext) { return "image" }
                if ["cfg", "json", "plist", "txt", "ini"].contains(ext) { return "cfg" }
                let head = [UInt8](data.prefix(8))
                if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image" }
                if head.starts(with: [0xFF, 0xD8]) { return "image" }
                if let text = String(data: data.prefix(4096), encoding: .utf8),
                   text.contains("=") || text.contains("{") || text.contains(":") {
                    return "cfg"
                }
                return nil
            }
            func stemOf(_ name: String) -> String {
                let ext = (name as NSString).pathExtension
                return (ext.isEmpty ? name : (name as NSString).deletingPathExtension).lowercased()
            }
            func displayName(_ name: String) -> String {
                let ext = (name as NSString).pathExtension
                return ext.isEmpty ? name : (name as NSString).deletingPathExtension
            }

            // 第一遍：收集 cfg（很小），统计图片数量；zip 里的图片数据先不留
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if url.pathExtension.lowercased() == "zip" {
                    zipURLs.append(url)
                    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                        outcome.errors.append("\(url.lastPathComponent) 读取失败")
                        continue
                    }
                    do {
                        // 第一遍只解压 cfg，图片只计数，避免大包重复解压
                        try ZipReader.forEachEntry(in: data, decompress: { name in
                            ["cfg", "json", "plist", "txt", "ini"].contains(
                                (name as NSString).pathExtension.lowercased())
                        }) { entry in
                            switch sniffKind(name: entry.name, data: entry.data) {
                            case "cfg": cfgs[stemOf(entry.name)] = entry.data
                            case "image": imageTotal += 1
                            default:
                                if ["png", "jpg", "jpeg", "heic", "webp"].contains(
                                    (entry.name as NSString).pathExtension.lowercased()) {
                                    imageTotal += 1
                                }
                            }
                        }
                    } catch {
                        outcome.errors.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                    }
                } else if let data = try? Data(contentsOf: url) {
                    switch sniffKind(name: url.lastPathComponent, data: data) {
                    case "cfg":
                        cfgs[stemOf(url.lastPathComponent)] = data
                    case "image":
                        directImages.append((stemOf(url.lastPathComponent),
                                             displayName(url.lastPathComponent), data))
                        imageTotal += 1
                    default:
                        outcome.errors.append("\(url.lastPathComponent) 不是素材文件，已忽略")
                    }
                } else {
                    outcome.errors.append("\(url.lastPathComponent) 读取失败")
                }
            }

            // 只有一个 png 和一个 cfg 时，哪怕名字对不上也当成一套
            if imageTotal == 1, cfgs.count == 1, let cfgStem = cfgs.keys.first,
               let cfgData = cfgs[cfgStem] {
                let onlyStem = directImages.first?.stem
                if let onlyStem, cfgs[onlyStem] == nil {
                    cfgs[onlyStem] = cfgData
                    cfgs[cfgStem] = nil
                }
            }

            var done = 0
            func process(stem: String, name: String, data: Data) {
                done += 1
                let progress = "正在导入 \(done)/\(imageTotal)：\(name)"
                Task { @MainActor in ImportProgress.shared.text = progress }
                guard let image = UIImage(data: data), let cgImage = image.cgImage else {
                    outcome.errors.append("\(name) 不是有效图片")
                    return
                }
                let pixelSize = CGSize(width: cgImage.width, height: cgImage.height)
                var config: FrameConfig?
                if let cfgData = cfgs[stem] {
                    config = CFGParser.parse(data: cfgData, imageSize: pixelSize)
                }
                if config == nil {
                    config = Self.detectScreenConfig(image: image)
                    outcome.autoDetected.append(name)
                }
                guard let finalConfig = config else {
                    outcome.errors.append("\(name) 无法确定屏幕区域")
                    return
                }
                // 屏幕区不透明（白屏）时挖成透明并重编码；已透明则原样存字节，省时省内存
                let stored = Self.punchScreenHoleIfOpaque(image: image, config: finalConfig)
                let outData = (stored === image) ? data : stored.pngData()
                guard let finalData = outData else {
                    outcome.errors.append("\(name) 转换失败")
                    return
                }
                let safeName = name.replacingOccurrences(of: "/", with: "-")
                let fileName = safeName + ".png"
                do {
                    try finalData.write(to: framesDir.appendingPathComponent(fileName),
                                        options: .atomic)
                    outcome.saved.append((name: safeName, fileName: fileName, config: finalConfig))
                } catch {
                    outcome.errors.append("\(name) 保存失败")
                }
            }

            // 第二遍：逐套处理
            for image in directImages {
                process(stem: image.stem, name: image.name, data: image.data)
            }
            for url in zipURLs {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
                // 单图单 cfg 名字对不上时，把 cfg 对到这张图上
                var singleCfg: Data?
                if imageTotal == 1, cfgs.count == 1 { singleCfg = cfgs.values.first }
                try? ZipReader.forEachEntry(in: data) { entry in
                    guard sniffKind(name: entry.name, data: entry.data) == "image" else { return }
                    let stem = stemOf(entry.name)
                    if cfgs[stem] == nil, let singleCfg { cfgs[stem] = singleCfg }
                    process(stem: stem, name: displayName(entry.name), data: entry.data)
                }
            }
            outcome.orphanCfgCount = cfgs.keys.filter { stem in
                !outcome.saved.contains { $0.name.lowercased() == stem }
            }.count
            return outcome
        }.value

        for saved in outcome.saved {
            if let index = materials.firstIndex(where: { $0.name == saved.name && !$0.isBuiltIn }) {
                materials[index].config = saved.config
                materials[index].fileName = saved.fileName
                imageCache[materials[index].id] = nil
                selectedID = materials[index].id
            } else {
                let material = FrameMaterial(
                    id: UUID(), name: saved.name, fileName: saved.fileName,
                    config: saved.config, isBuiltIn: false
                )
                materials.append(material)
                selectedID = material.id
            }
        }
        if !outcome.saved.isEmpty { persist() }

        var message = ""
        if outcome.saved.isEmpty {
            message = "没有导入成功。请选择 png+cfg 成对文件、单个 png，或包含它们的 zip 压缩包。"
        } else {
            message = "成功导入 \(outcome.saved.count) 套素材。"
            if outcome.saved.count <= 10 {
                message += outcome.saved.map(\.name).joined(separator: "、") + "。"
            }
            if !outcome.autoDetected.isEmpty {
                message += "\n其中 \(outcome.autoDetected.count) 套没有可用 cfg，已自动识别屏幕区域，可在素材库里微调。"
            }
        }
        if outcome.orphanCfgCount > 0 {
            message += "\n有 \(outcome.orphanCfgCount) 个 cfg 没找到同名 png，已忽略。"
        }
        if !outcome.errors.isEmpty {
            message += "\n" + outcome.errors.prefix(10).joined(separator: "\n")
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

    /// 把 App 包内预置的套壳素材种进素材库（只种缺失的，不覆盖用户调整）。
    private func seedBundleMaterials() {
        guard let manifestURL = Bundle.main.url(forResource: "builtin-manifest",
                                                withExtension: "json"),
              let data = try? Data(contentsOf: manifestURL),
              let entries = try? JSONDecoder().decode([BuiltinManifestEntry].self, from: data)
        else { return }
        for entry in entries {
            let base = (entry.file as NSString).deletingPathExtension
            guard let imageURL = Bundle.main.url(forResource: base, withExtension: "png"),
                  let pngData = try? Data(contentsOf: imageURL) else { continue }
            let fileName = entry.name + ".png"
            guard (try? pngData.write(to: framesDirectory.appendingPathComponent(fileName),
                                      options: .atomic)) != nil else { continue }
            if let idx = materials.firstIndex(where: { $0.name == entry.name }) {
                materials[idx].fileName = fileName
                materials[idx].config = FrameConfig(
                    canvasWidth: entry.canvasWidth, canvasHeight: entry.canvasHeight,
                    screenX: entry.screenX, screenY: entry.screenY,
                    screenWidth: entry.screenWidth, screenHeight: entry.screenHeight,
                    cornerRadius: entry.cornerRadius
                )
                continue
            }
            materials.insert(
                FrameMaterial(
                    id: UUID(), name: entry.name, fileName: fileName,
                    config: FrameConfig(
                        canvasWidth: entry.canvasWidth, canvasHeight: entry.canvasHeight,
                        screenX: entry.screenX, screenY: entry.screenY,
                        screenWidth: entry.screenWidth, screenHeight: entry.screenHeight,
                        cornerRadius: entry.cornerRadius
                    ),
                    isBuiltIn: true
                ),
                at: 0
            )
        }
    }

    private func ensureBuiltIns() {
        seedBundleMaterials()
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
    nonisolated static func makeBuiltInFrame(bodyColor: UIColor) -> (UIImage, FrameConfig) {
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
    nonisolated static func punchScreenHoleIfOpaque(image: UIImage, config: FrameConfig) -> UIImage {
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
            // 挖孔向外扩一圈，吃掉素材白屏边缘，避免套壳后露白边
            if let quad = config.quad, quad.count == 8 {
                let cx = (quad[0] + quad[2] + quad[4] + quad[6]) / 4
                let cy = (quad[1] + quad[3] + quad[5] + quad[7]) / 4
                let path = UIBezierPath()
                for i in 0..<4 {
                    let px = cx + (quad[i * 2] - cx) * 1.02
                    let py = cy + (quad[i * 2 + 1] - cy) * 1.02
                    if i == 0 { path.move(to: CGPoint(x: px, y: py)) }
                    else { path.addLine(to: CGPoint(x: px, y: py)) }
                }
                path.close()
                path.fill()
            } else {
                let expand = max(4, config.screenWidth * 0.018)
                UIBezierPath(
                    roundedRect: config.screenRect.insetBy(dx: -expand, dy: -expand),
                    cornerRadius: config.cornerRadius + expand
                ).fill()
            }
        }
    }

    // MARK: - 透明挖孔识别

    /// 找 PNG 里被机身包围的透明区域（屏幕挖孔），排除画布边缘的透明区。
    nonisolated static func detectScreenConfig(image: UIImage) -> FrameConfig? {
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


/// 后台导入的结果（图片已写盘，这里只带元数据）。
struct ImportOutcome {
    var saved: [(name: String, fileName: String, config: FrameConfig)] = []
    var autoDetected: [String] = []
    var errors: [String] = []
    var orphanCfgCount = 0
}

/// 导入进度桥：后台任务写、界面读。
@MainActor
final class ImportProgress: ObservableObject {
    static let shared = ImportProgress()
    @Published var text = ""
}


/// App 包内预置素材清单（用户提供的套壳素材，已预先挖好屏幕透明区）。
struct BuiltinManifestEntry: Decodable {
    var name: String
    var file: String
    var canvasWidth: Double
    var canvasHeight: Double
    var screenX: Double
    var screenY: Double
    var screenWidth: Double
    var screenHeight: Double
    var cornerRadius: Double
}
