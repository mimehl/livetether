//
//  RawAdjustments.swift
//  FujiLive
//
//  RAW 编辑器里「用户能动的东西」全部收在这一个值类型里。
//
//  设计原则和 DevelopPlan 一致：
//    · 每一项都有硬上限，UI 滑块只是「在范围内取值」，不能绕过 clamp
//    · 全部可 Codable —— sidecar JSON 要能原样存回去，下次打开接着调
//    · 中性值 = 什么都不做（模拟 PROVIA + 强度 0 + 参数全 0）
//
//  注意：这里的参数不参与「直出」（AutoDevelop）。RAW 编辑是独立的一条线：
//  用户在相机上拍 RAW、留下一份原件，后期再决定要用哪种胶片模拟。
//

import Foundation

// MARK: - 胶片模拟

/// 可切换的胶片模拟（近似实现，命名沿用富士官方写法）。
///
/// 真机内部是私有 3D LUT，无法逐像素复刻；这里用「影调曲线 + 通道矩阵 +
/// 饱和度 + 白平衡偏置 + 颗粒」的组合去逼近，界面上会明确标注「近似」。
enum RawSimID: String, CaseIterable, Codable, Identifiable {

    case provia
    case velvia
    case astia
    case classicChrome
    case classicNeg
    case proNegStandard
    case proNegHigh
    case eterna
    case acros
    case monochrome
    case sepia
    case nostalgicNeg
    case bleachBypass
    case realaAce

    var id: String { rawValue }

    /// 官方写法。UI 上直接显示这个，不改名、不翻译。
    var title: String {
        switch self {
        case .provia:         return "PROVIA / STANDARD"
        case .velvia:         return "VELVIA / VIVID"
        case .astia:          return "ASTIA / SOFT"
        case .classicChrome:  return "CLASSIC CHROME"
        case .classicNeg:     return "CLASSIC Neg."
        case .proNegStandard: return "PRO Neg. Std"
        case .proNegHigh:     return "PRO Neg. Hi"
        case .eterna:         return "ETERNA"
        case .acros:          return "ACROS"
        case .monochrome:     return "MONOCHROME"
        case .sepia:          return "SEPIA"
        case .nostalgicNeg:   return "NOSTALGIC Neg."
        case .bleachBypass:   return "ETERNA BLEACH BYPASS"
        case .realaAce:       return "REALA ACE"
        }
    }

    /// 列表卡片上的一行小字：说清楚这个近似「偏哪边」，别让用户以为和机内一模一样。
    var hint: String {
        switch self {
        case .provia:         return String(localized: "中性基准 · 最接近原色")
        case .velvia:         return String(localized: "高饱和 · 高对比 · 风光色")
        case .astia:          return String(localized: "柔和 · 肤色优先")
        case .classicChrome:  return String(localized: "低饱和 · 偏冷 · 纪实感")
        case .classicNeg:     return String(localized: "高对比 · 暗部偏暖")
        case .proNegStandard: return String(localized: "低饱和 · 肤色自然")
        case .proNegHigh:     return String(localized: "低饱和 · 反差略高")
        case .eterna:         return String(localized: "电影感 · 低饱和 · 平高光")
        case .acros:          return String(localized: "黑白高反差 · 细腻灰阶")
        case .monochrome:     return String(localized: "标准黑白 · 偏中性")
        case .sepia:          return String(localized: "棕褐单色 · 复古")
        case .nostalgicNeg:   return String(localized: "琥珀色 · 暖调怀旧")
        case .bleachBypass:   return String(localized: "高反差 · 低饱和电影感")
        case .realaAce:       return String(localized: "均衡 · 亮部自然")
        }
    }

    var isMonochrome: Bool {
        switch self {
        case .acros, .monochrome, .sepia: return true
        default: return false
        }
    }
}

// MARK: - 调整参数

struct RawAdjustments: Codable, Equatable {

    // MARK: 模拟

