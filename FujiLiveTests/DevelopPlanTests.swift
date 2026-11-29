//
//  DevelopPlanTests.swift
//  FujiLiveTests
//
//  「自动 P 图」规则层的回归。
//  这部分是产品最容易出事的地方：富士用户要的是「风味不变」，
//  所以测试的重点不是「修得好不好」，而是：
//    · 好照片必须判成不用动（跳过率 ≥ 70% 的目标靠这里兜）
//    · 低调构图不被误判成欠曝
//    · 每项修正量都撞得到硬上限
//    · 关掉强度 = 一个字节都不改
//

import XCTest
@testable import FujiLive

final class DevelopPlanTests: XCTestCase {

    // MARK: - 构造体检数据

    private func stats(p50: Double = 0.5,
                       p95: Double = 0.90,
                       p99: Double = 0.98,
                       clippedHigh: Double = 0,
                       crushedShadow: Double = 0,
                       deepShadow: Double = 0.10,
                       neutralRatio: Double = 0.10,
                       castRG: Double = 0,
                       castBG: Double = 0,
                       meanLuma: Double = 0.5,
                       satMean: Double = 0.2,
                       skinRatio: Double = 0,
                       edgeEnergy: Double = 0.2) -> ImageStats {
        ImageStats(meanLuma: meanLuma,
                   p01: 0, p05: 0.02, p50: p50, p95: p95, p99: p99,
                   clippedHigh: clippedHigh,
                   crushedShadow: crushedShadow,
                   deepShadow: deepShadow,
                   satMean: satMean,
                   neutralRatio: neutralRatio,
                   castRG: castRG,
                   castBG: castBG,
                   skinRatio: skinRatio,
                   edgeEnergy: edgeEnergy)
    }

    // MARK: - 不动的情况

    func testWellExposedPhotoIsUntouched() {
        let plan = DevelopPlan.make(from: stats(), strength: .standard)
        XCTAssertTrue(plan.isNoop, "曝光、高光、暗部都正常的图必须原样输出")
        XCTAssertTrue(plan.reasons.isEmpty)
        XCTAssertEqual(plan.summary, "未改动")
        XCTAssertEqual(plan.asciiTag, "fujilive: untouched")
    }

    func testOffStrengthNeverTouchesAnything() {
        let under = stats(p50: 0.10, p95: 0.80, p99: 0.80, clippedHigh: 0.05, deepShadow: 0.6)
        let plan = DevelopPlan.make(from: under, strength: .off)
        XCTAssertTrue(plan.isNoop)
        XCTAssertEqual(plan.exposureEV, 0)
        XCTAssertEqual(plan.highlight, 0)
        XCTAssertEqual(plan.shadow, 0)
        XCTAssertEqual(plan.gainR, 1)
        XCTAssertEqual(plan.gainB, 1)
    }

    // MARK: - 低调构图

    /// 夜景 / 舞台光这类「大部分很暗但高光保留完好」的图，暗是构图不是欠曝。
    func testLowKeyPhotoIsNotBrightened() {
        let lowKey = stats(p50: 0.05, p95: 0.59, p99: 0.70, deepShadow: 0.74)
        let plan = DevelopPlan.make(from: lowKey, strength: .standard)
        XCTAssertEqual(plan.exposureEV, 0, "把夜景提亮会毁掉氛围")
        XCTAssertEqual(plan.shadow, 0)
        XCTAssertTrue(plan.isNoop)
    }

    // MARK: - 欠曝提亮

    func testUnderexposedPhotoGetsBrightened() {
        let under = stats(p50: 0.20, p95: 0.80, p99: 0.80, clippedHigh: 0.01)
        let plan = DevelopPlan.make(from: under, strength: .standard)

        XCTAssertEqual(plan.exposureEV, (0.34 - 0.20) * 2, accuracy: 1e-9)
        XCTAssertTrue(plan.reasons.contains("欠曝提亮"))
        XCTAssertFalse(plan.isNoop)
    }

    func testStrengthScalesAdjustments() {
        let under = stats(p50: 0.20, p95: 0.80, p99: 0.80, clippedHigh: 0.01)

        let light = DevelopPlan.make(from: under, strength: .light)
        let standard = DevelopPlan.make(from: under, strength: .standard)
        let strong = DevelopPlan.make(from: under, strength: .strong)

        XCTAssertEqual(light.exposureEV, standard.exposureEV * 0.55, accuracy: 1e-9)
        XCTAssertEqual(strong.exposureEV, standard.exposureEV * 1.35, accuracy: 1e-9)
        XCTAssertLessThan(light.exposureEV, standard.exposureEV)
        XCTAssertLessThan(standard.exposureEV, strong.exposureEV)
    }

