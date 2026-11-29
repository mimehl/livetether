//
//  RawConversionTests.swift
//  FujiLiveTests
//
//  「借相机算」纯逻辑回归：
//   · 胶片模拟 ↔ 机身转换配置编码
//   · 0xD185 配置只改模拟那一格、其余字节原样保留
//   · 上传用的 ObjectInfo 数据集布局
//
//  真机链路（USB 部分）没法在单测里跑，但这里守住的是最容易写错、也最容易
//  把用户配方洗掉的那部分。
//

import XCTest
@testable import FujiLive

final class RawConversionTests: XCTestCase {

    // MARK: - 模拟编码

    func testFilmSimulationCodes() {
        XCTAssertEqual(RawSimID.provia.cameraProfileCode, 0x01)
        XCTAssertEqual(RawSimID.velvia.cameraProfileCode, 0x02)
        XCTAssertEqual(RawSimID.astia.cameraProfileCode, 0x03)
        XCTAssertEqual(RawSimID.proNegHigh.cameraProfileCode, 0x04)
        XCTAssertEqual(RawSimID.proNegStandard.cameraProfileCode, 0x05)
        XCTAssertEqual(RawSimID.classicChrome.cameraProfileCode, 0x0B)
        XCTAssertEqual(RawSimID.acros.cameraProfileCode, 0x0C)
        XCTAssertEqual(RawSimID.eterna.cameraProfileCode, 0x10)
        XCTAssertEqual(RawSimID.classicNeg.cameraProfileCode, 0x11)
        XCTAssertEqual(RawSimID.bleachBypass.cameraProfileCode, 0x12)
        XCTAssertEqual(RawSimID.nostalgicNeg.cameraProfileCode, 0x13)
        XCTAssertEqual(RawSimID.realaAce.cameraProfileCode, 0x14)
    }

    func testReverseMappingRoundTrips() {
        for sim in RawSimID.cameraSupported {
            XCTAssertEqual(RawSimID.fromCameraProfileCode(sim.cameraProfileCode), sim,
                           "\(sim.rawValue) 的编码要能反查回来")
        }
    }

    func testUnknownCodeReturnsNil() {
        XCTAssertNil(RawSimID.fromCameraProfileCode(0x77))
    }

    func testCameraSupportedListIsUniqueAndComplete() {
        let codes = RawSimID.cameraSupported.map { $0.cameraProfileCode }
        XCTAssertEqual(Set(codes).count, codes.count, "同一种模拟不能出现两次")
        XCTAssertEqual(RawSimID.cameraSupported.count, 14)
        // 机身支持 0x01–0x14 里除 B&W 滤镜变体（0x07–0x09）以外的常用项
        for code in codes {
            XCTAssertTrue((0x01...0x14).contains(code))
        }
    }

    // MARK: - 0xD185 配置

    /// 造一份 629 字节的相机配置：参数区之前全 0xFF，参数区填递增字节。
    private func makeProfile(filmSim: UInt8 = 0x11) -> Data {
        var bytes = [UInt8](repeating: 0xFF, count: 629)
        bytes[0] = 29
        bytes[1] = 0
        let base = RawConversionProfile.paramsOffset
        for i in 0..<(29 * 4) {
            bytes[base + i] = UInt8(i % 251)
        }
        let o = RawConversionProfile.filmSimOffset
        bytes[o] = filmSim
        bytes[o + 1] = 0
        bytes[o + 2] = 0
        bytes[o + 3] = 0
        return Data(bytes)
    }

    func testReadsCurrentFilmSimulation() {
        XCTAssertEqual(RawConversionProfile.filmSimCode(in: makeProfile(filmSim: 0x11)), 0x11)
        XCTAssertEqual(RawConversionProfile.filmSimCode(in: makeProfile(filmSim: 0x0B)), 0x0B)
    }

    func testPatchOnlyTouchesFilmSimulationCell() {
        let original = makeProfile(filmSim: 0x11)
        guard let patched = RawConversionProfile.patching(original, to: .velvia) else {
            return XCTFail("patch 失败")
        }

        XCTAssertEqual(patched.count, RawConversionProfile.writeLength, "写回长度固定 632")
        XCTAssertEqual(RawConversionProfile.filmSimCode(in: patched), 0x02)

        // 除了 541–544 这 4 个字节，其余全部保持原样（用户的 DR / 影调 / WB / 颗粒都在里面）
        let o = RawConversionProfile.filmSimOffset
        for i in 0..<original.count {
            if i >= o && i < o + 4 { continue }
            XCTAssertEqual(patched[i], original[i], "偏移 \(i) 被意外改动")
        }
    }

    func testPatchPreservesAsShotSimulationWhenTargetIsSame() {
        let original = makeProfile(filmSim: 0x11)
        guard let patched = RawConversionProfile.patching(original, to: .classicNeg) else {
            return XCTFail("patch 失败")
        }
        XCTAssertEqual(RawConversionProfile.filmSimCode(in: patched), 0x11)
    }

    func testRejectsShortProfile() {
        let short = Data(repeating: 0, count: 500)
        XCTAssertNil(RawConversionProfile.filmSimCode(in: short))
        XCTAssertNil(RawConversionProfile.patching(short, to: .velvia))
    }

    // MARK: - ObjectInfo 数据集

    func testObjectInfoLayout() {
        let rafSize = 57_425_152
        let info = RawConversionUpload.objectInfo(byteCount: rafSize)

        XCTAssertEqual(info.count, 82, "实测 X-M5 接受 82 字节的 ObjectInfo")
        XCTAssertEqual(info.leUInt32(0), 0, "StorageID = 0")
        XCTAssertEqual(info.leUInt16(4), 0xF802, "ObjectFormat = RAF")
        XCTAssertEqual(info.leUInt16(6), 0, "ProtectionStatus = 0")
        XCTAssertEqual(info.leUInt32(8), UInt32(rafSize), "CompressedSize = 文件大小")

        // 文件名是 PTP 字符串：offset 52 起，首字节是字符数（含结尾 0）
        let nameLength = Int(info.byte(52) ?? 0)
        XCTAssertEqual(nameLength, "FUP_FILE.dat".utf16.count + 1)
        XCTAssertEqual(info.leUInt16(53), UInt16(Character("F").asciiValue!))
    }

    func testUploadNameIsExact() {
        XCTAssertEqual(RawConversionUpload.uploadName, "FUP_FILE.dat",
                       "这个名字是相机约定的，改了就传不进去")
    }

    // MARK: - 错误文案

    func testForeignRAFErrorExplainsTheProblem() {
        let text = RawConversionError.profileRejected(0x2002).errorDescription ?? ""
        XCTAssertTrue(text.contains("不是这台相机拍的") || text.contains("只能转换自己拍"))
    }

    func testStuckCameraErrorSuggestsReplug() {
        let text = RawConversionError.profileRejected(0x2019).errorDescription ?? ""
        XCTAssertTrue(text.contains("拔下再插"))
    }
}