//
//  AutoDevelop.swift
//  FujiLive
//
//  自动 P 图直出 —— M1（智能跳过 + 影调补偿 + 强度档位）
//
//  四条铁律（见 docs/自动P图直出-需求分析.md 3.3）在这里落成代码：
//
//   1. 能不改就不改 —— 所有指标都在阈值内时，直接返回**输入的原始字节**，
//      一个像素都不重编码。这是最重要的一条：富士用户最怕"我明明直出很好看，
//      你给我改了"。
//   2. 色彩默认不动 —— M1 不碰色相、饱和度、曲线形状，只做曝光/高光/阴影，
//      外加一次幅度很小的白平衡纠偏（有中性锚点才做，且只回退 45%）。
//   3. 只做补偿不做创作 —— 每一项都有硬上限，算出来超了就砍到上限，
//      绝不硬拉；砍完还不够就承认"这张救不了"，不去伪造。
//   4. 参数可回溯 —— 计划写成 JSON sidecar 存本地，原图（可选）留底。
//
//  为什么输入只有 8bit：机内 JPEG 是 4:2:0 8bit，所以高光恢复上限就 0.3~0.5EV，
//  再拉必出色带。RAW 路线（M4）才能突破，这里按 JPEG 的物理极限设上限。
//

import Foundation
import CoreImage
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import UIKit

// MARK: - 强度

/// 自动修图的强度档位。默认「轻」—— 要的是风味不变，不是好看。
enum DevelopStrength: String, CaseIterable, Identifiable, Codable {
    case off
    case light
    case standard
    case strong

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off:      return String(localized: "关")
        case .light:    return String(localized: "轻")
        case .standard: return String(localized: "标准")
        case .strong:   return String(localized: "强")
        }
    }

    var subtitle: String {
        switch self {
        case .off:      return String(localized: "只分析不动手，等同于原图直存")
        case .light:    return String(localized: "默认。只补明显不足的地方")
        case .standard: return String(localized: "按上限的一半处理")
        case .strong:   return String(localized: "顶到硬上限，仍然不碰色彩")
        }
    }

    /// 施加在「算出来的修正量」上的系数。
    /// 注意乘完还要再过一遍硬上限 —— 系数只是把幅度压小，不是允许超限。
    var factor: Double {
        switch self {
        case .off:      return 0
        case .light:    return 0.55
        case .standard: return 1.0
        case .strong:   return 1.35
        }
    }

    var icon: String {
        switch self {
        case .off:      return "minus.circle"
        case .light:    return "leaf"
        case .standard: return "slider.horizontal.3"
        case .strong:   return "flame"
        }
    }
}

// MARK: - 体检结果

/// 一张图的体检数据。全部来自一张 384 长边的缩略图 ——
/// 判断"要不要动"不需要全分辨率，用全图反而慢十倍。
struct ImageStats: Codable, Equatable {
    /// 平均亮度 0...1
    var meanLuma: Double = 0.5
    /// 亮度分位（0...1）
    var p01: Double = 0
    var p05: Double = 0
    var p50: Double = 0.5
    var p95: Double = 0.95
    var p99: Double = 1.0

    /// 高光溢出（亮度 ≥ 250/255）占比
    var clippedHigh: Double = 0
    /// 死黑（亮度 ≤ 5/255）占比
    var crushedShadow: Double = 0
    /// 暗部堆积（亮度 ≤ 40/255）占比
    var deepShadow: Double = 0

    /// 平均饱和度 0...1（M1 不用，留着给 M3 判 Velvia）
    var satMean: Double = 0
    /// 近似中性像素占比 —— 白平衡能不能纠，全看这个有没有过线
    var neutralRatio: Double = 0
    /// 中性区里的偏色量，正数代表偏红/偏黄（-1...1）
    var castRG: Double = 0
    var castBG: Double = 0

    /// 肤色像素占比（M2 人脸分区要用，这里先记下来）
    var skinRatio: Double = 0
    /// 边缘能量 0...1，用于判断"这张本来锐不锐"
    var edgeEnergy: Double = 0

