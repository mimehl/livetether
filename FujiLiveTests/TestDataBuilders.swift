//
//  TestDataBuilders.swift
//  FujiLiveTests
//
//  纯逻辑模块没有网络也没有相机，测试数据全部在这里现造：
//    · PTP 容器 / 数据集（小端）
//    · 合成 RAF 头 + 内嵌 JPEG
//    · 带富士 MakerNote 的合成 JPEG
//
//  造数据的原则：字节布局严格按 ISO 15740，且每个 builder 只负责“布局”，
//  不负责业务期望 —— 期望值写在各自测试里，读测试就能看懂协议长什么样。
//

import Foundation

// MARK: - 小端写入

func leU16(_ v: UInt16) -> [UInt8] {
    [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]
}

func leU32(_ v: UInt32) -> [UInt8] {
    [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
}

// MARK: - PTP 数据集

/// PTP 字符串：首字节＝字符数（含结尾 0x0000），随后 UTF-16LE。
func ptpString(_ s: String) -> [UInt8] {
    let units = Array(s.utf16) + [0]
    var out: [UInt8] = [UInt8(units.count)]
    for u in units { out += leU16(u) }
    return out
}

/// AUINT16：UInt32 前缀 + UInt16 数组。
/// - countIsElements = false → 前缀按 ISO 规定写“字节数”
/// - countIsElements = true  → 前缀写“元素个数”（富士 X-M5 的实际行为）
func ptpArray16(_ items: [UInt16], countIsElements: Bool) -> [UInt8] {
    let prefix = countIsElements ? UInt32(items.count) : UInt32(items.count * 2)
    var out = leU32(prefix)
    for i in items { out += leU16(i) }
    return out
}

/// 一份 GetDeviceInfo（0x1001）数据阶段的最小完整数据集。
func makeDeviceInfoData(operations: [UInt16],
                        countIsElements: Bool,
                        vendorDesc: String = "fujifilm.co.jp: 1.0; ",
                        model: String = "X-M5") -> Data {
    var b: [UInt8] = []
    b += leU16(100)                                 // StandardVersion
    b += leU32(0x00000006)                          // VendorExtensionID（X-M5 报的值）
    b += leU16(100)                                 // VendorExtensionVersion
    b += ptpString(vendorDesc)                      // VendorExtensionDesc
    b += leU16(0)                                   // FunctionalMode
    b += ptpArray16(operations, countIsElements: countIsElements)          // OperationsSupported
    b += ptpArray16([0x4002, 0xC004], countIsElements: countIsElements)     // EventsSupported
    b += ptpArray16([0xD209, 0xD212], countIsElements: countIsElements)     // DevicePropertiesSupported
    b += ptpArray16([0x3801], countIsElements: countIsElements)            // CaptureFormats
    b += ptpArray16([0x3000], countIsElements: countIsElements)            // ImageFormats
    b += ptpString("FUJIFILM")                      // Manufacturer
    b += ptpString(model)                           // Model
    b += ptpString("1.10")                          // DeviceVersion
    b += ptpString("ABC123")                        // SerialNumber
    return Data(b)
}

/// 一份 GetObjectInfo（0x1008）数据集：52 字节定长字段 + 文件名 + 日期。
func makeObjectInfoData(format: UInt16, size: UInt32, filename: String) -> Data {
    var b = [UInt8](repeating: 0, count: 52)
    b.replaceSubrange(0..<4, with: leU32(0x00010001))   // StorageID
    b.replaceSubrange(4..<6, with: leU16(format))        // ObjectFormat
    b.replaceSubrange(8..<12, with: leU32(size))         // ObjectCompressedSize
    b += ptpString(filename)
    b += ptpString("2026:10:27 20:00:00")
    return Data(b)
}

/// 一段结构合法、体积够大的 JPEG 字节（默认 5000 字节，> 协议里 4096 的门槛）。
func makeJPEGPayload(byteCount: Int = 5000) -> Data {
    precondition(byteCount > 16)
    var b: [UInt8] = [0xFF, 0xD8, 0xFF]
    b += [UInt8](repeating: 0x00, count: byteCount - 5)
    b += [0xFF, 0xD9]
    return Data(b)
}

// MARK: - RAF

/// 合成一张 RAF：0x80 头部 + 从 0x80 开始的内嵌 JPEG。
/// `declaredOffset` / `declaredLength` 可以故意写错，用来测扫描兜底。
func makeRAF(embeddedJPEG: Data,
             declaredOffset: Int? = nil,
             declaredLength: Int? = nil) -> Data {
    var header = [UInt8](repeating: 0, count: 0x80)
    let magic = Array("FUJIFILMCCD-RAW".utf8)
    header.replaceSubrange(0..<magic.count, with: magic)
    let offset = UInt32(declaredOffset ?? 0x80)
    let length = UInt32(declaredLength ?? embeddedJPEG.count)
    // 大端 uint32
    header.replaceSubrange(0x54..<0x58, with: [
        UInt8((offset >> 24) & 0xFF), UInt8((offset >> 16) & 0xFF),
        UInt8((offset >> 8) & 0xFF), UInt8(offset & 0xFF)
    ])
    header.replaceSubrange(0x58..<0x5C, with: [
        UInt8((length >> 24) & 0xFF), UInt8((length >> 16) & 0xFF),
        UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)
    ])
    var data = Data(header)
    data.append(embeddedJPEG)
    return data
}

