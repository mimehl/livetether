//
//  RAWPreview.swift
//  FujiLive
//
//  RAW 不解马赛克，只把里面本来就有的 JPEG 取出来。
//
//  ── 为什么不真解 RAW ──
//  iOS 18 起系统确实能解 FUJIFILM X-M5 的 RAF，但 Apple 支持列表给 X-M5 标了脚注
//  「Uncompressed RAW format only」：机身一旦用 LOSSLESS / LOSSY 压缩 RAW
//  （SDK p335 的 SetRAWCompression），系统相册和 ImageIO 就都打不开。
//  自己实现 X-Trans 去马赛克不现实，而且会丢掉机身的胶片模拟色彩 ——
//  那恰恰是这个 app「直出」最想保住的东西。
//
//  相机自己也想到了这点：每张 RAF 里都塞了一张完整的 JPEG 预览（分辨率就是传感器
//  输出，不是缩略图）。取它，画质和机身直出 JPEG 一样，还能保留胶片模拟，
//  省掉整个解码器，也不用管压缩格式。压缩 RAW 因此和未压缩 RAW 一样能用。
//
//  ── 例外：「纯净原片」不要这个替换 ──
//  用户选了原图模式，就是要拿 RAF 原件去后期，不能替他改成 JPEG。
//  那条路里内嵌 JPEG 只在内存里用来生成界面缩略图，原件按 .RAF 原样
//  归档/输出，一个字节都不重编码。
//
//  ── RAF 的头部布局 ──
//  0x00  "FUJIFILMCCD-RAW"（15 字节魔数，第 16 字节是空格）
//  0x54  内嵌 JPEG 的起始偏移（uint32，大端）
//  0x58  内嵌 JPEG 的长度（uint32，大端）
//  0x5C  0x60  CFA 头偏移/长度；0x64 0x68  CFA 数据偏移/长度（本文件不用）
//
//  USB 通道因此可以只读「头部 128 字节 + JPEG 那一段」，
//  一张 30 MB 的 RAF 只需回传 3–6 MB，比整段下载快得多。
//

import Foundation
import UIKit
import ImageIO
import UniformTypeIdentifiers

enum RAWPreview {

    /// 内嵌 JPEG 在文件里的位置
    struct Range {
        let offset: Int
        let length: Int
    }

    private static let rafMagic = Data("FUJIFILMCCD-RAW".utf8)
    private static let jpegSOI = Data([0xFF, 0xD8, 0xFF])
    private static let jpegEOI = Data([0xFF, 0xD9])

    /// 头部至少要有这么多字节才够读到 0x68
    static let headerLength = 0x80

    // MARK: - 类型判定