    /// 给日志和界面用的一句话
    var brief: String {
        String(format: "中间调 %.2f · 高光溢出 %.1f%% · 暗部 %.0f%% · 偏色 %+.3f/%+.3f",
               p50, clippedHigh * 100, deepShadow * 100, castRG, castBG)
    }
}

// MARK: - 处理计划

/// 一张图要做什么。全部是增量，0 表示不动。
struct DevelopPlan: Codable, Equatable {
    /// 曝光补偿，只提不压，0...+0.5
    var exposureEV: Double = 0
    /// 高光滚降强度 0...1（映射到曲线肩部的下压量）
    var highlight: Double = 0
    /// 阴影抬升强度 0...1（映射到曲线趾部的抬升量，黑点锁死）
    var shadow: Double = 0
    /// 通道增益，1 表示不动
    var gainR: Double = 1
    var gainG: Double = 1
    var gainB: Double = 1
    /// 触发了哪几项
    var reasons: [String] = []

    /// 什么都不做。这时上层必须直接输出原始字节，不要走重编码。
    var isNoop: Bool {
        abs(exposureEV) < 0.01
            && highlight < 0.01
            && shadow < 0.01
            && abs(gainR - 1) < 0.002
            && abs(gainB - 1) < 0.002
    }

    /// 曲线肩部实际压掉了多少 —— 白点从 1.0 压到 1 - 0.09h
    var highlightEV: Double {
        guard highlight >= 0.01 else { return 0 }
        return log2(Self.linear(1 - 0.09 * highlight))
    }

    /// 曲线趾部实际抬了多少 —— 取 25% 灰这个点算，人眼对它最敏感
    var shadowEV: Double {
        guard shadow >= 0.01 else { return 0 }
        return log2(Self.linear(0.25 + 0.045 * shadow) / Self.linear(0.25))
    }

    private static func linear(_ v: Double) -> Double {
        let x = min(1, max(0, v))
        return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
    }

    /// 一行摘要，写进相册卡片的备注、日志、EXIF UserComment。
    ///
    /// 全部换算成 EV —— 摄影师看得懂的只有这个单位。写「高光 -9%」得让人自己
    /// 去想这算多还是少，写「高光 −0.3EV」一眼就知道动了多少。
    var summary: String {
        guard !isNoop else { return "未改动" }
        var parts: [String] = []
        if abs(exposureEV) >= 0.01 {
            parts.append(String(format: "曝光 %+.1fEV", exposureEV))
        }
        if highlightEV < -0.01 {
            parts.append(String(format: "高光 %.1fEV", highlightEV))
        }
        if shadowEV > 0.01 {
            parts.append(String(format: "阴影 %+.1fEV", shadowEV))
        }
        if abs(gainR - 1) >= 0.002 || abs(gainB - 1) >= 0.002 {
            parts.append(String(format: "白平衡 R%+.0f%% B%+.0f%%",
                                (gainR - 1) * 100, (gainB - 1) * 100))
        }
        return parts.joined(separator: " · ")
    }

    /// 存进 EXIF 的纯 ASCII 版本（相机和桌面软件看得懂，中文在某些 exiftool 版本里会乱码）
    var asciiTag: String {
        guard !isNoop else { return "fujilive: untouched" }
        var parts: [String] = []
        if abs(exposureEV) >= 0.01 { parts.append(String(format: "ev%+.2f", exposureEV)) }
        if highlight >= 0.01 { parts.append(String(format: "hi%.2f", highlight)) }
        if shadow >= 0.01 { parts.append(String(format: "sh%.2f", shadow)) }
        if abs(gainR - 1) >= 0.002 || abs(gainB - 1) >= 0.002 {
            parts.append(String(format: "wb%+.3f/%+.3f", gainR - 1, gainB - 1))
        }
        return "fujilive: " + parts.joined(separator: " ")
    }
}

// MARK: - 规则

extension DevelopPlan {