    var filmSim: RawSimID = .provia
    /// 模拟强度 0...100。0 = 完全中性（逐像素等于未套模拟的 RAW 渲染）。
    var simStrength: Double = 100

    // MARK: RAW 域（交给 CIRAWFilter 做，信息保留最多）

    /// 曝光补偿，单位 EV。-2...+2
    var exposureEV: Double = 0
    /// 色温偏置，-100...+100（映射到相对机内白平衡的 ±1500K 左右）
    var temperature: Double = 0
    /// 色调偏置（绿/品红），-100...+100
    var tint: Double = 0
    /// 高光恢复 0...100。iOS 26+ 会真正走 CIRAWFilter 的 highlight recovery
    var highlight: Double = 0

    // MARK: 影调

    /// 暗部提亮 0...100（黑点锁死，不拉黑场）
    var shadow: Double = 0
    /// 对比度 -50...+50
    var contrast: Double = 0
    /// 饱和度 -50...+50（黑白模拟下无效，UI 上置灰）
    var saturation: Double = 0
    /// 清晰度 -50...+50（局部对比，模拟机内 Clarity）
    var clarity: Double = 0

    // MARK: 质感

    /// 颗粒 0...100（按输出像素尺寸归一化，预览与成片一致）
    var grain: Double = 0
    /// 暗角 0...100
    var vignette: Double = 0

    // MARK: - 中性

    static let neutral = RawAdjustments()

    var isNeutral: Bool { self == .neutral }

    /// 只和「模拟」有关的判断：RAW 下用于决定要不要走完整色彩链
    var isLookNeutral: Bool {
        filmSim == .provia && simStrength < 0.5
    }

    var simStrengthFraction: Double {
        Self.clamp(simStrength, 0, 100) / 100
    }

    // MARK: - 限幅

    /// 硬上限。所有进入渲染管线的参数都必须先过这里。
    enum Cap {
        static let exposureEV: Double = 2.0
        static let temperature: Double = 100.0
        static let tint: Double = 100.0
        static let highlight: Double = 100.0
        static let shadow: Double = 100.0
        static let contrast: Double = 50.0
        static let saturation: Double = 50.0
        static let clarity: Double = 50.0
        static let grain: Double = 100.0
        static let vignette: Double = 100.0
        static let simStrength: Double = 100.0
    }

    /// 把越界值夹回合法区间。任何 UI 之外写进来的参数也要过这一道。
    func clamped() -> RawAdjustments {
        var out = self
        out.exposureEV = Self.clamp(out.exposureEV, -Cap.exposureEV, Cap.exposureEV)
        out.temperature = Self.clamp(out.temperature, -Cap.temperature, Cap.temperature)
        out.tint = Self.clamp(out.tint, -Cap.tint, Cap.tint)
        out.highlight = Self.clamp(out.highlight, 0, Cap.highlight)
        out.shadow = Self.clamp(out.shadow, 0, Cap.shadow)
        out.contrast = Self.clamp(out.contrast, -Cap.contrast, Cap.contrast)
        out.saturation = Self.clamp(out.saturation, -Cap.saturation, Cap.saturation)
        out.clarity = Self.clamp(out.clarity, -Cap.clarity, Cap.clarity)
        out.grain = Self.clamp(out.grain, 0, Cap.grain)
        out.vignette = Self.clamp(out.vignette, 0, Cap.vignette)
        out.simStrength = Self.clamp(out.simStrength, 0, Cap.simStrength)
        return out
    }

    /// 恢复默认（保留当前模拟）：编辑器里的「重置」按钮用。
    mutating func resetAdjustments() {
        let sim = filmSim
        let strength = simStrength
        self = .neutral
        filmSim = sim
        simStrength = strength
    }

    /// 全部恢复，包括模拟。
    mutating func resetAll() {
        self = .neutral
    }

    static func clamp(_ value: Double, _ lower: Double, _ upper: Double) -> Double {
        guard value.isFinite else { return lower > 0 ? lower : 0 }
        return Swift.min(upper, Swift.max(lower, value))
    }
}