// MARK: - 带 MakerNote 的 JPEG

/// 造一张带富士 MakerNote 的 JPEG。
///
/// 链路与 `FujiFilmSim` 的解析路径一一对应：
///   APP1 "Exif\0\0" → TIFF(II) → IFD0(0x8769 ExifIFD) → ExifIFD(0x927C MakerNote)
/// MakerNote 内部放若干条 12 字节内联 entry：`tag(2) type=3(2) count=1(4) value(2) pad(2)`。
/// 每条 entry 后跟一条合法 entry，满足解析器的防误报检查。
func makeMakerNoteJPEG(entries: [(tag: UInt16, value: UInt16)]) -> Data {
    var blob: [UInt8] = Array("FUJIFILM".utf8)
    blob += [0x0C, 0x00, 0x00, 0x00]                   // 富士 MakerNote 头后的偏移字段
    for (index, entry) in entries.enumerated() {
        blob += leU16(entry.tag) + [0x03, 0x00] + leU32(1) + leU16(entry.value) + [0x00, 0x00]
        if index == entries.count - 1 {
            // 收尾 entry：保证最后一条的前瞻检查也能通过
            blob += leU16(0x1010) + [0x03, 0x00] + leU32(1) + leU16(0) + [0x00, 0x00]
        }
    }

    // TIFF 布局：头 8 字节 → IFD0@8（1 条 entry）→ ExifIFD@26（1 条 entry）→ MakerNote@44
    let ifd0Offset: UInt32 = 8
    let exifOffset: UInt32 = 26
    let makerNoteOffset: UInt32 = 44

    var tiff: [UInt8] = [0x49, 0x49, 0x2A, 0x00]        // "II" + 42
    tiff += leU32(ifd0Offset)
    tiff += leU16(1)
    tiff += leU16(0x8769) + leU16(4) + leU32(1) + leU32(exifOffset) + leU32(0)
    tiff += leU16(1)
    tiff += leU16(0x927C) + leU16(7) + leU32(UInt32(blob.count)) + leU32(makerNoteOffset) + leU32(0)
    tiff += blob

    var app1: [UInt8] = Array("Exif".utf8) + [0x00, 0x00]
    app1 += tiff

    var jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE1]
    let segmentLength = app1.count + 2
    jpeg += [UInt8((segmentLength >> 8) & 0xFF), UInt8(segmentLength & 0xFF)]
    jpeg += app1
    jpeg += [0xFF, 0xD9]
    return Data(jpeg)
}