    /// PTP 的 ObjectInfo 不是每次都拿得到，format 字段也未必写 0xB103，
    /// 所以文件名、魔数两条都要判。列表与 SDFileImporter 保持一致。
    static func isRawName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["raf", "dng", "arw", "cr2", "cr3", "nef", "orf",
                "rw2", "pef", "srw", "x3f"].contains(ext)
    }

    static func isJPEG(_ data: Data) -> Bool {
        data.starts(with: jpegSOI)
    }

    /// 「取内嵌 JPEG」那条路交付给相册的是 JPEG，文件名不能继续叫 .RAF ——
    /// 否则 Photos 会按「不支持的格式」拒掉（PHPhotosErrorDomain 3302）。
    /// 注意「纯净原片」不走这里：那条路要的是原件，文件名保持 .RAF。
    static func jpegName(from rawName: String) -> String {
        let stem = (rawName as NSString).deletingPathExtension
        return stem.isEmpty
            ? "LIVE_\(Int(Date().timeIntervalSince1970)).JPG"
            : stem + ".JPG"
    }

    /// 原样归档 RAF 时用的文件名：扩展名必须是相机 RAW 的格式。
    /// ObjectInfo 缺失时名字可能只是 OBJECT.BIN，给一个能认出来的 .RAF。
    static func rafName(from name: String) -> String {
        if isRawName(name) { return name }
        let stem = (name as NSString).deletingPathExtension
        if stem.isEmpty || stem.uppercased() == "OBJECT" {
            return "LIVE_\(Int(Date().timeIntervalSince1970)).RAF"
        }
        return stem + ".RAF"
    }

    /// RAW+JPEG 同名时用来折叠（只差扩展名）
    static func stem(of name: String) -> String {
        (name as NSString).deletingPathExtension.lowercased()
    }

    // MARK: - RAF 头解析

    static func isRAF(_ header: Data) -> Bool {
        guard header.count >= rafMagic.count else { return false }
        let start = header.startIndex
        return header[start..<(start + rafMagic.count)] == rafMagic
    }

    /// 从（至少 128 字节的）头部里取出内嵌 JPEG 的位置；不是 RAF 或字段不合理则返回 nil
    static func embeddedRange(in header: Data) -> Range? {
        guard isRAF(header), header.count >= 0x6C else { return nil }

        let offset = be32(header, 0x54)
        let length = be32(header, 0x58)

        // 偏移落在头部里、长度小得离谱，都当解析失败，交给后面的扫描兜底
        guard offset > 0x40, length > 4096 else { return nil }
        return Range(offset: offset, length: length)
    }

    private static func be32(_ data: Data, _ offset: Int) -> Int {
        let base = data.startIndex
        guard data.count >= offset + 4 else { return 0 }
        return (Int(data[base + offset]) << 24)
            | (Int(data[base + offset + 1]) << 16)
            | (Int(data[base + offset + 2]) << 8)
            |  Int(data[base + offset + 3])
    }

    // MARK: - 取 JPEG

    /// 从整段 RAF 数据里取内嵌 JPEG。头部字段不可信时退化为扫描 SOI/EOI。
    static func jpeg(from data: Data) throws -> Data {
        if isRAF(data), headerLength <= data.count {
            if let range = embeddedRange(in: data.prefix(headerLength)),
               range.offset + range.length <= data.count {
                let start = data.startIndex + range.offset
                let slice = data[start..<(start + range.length)]
                if slice.starts(with: jpegSOI) {
                    return Data(slice)
                }
                DebugLog.shared.add("RAF：头里指的偏移不是 JPEG，改用扫描")
            }
        }

        if let scanned = scanJPEG(in: data) {
            DebugLog.shared.add("RAF：扫描到内嵌 JPEG \(ByteCountFormatter.string(fromByteCount: Int64(scanned.count), countStyle: .file))")
            return scanned
        }

        // 不是 RAF（比如 DNG）：让 ImageIO 试着解出预览
        if let rendered = renderPreview(from: data) { return rendered }

        throw FujiError.rawNoPreview("文件里没有可用的内嵌预览。")
    }

    /// 从本地文件取内嵌 JPEG。用内存映射，30 MB 的 RAF 不需要整段读进内存。
    static func jpeg(from url: URL) throws -> Data {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw FujiError.fileImportFailed(error.localizedDescription)
        }
        return try jpeg(from: data)
    }

    /// 只拿到头部和一段字节时用：把这一段直接当 JPEG 返回，
    /// 但先验证 SOI，避免把半截数据交给解码器。
    static func validatedJPEG(_ data: Data) throws -> Data {
        guard data.starts(with: jpegSOI) else {
            throw FujiError.rawNoPreview("回传到的数据不是 JPEG。")
        }
        return data
    }

    // MARK: - 扫描兜底

    private static func scanJPEG(in data: Data) -> Data? {
        guard let soi = data.firstRange(of: jpegSOI) else { return nil }
        let tail = data[soi.lowerBound...]
        guard let eoi = tail.range(of: jpegEOI, options: .backwards) else { return nil }
        let end = eoi.upperBound
        guard end > soi.lowerBound + 4096 else { return nil }
        return Data(data[soi.lowerBound..<end])
    }

    // MARK: - 非 RAF：交给 ImageIO

    /// DNG 这类 TIFF 系 RAW，ImageIO 往往自带解码器，取一张大缩略图就够当封面。
    private static func renderPreview(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4000
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.95)
    }

    // MARK: - 机身型号

    /// 从 RAF 的内嵌 JPEG 里扫 TIFF Model 标签（0x0110）。
    /// 不用 ImageIO（不同固件/压缩格式下 TIFF 字典可能为空），直接找字节。
    /// 返回 nil → 不是 RAF / 内嵌 JPEG 残缺。
    static func cameraModel(from rafURL: URL) -> String? {
        guard let jpeg = try? jpeg(from: rafURL) else { return nil }
        return cameraModelFromJPEG(jpeg)
    }

    /// 同样逻辑，直接从已解码的 JPEG Data 里扫
    static func cameraModelFromJPEG(_ jpeg: Data) -> String? {
        let endian: (Int) -> Int = { (Int(jpeg[$0]) << 8) | Int(jpeg[$0+1]) }
        let le32: (Int) -> Int = { Int(jpeg[$0]) | (Int(jpeg[$0+1])<<8) | (Int(jpeg[$0+2])<<16) | (Int(jpeg[$0+3])<<24) }

        // 找 APP1(0xFFE1) + "Exif  " 段
        var i = 2
        while i + 10 < jpeg.count {
            guard jpeg[i] == 0xFF else { break }
            let marker = jpeg[i+1]
            if marker == 0xDA { break }                          // SOS：后面是像素流
            if marker == 0xD8 || (0xD0...0xD7).contains(marker) || marker == 0x01 {
                i += 2; continue
            }
            let segLen = endian(i+2)
            if marker == 0xE1,
               jpeg[i+4] == 0x45, jpeg[i+5] == 0x78,            // "Ex"
               jpeg[i+6] == 0x69, jpeg[i+7] == 0x66,            // "if"
               jpeg[i+8] == 0x00, jpeg[i+9] == 0x00 {
                let tiffStart = i + 10
                let bigEndian = jpeg[tiffStart] == 0x4D          // "MM"
                // IFD0 在 tiffStart+4 指向的位置
                let ifd0Off = tiffStart + (bigEndian
                    ? (Int(jpeg[tiffStart+4])<<24|Int(jpeg[tiffStart+5])<<16|Int(jpeg[tiffStart+6])<<8|Int(jpeg[tiffStart+7]))
                    : le32(tiffStart+4))
                // IFD0 的条目数
                let n = bigEndian ? endian(ifd0Off) : (Int(jpeg[ifd0Off]) | (Int(jpeg[ifd0Off+1])<<8))
                // 逐条扫描，找 Model(0x0110)
                for k in 0..<n {
                    let e = ifd0Off + 2 + k * 12
                    guard e + 12 <= jpeg.count else { break }
                    let tag = bigEndian ? endian(e) : le32(e) & 0xFFFF
                    let typ = bigEndian ? endian(e+2) : le32(e+2) & 0xFFFF
                    if tag == 0x0110, typ == 2 {                // Model, ASCII
                        var count = bigEndian ? (Int(jpeg[e+4])<<24|Int(jpeg[e+5])<<16|Int(jpeg[e+6])<<8|Int(jpeg[e+7])) : (Int(jpeg[e+4]) | (Int(jpeg[e+5])<<8) | (Int(jpeg[e+6])<<16) | (Int(jpeg[e+7])<<24))
                        // 值 ≤ 4 字节时内联在 offset 位置，否则 offset 是相对 tiffStart 的指针
                        let voff: Int
                        if count <= 4 {
                            voff = e + 8
                        } else {
                            voff = tiffStart + (bigEndian
                                ? (Int(jpeg[e+8])<<24|Int(jpeg[e+9])<<16|Int(jpeg[e+10])<<8|Int(jpeg[e+11]))
                                : le32(e+8))
                        }
                        count = min(count, 64)                  // 防越界
                        guard voff >= 0, voff + count <= jpeg.count else { return nil }
                        return String(bytes: jpeg[voff..<(voff+count)], encoding: .ascii)?
                            .trimmingCharacters(in: CharacterSet(charactersIn: "  "))
                    }
                }
                break
            }
            i += 2 + segLen
        }
        return nil
    }
}