    /// 硬上限。所有修正量最终都会被夹到这里面 —— 铁律 3 就是这几行。
    enum Cap {
        static let exposureEV = 0.5        // 8bit JPEG 提亮超过 0.5EV 暗部就开始断层
        static let highlight = 1.0
        static let shadow = 1.0
        static let wbGain = 0.045         // 约 ±1.5 格，比需求里的 ±2 格更保守
    }

    /// 体检结果 → 处理计划。
    ///
    /// 阈值刻意设得"迟钝"：宁可漏修，不要错修。
    static func make(from s: ImageStats, strength: DevelopStrength) -> DevelopPlan {
        var plan = DevelopPlan()
        let f = strength.factor
        guard f > 0 else { return plan }

        // —— 0. 低调构图识别 ——
        //
        // 「大部分像素很暗 + 高光保留得很好」＝ 刻意的暗调：夜景、暗调人像、舞台灯。
        // 这种图的暗是构图，不是欠曝 —— 提亮和抬阴影都会把气氛毁成灰蒙蒙的一片。
        //
        // 真实案例（22:46 那张笔记本屏幕打光的人像）：p50=0.05、deepShadow=0.74、
        // p95=0.59、p99=0.95，被旧规则判成「严重欠曝」硬加了 +0.5EV。
        // 真·欠曝的照片是三个分位一起塌：p95 会掉到 0.4 以下，不会留着一截亮部。
        let isLowKey = s.p50 < 0.25 && s.deepShadow > 0.55 && s.p95 >= 0.55

        // —— 1. 欠曝提亮 ——
        // 只看中间调，且整体没到白顶。
        //
        // 门槛为什么不是「零溢出」：任何一张正常照片都有几个像素被灯/窗打到 255，
        // 实测那张 ISO3200 的室内样张就有 3.4% 溢出但 p95 只有 0.80 —— 那是局部
        // 高光，不是整体过曝，拦掉提亮反而让整张欠曝的图救不回来。
        // 所以判据改成两条：亮部整体没顶（p95 < 0.93）且溢出不是一大片（< 8%）。
        if !isLowKey, s.p50 < 0.34, s.p95 < 0.93, s.clippedHigh < 0.08 {
            let need = (0.34 - s.p50) * 2.0
            if need > 0.03 {
                plan.exposureEV = need
                plan.reasons.append("欠曝提亮")
            }
        }

        // —— 2. 高光滚降 ——
        // 只在确实有溢出（或接近溢出）时动。这不是"恢复"，8bit 里没有数据可恢复，
        // 只是把肩部压下来，让死白看起来不那么硬。
        if s.clippedHigh > 0.004 || s.p99 > 0.985 {
            let over = max(s.clippedHigh - 0.004, 0) * 18 + max(s.p99 - 0.985, 0) * 6
            plan.highlight = min(1.0, 0.30 + over)
            plan.reasons.append("高光滚降")
        }

        // —— 3. 阴影抬升 ——
        // 暗部糊成一团才动；黑点永远锁在 0，所以只是抬曲线趾部，不是拉黑场。
        // 已经整体提亮 0.35EV 以上的图不再叠一次，否则暗部会发灰。
        // 低调构图同样跳过：暗部大片是刻意的，抬起来整张就废了。
        if !isLowKey, s.deepShadow > 0.20, s.p50 < 0.40, plan.exposureEV < 0.35 {
            let need = (s.deepShadow - 0.18) * 2.2
            if need > 0.05 {
                plan.shadow = min(1.0, need)
                plan.reasons.append("阴影抬升")
            }
        }

        // —— 4. 白平衡纠偏 ——
        // 两条门槛：
        //   a) 必须有足够多的近似中性像素当锚点，没有锚点就是瞎猜；
        //   b) 偏差要大到不可能是配方故意的暖调（富士很多配方本来就把 WB 往暖/冷推）。
        if s.neutralRatio > 0.02, abs(s.castRG) > 0.025 || abs(s.castBG) > 0.030 {
            // 只回退 45%：留住配方本身的色偏倾向，只去掉"明显跑偏"的那部分
            plan.gainR = 1 - s.castRG * 0.45
            plan.gainB = 1 - s.castBG * 0.45
            if abs(plan.gainR - 1) >= 0.002 || abs(plan.gainB - 1) >= 0.002 {
                plan.reasons.append("白平衡纠偏")
            }
        }

        // —— 强度系数 ——
        plan.exposureEV *= f
        plan.highlight *= f
        plan.shadow *= f
        plan.gainR = 1 + (plan.gainR - 1) * f
        plan.gainB = 1 + (plan.gainB - 1) * f

        // —— 硬上限 ——
        plan.exposureEV = min(Cap.exposureEV, max(0, plan.exposureEV))
        plan.highlight = min(Cap.highlight, max(0, plan.highlight))
        plan.shadow = min(Cap.shadow, max(0, plan.shadow))
        plan.gainR = min(1 + Cap.wbGain, max(1 - Cap.wbGain, plan.gainR))
        plan.gainB = min(1 + Cap.wbGain, max(1 - Cap.wbGain, plan.gainB))

        // 小到看不见的量直接归零，避免"动了但看不出来"这种最糟的结果
        if abs(plan.exposureEV) < 0.05 { plan.exposureEV = 0 }
        if plan.highlight < 0.10 { plan.highlight = 0 }
        if plan.shadow < 0.10 { plan.shadow = 0 }
        if abs(plan.gainR - 1) < 0.004 { plan.gainR = 1 }
        if abs(plan.gainB - 1) < 0.004 { plan.gainB = 1 }

        if plan.isNoop { plan.reasons = [] }
        return plan
    }
}

