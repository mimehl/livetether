//
//  FujiFilmSimTests.swift
//  FujiLiveTests
//
//  富士 MakerNote 的胶片模拟识别回归。
//  这个是产品差异化的核心（「读你的配方，只补它补不了的地方」），
//  而 ImageIO 不给 kCGImagePropertyMakerFujiDictionary，只能自己扫字节。
//

import XCTest
@testable import FujiLive

final class FujiFilmSimTests: XCTestCase {

    // MARK: - FilmMode（彩色系）

    func testReadsFilmModeEntry() {
        let jpeg = makeMakerNoteJPEG(entries: [(tag: 0x1401, value: 0x800)])
        XCTAssertEqual(FujiFilmSim.read(from: jpeg), "CLASSIC Neg.")
    }

    func testReadsOtherFilmModes() {
        XCTAssertEqual(FujiFilmSim.read(from: makeMakerNoteJPEG(entries: [(0x1401, 0x600)])),
                       "CLASSIC CHROME")
        XCTAssertEqual(FujiFilmSim.read(from: makeMakerNoteJPEG(entries: [(0x1401, 0x200)])),
                       "VELVIA / VIVID")
        XCTAssertEqual(FujiFilmSim.read(from: makeMakerNoteJPEG(entries: [(0x1401, 0xB00)])),
                       "REALA ACE")
    }

    // MARK: - Saturation（黑白系）

    /// 黑白系不进 FilmMode（那边可能还是 0 = Standard），身份在 Saturation 里。
    func testMonochromeWinsOverFilmMode() {
        let jpeg = makeMakerNoteJPEG(entries: [(0x1003, 0x500), (0x1401, 0x000)])
        XCTAssertEqual(FujiFilmSim.read(from: jpeg), "ACROS",
                       "FilmMode 也同时存在时，必须优先认黑白系")
    }

    func testBlackAndWhiteVariants() {
        XCTAssertEqual(FujiFilmSim.read(from: makeMakerNoteJPEG(entries: [(0x1003, 0x300)])),
                       "BLACK & WHITE")
        XCTAssertEqual(FujiFilmSim.read(from: makeMakerNoteJPEG(entries: [(0x1003, 0x502)])),
                       "ACROS +Ye")
        XCTAssertEqual(FujiFilmSim.read(from: makeMakerNoteJPEG(entries: [(0x1003, 0x310)])),
                       "SEPIA")
    }

    // MARK: - 读不到就返回 nil（宁缺毋滥）

    func testUnknownFilmModeReturnsNil() {
        let jpeg = makeMakerNoteJPEG(entries: [(0x1401, 0x999)])
        XCTAssertNil(FujiFilmSim.read(from: jpeg), "表外的值不猜")
    }

    func testNoMakerNoteReturnsNil() {
        XCTAssertNil(FujiFilmSim.read(from: makeJPEGPayload(byteCount: 600)))
        XCTAssertNil(FujiFilmSim.read(from: Data()))
        XCTAssertNil(FujiFilmSim.read(from: Data([0xFF, 0xD8, 0xFF, 0xD9])))
    }

    func testForeignMakerNoteReturnsNil() {
        // 每个厂商 MakerNote 布局不同，签名不对就必须放弃而不是硬扫
        var jpeg = makeMakerNoteJPEG(entries: [(0x1401, 0x800)])
        let signature = Data("FUJIFILM".utf8)
        if let range = jpeg.range(of: signature) {
            jpeg.replaceSubrange(range, with: Data("NOTFUJI!".utf8))
        }
        XCTAssertNil(FujiFilmSim.read(from: jpeg))
    }
}