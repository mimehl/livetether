//
//  PTPTetherTests.swift
//  FujiLiveTests
//
//  PTP 容器与数据集的编解码回归。
//  这里守的是三个曾经真的出过问题的点：
//    1. 命令容器必须有 12 字节头，opcode 在 offset 6（早期少两层，相机当畸形包丢掉）
//    2. AUINT16 的 UInt32 前缀两种语义（ISO 字节数 / 富士元素个数）都要能解析
//    3. MakerNote 乱码的根因是游标错位 —— 用「能不能一路解到底」来兜住
//

import XCTest
@testable import FujiLive

final class PTPTetherTests: XCTestCase {

    // MARK: - 命令容器

    func testCommandContainerLayout() {
        let data = PTPTether.command(0x100E, params: [0xFFFF_FFFF, 0], transactionID: 7)

        XCTAssertEqual(data.count, 12 + 2 * 4)
        XCTAssertEqual(data.leUInt32(0), UInt32(data.count), "offset 0 是含头的整包长度")
        XCTAssertEqual(data.leUInt16(4), 1, "offset 4 是容器类型（1 = 命令）")
        XCTAssertEqual(data.leUInt16(6), 0x100E, "offset 6 是 opcode")
        XCTAssertEqual(data.leUInt32(8), 7, "offset 8 是 transactionID")
        XCTAssertEqual(data.leUInt32(12), 0xFFFF_FFFF, "参数从 offset 12 开始")
        XCTAssertEqual(data.leUInt32(16), 0)
    }

    func testCommandWithoutParams() {
        let data = PTPTether.command(PTPTether.Opcode.getDeviceInfo, transactionID: 1)
        XCTAssertEqual(data.count, 12)
        XCTAssertEqual(data.leUInt32(0), 12)
    }

    func testCommandKeepsAtMostFiveParams() {
        let data = PTPTether.command(0x1001, params: [1, 2, 3, 4, 5, 6, 7], transactionID: 1)
        XCTAssertEqual(data.count, 12 + 5 * 4, "PTP 参数上限是 5 个")
        XCTAssertEqual(data.leUInt32(12), 1)
        XCTAssertEqual(data.leUInt32(12 + 4 * 4), 5)
    }

    // MARK: - 响应容器

    func testParseResponseRejectsShortData() {
        XCTAssertNil(PTPTether.parseResponse(Data(repeating: 0, count: 11)))
        XCTAssertNil(PTPTether.parseResponse(Data()))
    }

    func testParseResponse() {
        var bytes: [UInt8] = []
        bytes += leU32(14)
        bytes += leU16(3)          // 响应容器
        bytes += leU16(0x2001)     // OK
        bytes += leU32(42)

        let response = PTPTether.parseResponse(Data(bytes))
        XCTAssertEqual(response?.code, 0x2001)
        XCTAssertEqual(response?.transactionID, 42)
        XCTAssertTrue(response?.isOK ?? false)
        XCTAssertEqual(response?.label, "OK")
    }

    func testResponseNameTable() {
        XCTAssertEqual(PTPTether.name(forResponse: 0x2001), "OK")
        XCTAssertEqual(PTPTether.name(forResponse: 0x2009), "InvalidObjectHandle")
        XCTAssertEqual(PTPTether.name(forResponse: 0xA002), "FujiBusy(0xA002)")
        XCTAssertEqual(PTPTether.name(forResponse: 0x1234), "0x1234", "表外的码必须回十六进制原值")
    }

    // MARK: - 取景帧截取

    func testTrimToJPEGRemovesLeadingJunk() {
        let jpeg = makeJPEGPayload(byteCount: 600)
        let padded = Data([0x11, 0x22, 0x33]) + jpeg

        let trimmed = PTPTether.trimToJPEG(padded)
        XCTAssertEqual(trimmed, jpeg)
        XCTAssertEqual(trimmed?.first, 0xFF)
    }

    func testTrimToJPEGRejectsGarbage() {
        XCTAssertNil(PTPTether.trimToJPEG(Data(repeating: 0x00, count: 2000)), "没有 SOI 就不是 JPEG")
        XCTAssertNil(PTPTether.trimToJPEG(makeJPEGPayload(byteCount: 100)), "太小的一帧当噪声丢掉")
    }

    // MARK: - ObjectInfo

    func testParseObjectInfo() {
        let data = makeObjectInfoData(format: 0x3801, size: 4_500_000, filename: "DSCF0001.JPG")

        let info = PTPTether.parseObjectInfo(data)
        XCTAssertEqual(info?.filename, "DSCF0001.JPG")
        XCTAssertEqual(info?.format, 0x3801)
        XCTAssertEqual(info?.compressedSize, 4_500_000)
        XCTAssertEqual(info?.isMovie, false)
        XCTAssertEqual(info?.isRaw, false)
    }

    func testParseObjectInfoRecognizesMovieAndRaw() {
        let movie = PTPTether.parseObjectInfo(
            makeObjectInfoData(format: 0x300D, size: 20_000_000, filename: "DSCF0002.MOV"))
        XCTAssertEqual(movie?.isMovie, true)
        XCTAssertEqual(movie?.isRaw, false)

        let raw = PTPTether.parseObjectInfo(
            makeObjectInfoData(format: 0xB103, size: 30_000_000, filename: "DSCF0003.RAF"))
        XCTAssertEqual(raw?.isRaw, true)
        XCTAssertEqual(raw?.isMovie, false)
    }

