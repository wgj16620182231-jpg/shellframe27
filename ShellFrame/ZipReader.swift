import Foundation
import Compression

/// 极简 ZIP 读取器：只支持素材包用到的 store / deflate 两种压缩方式，
/// 不依赖任何第三方库。带 zip 炸弹与路径穿越防护。
enum ZipReader {
    struct Entry {
        var name: String
        var data: Data
    }

    enum ZipError: LocalizedError {
        case notZip, unsupported, tooLarge, corrupt
        var errorDescription: String? {
            switch self {
            case .notZip: return "不是有效的 zip 压缩包"
            case .unsupported: return "压缩包里有不支持的压缩方式或加密文件"
            case .tooLarge: return "压缩包解压后过大，已拒绝导入"
            case .corrupt: return "压缩包已损坏"
            }
        }
    }

    static func entries(in data: Data) throws -> [Entry] {
        var all: [Entry] = []
        try forEachEntry(in: data) { all.append($0) }
        return all
    }

    /// 逐个条目回调，避免把整个素材包（可能几百 MB）全部载入内存。
    static func forEachEntry(in data: Data,
                             decompress: (String) -> Bool = { _ in true },
                             _ handler: (Entry) -> Void) throws {
        let bytes = [UInt8](data)
        guard bytes.count > 22 else { throw ZipError.notZip }

        func u16(_ offset: Int) -> Int {
            Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
        }
        func u32(_ offset: Int) -> Int {
            Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
                | (Int(bytes[offset + 2]) << 16) | (Int(bytes[offset + 3]) << 24)
        }

        // 找 End Of Central Directory 记录
        var eocd = -1
        let searchStart = max(0, bytes.count - 65_557)
        var i = bytes.count - 22
        while i >= searchStart {
            if u32(i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw ZipError.notZip }

        let entryCount = u16(eocd + 10)
        var offset = u32(eocd + 16)
        guard entryCount <= 5000 else { throw ZipError.tooLarge }

        var totalUncompressed = 0

        for _ in 0..<entryCount {
            guard offset + 46 <= bytes.count, u32(offset) == 0x0201_4b50 else {
                throw ZipError.corrupt
            }
            let flags = u16(offset + 8)
            let method = u16(offset + 10)
            let compressedSize = u32(offset + 20)
            let uncompressedSize = u32(offset + 24)
            let nameLength = u16(offset + 28)
            let extraLength = u16(offset + 30)
            let commentLength = u16(offset + 32)
            let localOffset = u32(offset + 42)

            guard offset + 46 + nameLength <= bytes.count else { throw ZipError.corrupt }
            let nameBytes = Array(bytes[(offset + 46)..<(offset + 46 + nameLength)])
            let rawName = String(bytes: nameBytes, encoding: .utf8)
                ?? String(bytes: nameBytes, encoding: .isoLatin1) ?? ""
            // 只取文件名，丢弃目录部分，防路径穿越
            let name = (rawName as NSString).lastPathComponent

            offset += 46 + nameLength + extraLength + commentLength

            if name.isEmpty || rawName.hasSuffix("/") { continue }
            if flags & 0x1 != 0 { throw ZipError.unsupported } // 加密条目

            totalUncompressed += uncompressedSize
            guard totalUncompressed <= 4 * 1024 * 1024 * 1024 else { throw ZipError.tooLarge }

            // 本地文件头
            guard localOffset + 30 <= bytes.count, u32(localOffset) == 0x0403_4b50 else {
                throw ZipError.corrupt
            }
            let localNameLength = u16(localOffset + 26)
            let localExtraLength = u16(localOffset + 28)
            let dataStart = localOffset + 30 + localNameLength + localExtraLength
            guard dataStart + compressedSize <= bytes.count else { throw ZipError.corrupt }
            let compressed = Array(bytes[dataStart..<(dataStart + compressedSize)])

            guard decompress(name) else {
                handler(Entry(name: name, data: Data()))
                continue
            }
            let entryData: Data
            switch method {
            case 0: // store
                entryData = Data(compressed)
            case 8: // deflate
                entryData = try inflate(compressed, expectedSize: uncompressedSize)
            default:
                throw ZipError.unsupported
            }
            handler(Entry(name: name, data: entryData))
        }
    }

    private static func inflate(_ compressed: [UInt8], expectedSize: Int) throws -> Data {
        guard expectedSize > 0, !compressed.isEmpty else { throw ZipError.corrupt }
        var output = [UInt8](repeating: 0, count: expectedSize)
        let written = compressed.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                compression_decode_buffer(
                    dst.baseAddress!, expectedSize,
                    src.baseAddress!, compressed.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written == expectedSize else { throw ZipError.corrupt }
        return Data(output)
    }
}

/// 极简 ZIP 写出器（store 方式），用于把一套素材导出成 png+cfg 压缩包。
enum ZipWriter {
    static func makeZip(files: [(name: String, data: Data)]) -> Data {
        var out = Data()
        var central = Data()

        func append16(_ value: Int, to data: inout Data) {
            data.append(UInt8(value & 0xff))
            data.append(UInt8((value >> 8) & 0xff))
        }
        func append32(_ value: UInt32, to data: inout Data) {
            for shift in [0, 8, 16, 24] {
                data.append(UInt8((value >> UInt32(shift)) & 0xff))
            }
        }

        for file in files {
            let nameBytes = [UInt8](file.name.utf8)
            let crc = crc32([UInt8](file.data))
            let localOffset = out.count

            append32(0x0403_4b50, to: &out)
            append16(20, to: &out)          // version needed
            append16(0x0800, to: &out)      // UTF-8 文件名标记
            append16(0, to: &out)           // store
            append16(0, to: &out)           // time
            append16(0x21, to: &out)        // date (1980-01-01)
            append32(crc, to: &out)
            append32(UInt32(file.data.count), to: &out)
            append32(UInt32(file.data.count), to: &out)
            append16(nameBytes.count, to: &out)
            append16(0, to: &out)
            out.append(contentsOf: nameBytes)
            out.append(file.data)

            append32(0x0201_4b50, to: &central)
            append16(20, to: &central)
            append16(20, to: &central)
            append16(0x0800, to: &central)
            append16(0, to: &central)
            append16(0, to: &central)
            append16(0x21, to: &central)
            append32(crc, to: &central)
            append32(UInt32(file.data.count), to: &central)
            append32(UInt32(file.data.count), to: &central)
            append16(nameBytes.count, to: &central)
            append16(0, to: &central) // extra
            append16(0, to: &central) // comment
            append16(0, to: &central) // disk
            append16(0, to: &central) // internal attrs
            append32(0, to: &central) // external attrs
            append32(UInt32(localOffset), to: &central)
            central.append(contentsOf: nameBytes)
        }

        let centralOffset = out.count
        out.append(central)
        append32(0x0605_4b50, to: &out)
        append16(0, to: &out)
        append16(0, to: &out)
        append16(files.count, to: &out)
        append16(files.count, to: &out)
        append32(UInt32(central.count), to: &out)
        append32(UInt32(centralOffset), to: &out)
        append16(0, to: &out)
        return out
    }

    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