// MARK: - 处理结果

struct DevelopOutcome {
    /// 输出的 JPEG 字节。跳过时**就是输入的同一份字节**，没有重编码。
    /// （唯一例外：开了水印而影调判定跳过 —— 那时会为了画水印编码一次。）
    let data: Data
    let plan: DevelopPlan
    let stats: ImageStats?
    let strength: DevelopStrength
    let wasSkipped: Bool
    let elapsed: TimeInterval
    let pixelWidth: Int
    let pixelHeight: Int
    /// 成片上画了水印
    var watermarked: Bool = false

    /// 卡片上显示的那行备注
    var note: String {
        let mark = watermarked ? " · 水印" : ""
        if wasSkipped { return "未改动 · 原图直出" + mark }
        return String(localized: "\(strength.title)修 · \(plan.summary)") + mark
    }
}

// MARK: - 处理器

/// 一张照片的自动直出。同步接口，调用方自己扔到后台线程 ——
/// 26MP 走 Core Image 大约 0.3~0.9 秒，绝不能放在主线程上。
///
/// `@unchecked Sendable` 的依据：除了不可变的 `context` / 色彩空间，没有任何
/// 可变状态；`CIContext.createCGImage` 本身是线程安全的。所以它可以被
/// `Task.detached` 安全地在后台线程调用。
final class AutoDeveloper: @unchecked Sendable {

    static let shared = AutoDeveloper()

