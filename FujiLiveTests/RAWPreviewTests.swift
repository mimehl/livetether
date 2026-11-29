//
//  RAWPreviewTests.swift
//  FujiLiveTests
//
//  RAF 头解析与内嵌 JPEG 提取的回归。
//  守两件事：
//    1. 头部字段可信时只读「偏移 + 长度」两段，不整段回传 30MB
//    2. 头部被写坏时能退化为扫描 SOI/EOI，不能让用户看到「有文件但打不开」
//  另外覆盖一个容易回归的细节：Data 切片的 startIndex 不是 0 时索引仍然正确。
//

import XCTest
@testable import FujiLive

final class RAWPreviewTests: XCTestCase {

    private let embeddedJPEG = makeJPEGPayload(byteCount: 5000)

    // MARK: - 类型判定

    func testRawNameDetection() {
        XCTAssertTrue(RAWPreview.isRawName("DSCF0001.RAF"))
        XCTAssertTrue(RAWPreview.isRawName("DSCF0001.raf"))
        XCTAssertTrue(RAWPreview.isRawName("IMG_0001.DNG"))
        XCTAssertFalse(RAWPreview.isRawName("DSCF0001.JPG"))
        XCTAssertFalse(RAWPreview.isRawName("CLIP.MOV"))
        XCTAssertFalse(RAWPreview.isRawName(""))
    }

    func testJPEGDetection() {
        XCTAssertTrue(RAWPreview.isJPEG(embeddedJPEG))
        XCTAssertFalse(RAWPreview.isJPEG(Data([0xFF, 0xD8])))
        XCTAssertFalse(RAWPreview.isJPEG(Data([0x00, 0x00, 0x00])))
    }

    func testJPEGNameReplacesExtension() {
        // 交付给相册的是 JPEG，名字继续叫 .RAF 会被 Photos 以 3302 拒掉
        XCTAssertEqual(RAWPreview.jpegName(from: "DSCF0001.RAF"), "DSCF0001.JPG")
        XCTAssertEqual(RAWPreview.jpegName(from: "DSCF0001"), "DSCF0001.JPG")

        let fallback = RAWPreview.jpegName(from: "")
        XCTAssertTrue(fallback.hasPrefix("FUJI_"))
        XCTAssertTrue(fallback.hasSuffix(".JPG"))
    }

    func testRAFNameKeepsOriginalExtension() {
        XCTAssertEqual(RAWPreview.rafName(from: "DSCF0001.RAF"), "DSCF0001.RAF")
        XCTAssertEqual(RAWPreview.rafName(from: "DSCF0001.JPG"), "DSCF0001.RAF")

        let fallback = RAWPreview.rafName(from: "OBJECT.BIN")
        XCTAssertTrue(fallback.hasPrefix("FUJI_"))
        XCTAssertTrue(fallback.hasSuffix(".RAF"))
    }

    func testStemFoldsRawJPEGPairs() {
        XCTAssertEqual(RAWPreview.stem(of: "DSCF0001.RAF"), RAWPreview.stem(of: "DSCF0001.JPG"))
    }

    // MARK: - RAF 头

    func testIsRAF() {
        XCTAssertTrue(RAWPreview.isRAF(makeRAF(embeddedJPEG: embeddedJPEG)))
        XCTAssertFalse(RAWPreview.isRAF(makeJPEGPayload(byteCount: 600)))
        XCTAssertFalse(RAWPreview.isRAF(Data("FUJI".utf8)), "太短不能当 RAF")
    }

    func testEmbeddedRangeFromHeader() {
        let raf = makeRAF(embeddedJPEG: embeddedJPEG)
        let range = RAWPreview.embeddedRange(in: raf.prefix(RAWPreview.headerLength))

        XCTAssertEqual(range?.offset, 0x80)
        XCTAssertEqual(range?.length, embeddedJPEG.count)
    }

    func testEmbeddedRangeRejectsBadFields() {
        // 偏移落在头部里
        let badOffset = makeRAF(embeddedJPEG: embeddedJPEG, declaredOffset: 0x20)
        XCTAssertNil(RAWPreview.embeddedRange(in: badOffset.prefix(RAWPreview.headerLength)))

        // 长度小得离谱
        let badLength = makeRAF(embeddedJPEG: embeddedJPEG, declaredLength: 100)
        XCTAssertNil(RAWPreview.embeddedRange(in: badLength.prefix(RAWPreview.headerLength)))

        // 不是 RAF
        XCTAssertNil(RAWPreview.embeddedRange(in: Data(repeating: 0, count: 0x80)))
    }

    // MARK: - 提取内嵌 JPEG

    func testJPEGUsesDeclaredRange() throws {
        let raf = makeRAF(embeddedJPEG: embeddedJPEG)
        let jpeg = try RAWPreview.jpeg(from: raf)
        XCTAssertEqual(jpeg, embeddedJPEG)
        XCTAssertTrue(RAWPreview.isJPEG(jpeg))
    }

    func testJPEGFallsBackToScanWhenHeaderLies() throws {
        // 头里指的偏移不是 JPEG 起点 → 必须扫描兜底，而不是报错
        let raf = makeRAF(embeddedJPEG: embeddedJPEG, declaredOffset: 0x41)
        let jpeg = try RAWPreview.jpeg(from: raf)
        XCTAssertEqual(jpeg, embeddedJPEG)
    }

    func testJPEGOnDataSliceWithNonZeroStartIndex() throws {
        // Data 切片会保留原索引；解析里所有偏移都必须相对 startIndex 计算
        let raf = makeRAF(embeddedJPEG: embeddedJPEG)
        let padded = Data(repeating: 0xEE, count: 16) + raf
        let slice = padded[16...]
        XCTAssertEqual(slice.startIndex, 16, "前提：切片确实带非零 startIndex")

        let jpeg = try RAWPreview.jpeg(from: slice)
        XCTAssertEqual(jpeg, embeddedJPEG)
    }

    func testJPEGThrowsWhenNothingUsable() {
        let garbage = Data(repeating: 0x00, count: 200)
        XCTAssertThrowsError(try RAWPreview.jpeg(from: garbage))
    }

    // MARK: - 回传数据校验

    func testValidatedJPEGAcceptsOnlyJPEG() throws {
        XCTAssertEqual(try RAWPreview.validatedJPEG(embeddedJPEG), embeddedJPEG)
        XCTAssertThrowsError(try RAWPreview.validatedJPEG(Data([0x00, 0x01, 0x02])),
                             "半截数据不能交给解码器")
    }
}