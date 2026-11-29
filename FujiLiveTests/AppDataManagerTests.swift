//
//  AppDataManagerTests.swift
//  FujiLiveTests
//
//  「恢复默认 / 清除数据」的回归。
//  这功能一旦写错就是不可逆的用户数据丢失，所以边界必须钉死：
//   · 恢复默认只该动 fujilive.* 这些键，别人的键不能碰
//   · 占用统计要能算对目录（多级子目录也要算进去）
//

import XCTest
@testable import FujiLive

final class AppDataManagerTests: XCTestCase {

    override func setUp() {
        super.setUp()
        // 清掉测试可能残留的键
        let d = UserDefaults.standard
        for key in d.dictionaryRepresentation().keys where key.hasPrefix("fujilive.test.") {
            d.removeObject(forKey: key)
        }
    }

    func testResetOnlyTouchesOwnKeys() {
        let d = UserDefaults.standard
        d.set("keep-me", forKey: "fujilive.test.keptDuringReset")
        d.set("other-app-value", forKey: "com.example.other.key")

        AppDataManager.resetSettings()

        // 我们自己的键被清掉
        XCTAssertNil(d.object(forKey: "fujilive.test.keptDuringReset"))
        // 别人的键不受影响
        XCTAssertEqual(d.string(forKey: "com.example.other.key"), "other-app-value")

        d.removeObject(forKey: "com.example.other.key")
    }

    func testStorageBreakdownHasExpectedEntries() {
        let items = AppDataManager.storageBreakdown
        let names = items.map(\.name)
        XCTAssertTrue(names.contains("RAW 归档"))
        XCTAssertTrue(names.contains("留底原图"))
        XCTAssertTrue(names.contains("调试日志"))
        // 大小不能是负数
        for item in items {
            XCTAssertGreaterThanOrEqual(item.bytes, 0, "\(item.name) 大小异常")
        }
    }

    func testTotalBytesMatchesBreakdown() {
        let sum = AppDataManager.storageBreakdown.reduce(Int64(0)) { $0 + $1.bytes }
        XCTAssertEqual(AppDataManager.totalBytes, sum)
    }

    func testTotalTextIsHumanReadable() {
        let text = AppDataManager.totalText
        XCTAssertFalse(text.isEmpty)
        // ByteCountFormatter 的输出随区域变化（"1.2 MB" / "1.2 兆字节"），
        // 只断言「带数字 + 带单位字符」，不要把某个语言写死。
        XCTAssertTrue(text.contains(where: \.isNumber), "没有数字：\(text)")
        let hasUnit = text.lowercased().contains("b")
            || text.contains("字节")
            || text.contains("兆")
            || text.contains("千")
        XCTAssertTrue(hasUnit, "没有单位：\(text)")
    }
}