    private let context: CIContext = {
        // sRGB 工作空间：富士 JPEG 是 sRGB/AdobeRGB，落到 sRGB 上做影调最不容易偏
        let cs = CGColorSpace(name: CGColorSpace.sRGB)
        return CIContext(options: [.cacheIntermediates: false,
                                   .workingColorSpace: cs as Any])
    }()

    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)

    // MARK: 预热

    /// 第一次跑 Core Image 要编译滤镜、建 Metal 管线。实测第一次调用比之后慢
    /// 4~5 倍（1.4s 对 0.3s），这笔钱不该让按下快门的那一次来付。
    /// 切到「直出」模式时在后台预热一次，之后就都是热的。
    func warmUp() {
        let tiny = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5))
            .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
        let out = tiny
            .applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0.00, y: 0.00),
                "inputPoint1": CIVector(x: 0.25, y: 0.27),
                "inputPoint2": CIVector(x: 0.55, y: 0.556),
                "inputPoint3": CIVector(x: 0.85, y: 0.82),
                "inputPoint4": CIVector(x: 1.00, y: 0.93),
            ])
            .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.2])
        _ = context.createCGImage(out, from: out.extent, format: .RGBA8, colorSpace: srgb)
    }

    // MARK: 入口

    /// 把一张相机 JPEG 变成「直出」。
    ///
    /// - 分析失败（读不出来、没有缩略图）→ 返回 nil，调用方退回原图直存。
    ///   分析不了就不动，这是唯一安全的选择。
    /// - 判定为不需要动 → `wasSkipped = true`，`data` 与输入完全相同。
    /// - 开了水印 → 水印画在影调之后（最终色彩空间里），并且**只编码一次**。
    func develop(jpeg data: Data,
                 strength: DevelopStrength,
                 watermark: WatermarkSettings? = nil) -> DevelopOutcome? {
        let started = Date()

        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }

        let width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = props[kCGImagePropertyPixelHeight] as? Int ?? 0

        // 墨色（白字还是黑字）只在这里算一次。后面无论走「原图加水印」
        // 还是「影调 + 水印」，用的都是同一个结论，不会自相矛盾。
        let stamp: WatermarkStamp? = {
            guard let watermark, watermark.enabled, watermark.hasAnyContent else { return nil }
            let probe: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 256,
            ]
            let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, probe as CFDictionary)
            // 胶片模拟不在 ImageIO 的 properties 里，只在富士 MakerNote 的字节里。
            // 以前这里用 PhotoMeta(props:) —— 于是直出成片水印上的「胶片模拟」
            // 永远是空的，而 Live 图路径用 PhotoMeta.read(from:) 一直是对的。
            // 只有真的勾了这一项才去扫字节（一张 26MP JPEG 扫一遍不便宜）。
            var meta = PhotoMeta(props: props)
            if watermark.showFilmSim {
                meta.filmSim = FujiFilmSim.read(from: data) ?? ""
            }
            return WatermarkRenderer.stamp(settings: watermark,
                                           meta: meta,
                                           sampling: thumb)
        }()

        // 体检：0.02 秒，缩略图足够
        guard let stats = Self.statistics(from: source) else {
            let marked = Self.stampInPlace(data, stamp: stamp)
            return DevelopOutcome(data: marked.data, plan: DevelopPlan(), stats: nil,
                                  strength: strength, wasSkipped: true,
                                  elapsed: Date().timeIntervalSince(started),
                                  pixelWidth: marked.width ?? width,
                                  pixelHeight: marked.height ?? height,
                                  watermarked: marked.applied)
        }

        let plan = DevelopPlan.make(from: stats, strength: strength)

        // ★ 铁律 1：不需要动就一个字节都不动。
        //   唯一的例外是水印 —— 用户明确要求画上去，那就必须重编码一次。
        if plan.isNoop {
            let marked = Self.stampInPlace(data, stamp: stamp)
            return DevelopOutcome(data: marked.data, plan: plan, stats: stats,
                                  strength: strength, wasSkipped: true,
                                  elapsed: Date().timeIntervalSince(started),
                                  pixelWidth: marked.width ?? width,
                                  pixelHeight: marked.height ?? height,
                                  watermarked: marked.applied)
        }

        guard let out = render(source: source, props: props, plan: plan, stamp: stamp) else {
            let marked = Self.stampInPlace(data, stamp: stamp)
            return DevelopOutcome(data: marked.data, plan: DevelopPlan(), stats: stats,
                                  strength: strength, wasSkipped: true,
                                  elapsed: Date().timeIntervalSince(started),
                                  pixelWidth: marked.width ?? width,
                                  pixelHeight: marked.height ?? height,
                                  watermarked: marked.applied)
        }

        return DevelopOutcome(data: out.data, plan: plan, stats: stats,
                              strength: strength, wasSkipped: false,
                              elapsed: Date().timeIntervalSince(started),
                              pixelWidth: out.width, pixelHeight: out.height,
                              watermarked: out.watermarked)
    }

    /// 「原图 + 水印」。水印失败时原样返回输入 —— 绝不能因为画不上水印就丢片。
    private static func stampInPlace(_ data: Data, stamp: WatermarkStamp?)
        -> (data: Data, width: Int?, height: Int?, applied: Bool) {
        guard let stamp else { return (data, nil, nil, false) }
        guard let marked = WatermarkRenderer.apply(jpeg: data, stamp: stamp) else {
            DebugLog.shared.add("水印：叠加失败，输出未加水印的原图")
            return (data, nil, nil, false)
        }
        let size = Self.pixelSize(of: marked)
        return (marked, size?.width, size?.height, true)
    }

    private static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (w, h)
    }

    // MARK: 体检

    /// 384 长边的缩略图就够判断"要不要动"了。
    /// 顺手用 `CreateThumbnailWithTransform`，方向问题一并解决。
    static func statistics(from source: CGImageSource) -> ImageStats? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 384,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }

        let w = thumb.width
        let h = thumb.height
        guard w > 8, h > 8 else { return nil }

        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &buffer,
                                  width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: cs,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(thumb, in: CGRect(x: 0, y: 0, width: w, height: h))

        var hist = [Int](repeating: 0, count: 256)
        var satSum = 0.0
        var lumaSum = 0.0
        var neutralR = 0.0, neutralG = 0.0, neutralB = 0.0
        var neutralCount = 0
        var skinCount = 0
        let total = w * h

        for i in stride(from: 0, to: buffer.count, by: 4) {
            let r = Int(buffer[i])
            let g = Int(buffer[i + 1])
            let b = Int(buffer[i + 2])

            let y = 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)
            lumaSum += y
            hist[min(255, max(0, Int(y)))] += 1

            let mx = max(r, g, b), mn = min(r, g, b)
            if mx > 0 { satSum += Double(mx - mn) / Double(mx) }

            // 中性像素：低饱和 + 中间亮度。白平衡锚点就从这里来。
            if mx > 0, Double(mx - mn) / Double(mx) < 0.09, y > 55, y < 225 {
                neutralR += Double(r); neutralG += Double(g); neutralB += Double(b)
                neutralCount += 1
            }

            // 经典肤色判据（Kovac）：够亮、R 最大、R-G 在合理区间、不是灰
            if r > 95, g > 40, b > 20, r > g, r > b,
               (mx - mn) > 15, abs(r - g) > 15, (r - g) < 120 {
                skinCount += 1
            }
        }

        var stats = ImageStats()
        stats.meanLuma = lumaSum / Double(total) / 255.0
        stats.satMean = satSum / Double(total)

        func percentile(_ p: Double) -> Double {
            let target = Int(Double(total) * p)
            var acc = 0
            for i in 0..<256 {
                acc += hist[i]
                if acc >= target { return Double(i) / 255.0 }
            }
            return 1
        }
        stats.p01 = percentile(0.01)
        stats.p05 = percentile(0.05)
        stats.p50 = percentile(0.50)
        stats.p95 = percentile(0.95)
        stats.p99 = percentile(0.99)

        stats.clippedHigh = Double(hist[250...255].reduce(0, +)) / Double(total)
        stats.crushedShadow = Double(hist[0...5].reduce(0, +)) / Double(total)
        stats.deepShadow = Double(hist[0...40].reduce(0, +)) / Double(total)

        if neutralCount > total / 200 {
            stats.neutralRatio = Double(neutralCount) / Double(total)
            stats.castRG = (neutralR - neutralG) / Double(neutralCount) / 255.0
            stats.castBG = (neutralB - neutralG) / Double(neutralCount) / 255.0
        }

        stats.skinRatio = Double(skinCount) / Double(total)
        stats.edgeEnergy = edgeEnergy(buffer: buffer, width: w, height: h)
        return stats
    }

    /// 一个便宜的边缘能量估计（拉普拉斯绝对值均值，按亮度归一）。
    /// M1 只记录不用；M2 的自适应锐化会拿它当依据。
    private static func edgeEnergy(buffer: [UInt8], width w: Int, height h: Int) -> Double {
        guard w > 2, h > 2 else { return 0 }
        var sum = 0.0
        var count = 0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                func luma(_ x: Int, _ y: Int) -> Double {
                    let o = (y * w + x) * 4
                    return 0.2126 * Double(buffer[o]) + 0.7152 * Double(buffer[o + 1]) + 0.0722 * Double(buffer[o + 2])
                }
                let c = luma(x, y)
                let lap = abs(4 * c - luma(x - 1, y) - luma(x + 1, y) - luma(x, y - 1) - luma(x, y + 1))
                sum += lap
                count += 1
            }
        }
        guard count > 0 else { return 0 }
        // 除以 255 再乘个系数，落到 0...1 附近便于比较
        return min(1.0, sum / Double(count) / 255.0 * 4)
    }

    // MARK: 渲染

    private func render(source: CGImageSource,
                        props: [CFString: Any],
                        plan: DevelopPlan,
                        stamp: WatermarkStamp? = nil)
        -> (data: Data, width: Int, height: Int, watermarked: Bool)? {
        guard let cg = CGImageSourceCreateImageAtIndex(
            source, 0, [kCGImageSourceShouldCache: false] as CFDictionary
        ) else { return nil }

        let orientation = (props[kCGImagePropertyOrientation] as? UInt32) ?? 1

        var image = CIImage(cgImage: cg)
        // 方向先烘进像素，输出时统一标成 1，避免某些看图软件把修正后的图又转一次
        if orientation != 1 {
            image = image.oriented(forExifOrientation: Int32(orientation))
        }

        // 1) 白平衡：通道增益。放在最前面，后面的曲线才是对"已经纠正过的"影调做压缩
        if abs(plan.gainR - 1) >= 0.002 || abs(plan.gainB - 1) >= 0.002 {
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: plan.gainR, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: plan.gainG, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: plan.gainB, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        }

        // 2) 曝光：只提不压
        if plan.exposureEV > 0.01 {
            image = image.applyingFilter("CIExposureAdjust", parameters: [
                kCIInputEVKey: plan.exposureEV,
            ])
        }

        // 3) 影调曲线：肩部下压 + 趾部抬升，黑点锁死
        if plan.highlight >= 0.01 || plan.shadow >= 0.01 {
            let h = plan.highlight
            let s = plan.shadow
            // 5 个控制点，全部单调递增，CIToneCurve 的样条不会回头
            //   0.00 → 0.00                     黑点不动
            //   0.25 → 0.25 + 0.045s            趾部轻抬（+0.045 ≈ 阴影 +4.5%）
            //   0.55 → 0.55 + 0.008s            中段几乎不动，保住整体反差
            //   0.85 → 0.85 - 0.055h            肩部开始压
            //   1.00 → 1.00 - 0.090h            白点下压，死白变"亮"而不是"爆"
            image = image.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0.00, y: 0.00),
                "inputPoint1": CIVector(x: 0.25, y: 0.25 + 0.045 * s),
                "inputPoint2": CIVector(x: 0.55, y: 0.55 + 0.008 * s),
                "inputPoint3": CIVector(x: 0.85, y: 0.85 - 0.055 * h),
                "inputPoint4": CIVector(x: 1.00, y: 1.00 - 0.090 * h),
            ])
        }

        guard let out = context.createCGImage(image, from: image.extent,
                                              format: .RGBA8, colorSpace: srgb)
        else { return nil }

        // 水印画在影调之后、编码之前：整条链只编码这一次，
        // 不会出现「先存一遍再打开加水印再存一遍」的二次压缩。
        var final = out
        var watermarked = false
        if let stamp, let baked = WatermarkRenderer.bake(into: out, stamp: stamp) {
            final = baked
            watermarked = true
        }

        var meta = Self.metadata(from: props, plan: plan)
        meta[kCGImagePropertyOrientation] = 1
        if watermarked {
            // 拍立得 / 胶片版式会把画布撑大，尺寸必须跟着改，否则看图软件会裁一刀
            meta[kCGImagePropertyPixelWidth] = final.width
            meta[kCGImagePropertyPixelHeight] = final.height
            if var exif = meta[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                exif[kCGImagePropertyExifPixelXDimension] = final.width
                exif[kCGImagePropertyExifPixelYDimension] = final.height
                meta[kCGImagePropertyExifDictionary] = exif
            }
        }

        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(dest, final, meta as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }

        return (output as Data, final.width, final.height, watermarked)
    }

    /// 尽量把原始 EXIF 带过去 —— 拍摄时间、镜头、胶片模拟、GPS 都在里面，
    /// 丢了这些照片就等于丢了出处。像素尺寸类字段不继承，让编码器自己写。
    private static func metadata(from props: [CFString: Any], plan: DevelopPlan) -> [CFString: Any] {
        var meta: [CFString: Any] = [:]

        if var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = nil
            exif[kCGImagePropertyExifPixelYDimension] = nil
            // 处理痕迹留在图里，换台机器也看得到改了哪些参数
            exif[kCGImagePropertyExifUserComment] = plan.asciiTag
            meta[kCGImagePropertyExifDictionary] = exif
        } else {
            meta[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifUserComment: plan.asciiTag]
        }

        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            meta[kCGImagePropertyTIFFDictionary] = tiff
        }
        if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] {
            meta[kCGImagePropertyGPSDictionary] = gps
        }
        if let iptc = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
            meta[kCGImagePropertyIPTCDictionary] = iptc
        }
        return meta
    }
}