    func testParseObjectInfoFallsBackWhenExtensionIsMissing() {
        // format 字段缺失时靠扩展名兜底
        let movie = PTPTether.parseObjectInfo(
            makeObjectInfoData(format: 0x3000, size: 1, filename: "CLIP.MP4"))
        XCTAssertEqual(movie?.isMovie, true)
    }

    func testParseObjectInfoRejectsShortData() {
        let data = makeObjectInfoData(format: 0x3801, size: 1, filename: "A.JPG")
        XCTAssertNil(PTPTether.parseObjectInfo(data.prefix(40)))
    }

    // MARK: - DeviceInfo：两种长度语义

    private let xm5Operations: [UInt16] = [
        0x1001, 0x1002, 0x1003, 0x1004, 0x1005, 0x1006, 0x1007, 0x1008,
        0x1009, 0x100B, 0x100E, 0x1014, 0x1015, 0x1016, 0x1017, 0x1018,
        0x101C, 0x900C, 0x900D, 0x901D, 0x100C, 0x100D, 0x9018, 0x902B
    ]

    func testParseDeviceInfoISOByteCountSemantics() {
        let data = makeDeviceInfoData(operations: xm5Operations, countIsElements: false)
        let info = PTPTether.parseDeviceInfo(data)

        XCTAssertEqual(info.lengthSemantics, "字节数")
        XCTAssertNil(info.truncatedAt)
        XCTAssertEqual(info.standardVersion, 100)
        XCTAssertEqual(info.operations, xm5Operations)
        XCTAssertEqual(info.events, [0x4002, 0xC004])
        XCTAssertEqual(info.deviceProperties, [0xD209, 0xD212])
        XCTAssertEqual(info.manufacturer, "FUJIFILM")
        XCTAssertEqual(info.model, "X-M5")
        XCTAssertEqual(info.deviceVersion, "1.10")
        XCTAssertEqual(info.serialNumber, "ABC123")
        XCTAssertTrue(info.supports(0x1015))
        XCTAssertTrue(info.hasProperty(0xD209))
    }

    /// 富士 X-M5 的真实行为：AUINT16 前缀写的是元素个数而不是字节数。
    /// 按规范语义解析会从第二个数组开始错位，必须能自动切到元素个数语义。
    func testParseDeviceInfoFujiElementCountSemantics() {
        let data = makeDeviceInfoData(operations: xm5Operations, countIsElements: true)
        let info = PTPTether.parseDeviceInfo(data)

        XCTAssertEqual(info.lengthSemantics, "元素个数")
        XCTAssertNil(info.truncatedAt, "两种语义各解一遍，必须选能走到底的那个")
        XCTAssertEqual(info.operations, xm5Operations)
        XCTAssertEqual(info.manufacturer, "FUJIFILM", "错位时这里会变成卡纳达文乱码")
        XCTAssertEqual(info.model, "X-M5")
        XCTAssertEqual(info.serialNumber, "ABC123")
    }

    func testParseDeviceInfoFlagsTruncation() {
        let full = makeDeviceInfoData(operations: xm5Operations, countIsElements: false)
        let info = PTPTether.parseDeviceInfo(full.prefix(30))
        XCTAssertNotNil(info.truncatedAt, "数据不完整必须被标出来，不能让上层以为字段可信")
    }

    func testFujiVendorDetection() {
        // X-M5 把 VendorExtensionID 报成 0x06，只能靠描述字符串判定
        let byDescription = PTPTether.parseDeviceInfo(
            makeDeviceInfoData(operations: xm5Operations, countIsElements: false))
        XCTAssertTrue(byDescription.isFujiVendor)

        // 标准厂商扩展号 0x0E 直接命中
        var bytes = makeDeviceInfoData(operations: xm5Operations, countIsElements: false)
        bytes.replaceSubrange(2..<6, with: leU32(0x0000000E))
        XCTAssertTrue(PTPTether.parseDeviceInfo(bytes).isFujiVendor)

        // 既不是 0x0E 也没有 fujifilm 描述 → 不是富士
        let other = PTPTether.parseDeviceInfo(
            makeDeviceInfoData(operations: [0x1001], countIsElements: false,
                               vendorDesc: "example.com: 1.0; ", model: "Other"))
        XCTAssertFalse(other.isFujiVendor)
    }

    // MARK: - displaySafe：乱码过滤

    func testDisplaySafeKeepsReadableText() {
        XCTAssertEqual(PTPTether.displaySafe("FUJIFILM"), "FUJIFILM")
        XCTAssertEqual(PTPTether.displaySafe("富士 X-M5"), "富士 X-M5")
    }

    func testDisplaySafeDropsMojibake() {
        // 卡纳达文：典型 UTF-16 错位产物，不在白名单里
        XCTAssertEqual(PTPTether.displaySafe(String(repeating: "\u{0C95}", count: 10)), "")
    }

    func testDisplaySafeHonorsLimit() {
        XCTAssertEqual(PTPTether.displaySafe("ABCDEFGHIJ", limit: 5), "ABCDE")
    }

    func testDeviceInfoSummaryIsHumanReadable() {
        let info = PTPTether.parseDeviceInfo(
            makeDeviceInfoData(operations: xm5Operations, countIsElements: true))
        let summary = info.summary.joined(separator: "\n")
        XCTAssertTrue(summary.contains("X-M5"))
        XCTAssertTrue(summary.contains("FUJIFILM"))
        XCTAssertFalse(summary.contains("\u{0C95}"), "报告里不能出现乱码")
    }
}