    func testExposureIsCappedAtHalfStop() {
        // 8bit JPEG 提亮超过 0.5EV，暗部就开始断层
        let veryUnder = stats(p50: 0.0, p95: 0.80, p99: 0.80, clippedHigh: 0.01)
        for strength in [DevelopStrength.standard, .strong] {
            let plan = DevelopPlan.make(from: veryUnder, strength: strength)
            XCTAssertEqual(plan.exposureEV, DevelopPlan.Cap.exposureEV, accuracy: 1e-9,
                           "硬上限不能被强度系数突破（\(strength.rawValue)）")
        }
    }

    // MARK: - 高光滚降

    func testClippedHighlightsGetRolledOff() {
        let blown = stats(p50: 0.5, p95: 0.99, p99: 0.99, clippedHigh: 0.05)
        let plan = DevelopPlan.make(from: blown, strength: .standard)

        XCTAssertEqual(plan.highlight, 1.0, accuracy: 1e-9, "大面积死白应当顶到上限")
        XCTAssertTrue(plan.reasons.contains("高光滚降"))
        XCTAssertLessThan(plan.highlightEV, 0)
    }

    func testNoHighlightWorkWithoutClipping() {
        let clean = stats(p50: 0.5, p99: 0.90, clippedHigh: 0)
        let plan = DevelopPlan.make(from: clean, strength: .standard)
        XCTAssertEqual(plan.highlight, 0, "没有溢出的图不许压高光")
    }

    // MARK: - 阴影抬升

    func testCrushedShadowsGetLifted() {
        let dark = stats(p50: 0.30, p95: 0.90, deepShadow: 0.5)
        let plan = DevelopPlan.make(from: dark, strength: .standard)

        XCTAssertEqual(plan.shadow, (0.5 - 0.18) * 2.2, accuracy: 1e-9)
        XCTAssertTrue(plan.reasons.contains("阴影抬升"))
        XCTAssertGreaterThan(plan.shadowEV, 0)
    }

    // MARK: - 白平衡纠偏

    func testCastIsPartiallyCorrected() {
        let cast = stats(neutralRatio: 0.1, castRG: 0.1, castBG: -0.1)
        let plan = DevelopPlan.make(from: cast, strength: .standard)

        // 只回退 45%：留住配方本身的色偏倾向
        XCTAssertEqual(plan.gainR, 1 - 0.1 * 0.45, accuracy: 1e-9)
        XCTAssertEqual(plan.gainB, 1 + 0.1 * 0.45, accuracy: 1e-9)
        XCTAssertTrue(plan.reasons.contains("白平衡纠偏"))
    }

    func testCastIsIgnoredWithoutNeutralAnchor() {
        let noAnchor = stats(neutralRatio: 0.0, castRG: 0.5, castBG: 0.5)
        let plan = DevelopPlan.make(from: noAnchor, strength: .standard)
        XCTAssertEqual(plan.gainR, 1, "没有中性区当锚点就是瞎猜")
        XCTAssertEqual(plan.gainB, 1)
    }

    func testWhiteBalanceGainIsCapped() {
        // 红通道往负方向拉、蓝通道往正方向拉，两边都撞到 ±0.045 的硬上限
        let strongCast = stats(neutralRatio: 0.2, castRG: 0.5, castBG: -0.5)
        let plan = DevelopPlan.make(from: strongCast, strength: .strong)

        XCTAssertEqual(plan.gainR, 1 - DevelopPlan.Cap.wbGain, accuracy: 1e-9)
        XCTAssertEqual(plan.gainB, 1 + DevelopPlan.Cap.wbGain, accuracy: 1e-9)
    }

    // MARK: - 微小调整归零

    func testTinyAdjustmentsAreZeroedOut() {
        // 欠曝 0.06EV，轻档乘 0.55 后只剩 0.033EV —— 动了也看不出来，不如不动
        let slightlyUnder = stats(p50: 0.31, p95: 0.90, clippedHigh: 0)
        let plan = DevelopPlan.make(from: slightlyUnder, strength: .light)
        XCTAssertEqual(plan.exposureEV, 0)
        XCTAssertTrue(plan.reasons.isEmpty, "归零后不能保留「已调整」的理由")
        XCTAssertTrue(plan.isNoop)
    }

    // MARK: - 人话摘要

    func testSummaryUsesStops() {
        let under = stats(p50: 0.20, p95: 0.80, p99: 0.80, clippedHigh: 0.01)
        let plan = DevelopPlan.make(from: under, strength: .standard)

        XCTAssertTrue(plan.summary.contains("曝光 +0.3EV"), "实际是 \(plan.summary)")
        XCTAssertTrue(plan.summary.contains("高光"), "实际是 \(plan.summary)")
        XCTAssertTrue(plan.asciiTag.hasPrefix("fujilive: "))
        XCTAssertTrue(plan.asciiTag.contains("ev+0.28"), "实际是 \(plan.asciiTag)")
    }

    func testCapsAreConservative() {
        XCTAssertEqual(DevelopPlan.Cap.exposureEV, 0.5)
        XCTAssertEqual(DevelopPlan.Cap.wbGain, 0.045)
    }
}