// MARK: - 本地留痕

/// 直出不是"改掉原图"，而是"另存一张"。原图和参数都得能找回来：
///   · 参数 → Documents/Develop/plan-*.json（sidecar）
///   · 原图 → Documents/Originals/（默认只留最近 50 张，避免沙盒无限长大）
enum DevelopStore {

    static var developDir: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Develop", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var originalsDir: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Originals", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 一次直出的完整记录。字段都取短名，文件小、人也能读。
    struct Record: Codable, Identifiable {
        let name: String
        let at: Date
        let strength: String
        let skipped: Bool
        let elapsed: Double
        let pixelWidth: Int
        let pixelHeight: Int
        let stats: ImageStats?
        let plan: DevelopPlan
        let originalFileName: String?

        var id: String { "\(String(format: "%.3f", at.timeIntervalSince1970))-\(name)" }

        var hasOriginal: Bool { originalFileURL != nil }

        var originalFileURL: URL? {
            DevelopStore.originalFileURL(originalFileName)
        }
    }

    static func save(_ record: Record) {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let base = fmt.string(from: record.at)
        let url = developDir.appendingPathComponent("plan-\(base).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(record) else { return }
        try? data.write(to: url, options: .atomic)
        prune(developDir, keep: 200)
    }

    /// 最近若干次直出记录，新的在前。文件名是 yyyyMMdd-HHmmss-SSS，字典序即时间序。
    /// 设置页的「直出记录」用；以前这里只写不读，界面上那句「随时可以回溯」落不了地。
    static func recent(limit: Int = 60) -> [Record] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: developDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return items
            .filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("plan-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .prefix(limit)
            .compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(Record.self, from: data)
            }
    }

    /// 留底原图的实际路径；文件已被 prune 淘汰时返回 nil。
    static func originalFileURL(_ fileName: String?) -> URL? {
        guard let fileName, !fileName.isEmpty else { return nil }
        let url = originalsDir.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 原图留底。返回留底文件名，失败返回 nil（不影响主流程）。
    @discardableResult
    static func keepOriginal(_ data: Data, name: String) -> String? {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let filename = "\(fmt.string(from: Date()))-\(name)"
        let url = originalsDir.appendingPathComponent(filename)
        guard (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        prune(originalsDir, keep: 50)
        return filename
    }

    /// 只保留最近 N 个文件。按修改时间倒序，多出来的删掉。
    private static func prune(_ dir: URL, keep: Int) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        guard items.count > keep else { return }

        let sorted = items.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        for url in sorted.dropFirst(keep) {
            try? fm.removeItem(at: url)
        }
    }
}
