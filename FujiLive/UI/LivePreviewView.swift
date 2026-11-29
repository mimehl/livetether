//
//  LivePreviewView.swift
//  FujiLive
//
//  联机取景的画面渲染与帧率统计。
//
//  为什么单独拆出来：取景是每秒十几帧的高频更新。以前 liveFrame 是 AppState 上的
//  @Published，每来一帧就会让整个 CaptureView（八百多行 body）重新求值一次 ——
//  解一张 JPEG 只要几毫秒，整页 diff 才是真正吃掉帧率的那一步。
//  现在把「帧」关进这个独立的小 store，只有下面这个 UIImageView 会跟着刷新，
//  页面其余部分一帧都不重算。
//

import SwiftUI
import ImageIO
import UIKit

private enum LivePreviewConfig {
    /// 预览最长边（像素）。
    ///
    /// 取景框最大边是 320pt（见 TetherPreviewBox），3 倍屏要 960px 才 1:1；
    /// 但取景是「看构图」不是「审片」，800px 已经足够看清焦点和边缘，
    /// 解码与内存带宽还能省下约 30% —— 帧率更稳，这才是取景最在乎的。
    ///
    /// 注意：相机传过来的是多大就是多大（M 档约 640、L 档约 1024），
    /// 我们在这里一次性降到 800 再交给 UI，之后每一帧都不再缩放。
    static let maxPixelSize = 800
    /// 帧率文字最快多久更新一次，避免文字每帧重排。
    static let fpsPublishInterval: TimeInterval = 0.4
    /// 手动旋转（0=0°,1=90°,2=180°,3=270°，顺时针）
    static let turnsKey = "fujilive.previewQuarterTurns"
    /// 上一帧的画面比例。下次开取景时占位框直接用它，
    /// 首帧到达时框不会再跳一下（相机画幅可以是 3:2 / 16:9 / 1:1 / 5:4…）
    static let aspectKey = "fujilive.previewAspect"
}

// MARK: - 帧仓库

@MainActor
final class LivePreviewStore: ObservableObject {

    /// 当前一帧。**故意不加 @Published**。
    ///
    /// 以前它是 @Published，而 LiveCanvas / LiveFrameChip / LiveRotationControls
    /// 全都 @ObservedObject 订阅了本 store —— 每来一帧，SwiftUI 就把整页 body
    /// 重算一遍（GeometryReader、fittedSize、overlay 全跟着走），主线程被占满，
    /// 解码完的帧要排队等上屏。现在一帧只做一件事：把 UIImage 交给绑定的
    /// UIImageView，SwiftUI 视图树一帧都不重算。
    /// 低频的 fps / aspectRatio / pixelSize 仍然发布，供顶栏和占位框使用。
    private(set) var image: UIImage?

    /// 当前承载画面的 UIImageView。弱引用，页面一关自动断开。
    private weak var previewView: UIImageView?

    /// 最近一秒收到的帧数。取景到底有没有在真跑，看这个最直接。
    @Published private(set) var fps = 0

    /// 当前帧的显示宽高比（宽/高，已含方向与旋转）。竖拍就是 <1。
    /// 预览框用它决定自己的形状 —— 画面不再被塞进一个固定高度的框里。
    @Published private(set) var aspectRatio: CGFloat?

    /// 相机送来的帧的像素尺寸（旋转之前）。X-M5 的 M 档是 640×480（4:3）。
    /// 顶栏要把它显示出来 —— "画面按多大显示"这件事，前提是知道源有多大。
    @Published private(set) var pixelSize: CGSize?

    /// 手动校正的档位：0/1/2/3 = 0°/90°/180°/270°（顺时针）。
    ///
    /// 正常拍摄时不需要碰它 —— 相机自己会上报姿态（见下面的 cameraRotation）。
    /// 它存在的意义有两个：相机那台读不到 0xD109 时的兜底；
    /// 以及相机上报的旋转方向和我们理解相反时，人点一下就能校正，且记下来。
    @Published private(set) var manualTurns: Int

    /// 相机上报的转角（0/90/180/270，顺时针），由取景循环轮询 0xD109 得到。
    /// 取景帧本身不带 EXIF 方向，这是唯一能自动知道「竖拍了」的信息源。
    @Published private(set) var cameraRotation = 0

    /// 实际交给解码使用的档位 = 相机上报 ÷ 90 + 手动校正。
    var effectiveTurns: Int {
        ((cameraRotation / 90) + manualTurns) % 4
    }

    /// 相机自己在 JPEG 里带了方向（EXIF 6/8 之类）。带了就不叠加任何旋转，
    /// 否则会转两次。
    ///
    /// 富士 PTP 取景流一般是裸 JPEG（EXIF=1），但机身菜单里的「自动旋转显示」
    /// 打开后有可能让相机把方向写进帧里 —— 这一点没有文档，只能靠日志确认。
    /// 下面 seenEXIF 记录本轮取景里出现过的非 1 方向，出现就落日志：
    /// 只要它出现过一次，竖拍就能彻底自动，不用人点 ↻。
    @Published private(set) var cameraReportsOrientation = false
    private var seenEXIF: Set<Int> = []

    /// 解码占着位置时，新帧先存这里。只留最新一张：
    /// 解码跟不上时宁可跳帧，也不要排队 —— 排队的表现是「画面比手慢半拍」，
    /// 比少几帧难受得多。
    private var pending: Data?
    /// 同时在解码的帧数。串行解码时上屏帧率被「解一帧的耗时」死死顶住；
    /// JPEG 解码彼此独立，手机是多核，放到并发队列上跑两帧能明显提吞吐。
    private var inflight = 0
    private let maxInflight = 2
    /// 每帧一个递增序号。并行解码可能乱序回来，只有更大的序号才允许上屏 ——
    /// 否则一张旧帧会盖掉刚显示的新帧，画面看起来往回跳。
    private var nextSequence: UInt64 = 0
    private var presentedSequence: UInt64 = 0
    /// 每次 clear 递增。后台解完一看代际不对，说明那帧属于上一轮取景，直接扔掉 ——
    /// 否则「关掉取景」之后画面会突然又冒出一张，看着像 App 卡住了。
    private var generation = 0
    private let decodeQueue = DispatchQueue(label: "fujilive.liveview.decode",
                                            qos: .userInitiated,
                                            attributes: .concurrent)

    /// 性能诊断（每 2 秒落一行日志）：解码耗时 / 主线程排队耗时 / 上屏帧率 / 丢帧数。
    /// 有了这四个数，下次再卡就能直接看出是解码慢、主线程堵，还是相机本身给得少。
    private var dropped = 0
    private var perfStart = Date()
    private var decodeCostSum = 0.0, decodeCostCount = 0
    private var hopCostSum = 0.0, hopCostCount = 0

    /// 最近一帧的原始 JPEG。点旋转时用它立刻按新方向重解，不用等下一帧。
    private var lastData: Data?
    /// 首帧尺寸只记一次日志。
    private var loggedFirstFrame = false

    private var stamps: [Date] = []
    private var lastFPSPublish = Date.distantPast

    init() {
        let saved = UserDefaults.standard.integer(forKey: LivePreviewConfig.turnsKey)
        manualTurns = ((saved % 4) + 4) % 4
        let savedAspect = UserDefaults.standard.double(forKey: LivePreviewConfig.aspectKey)
        if savedAspect > 0.2, savedAspect < 5 { aspectRatio = CGFloat(savedAspect) }
    }

    /// 占位框用的比例：还没有帧时退回上次的比例，从没取过景就按 3:2。
    var placeholderAspect: CGFloat { aspectRatio ?? (3.0 / 2.0) }

    // MARK: 输入

    /// 新帧进来只留最新的一张，解码一旦有空位就立刻取走。
    /// 解码跟不上时宁可跳帧，也不要排队 —— 排队的表现是「画面比手慢半拍」。
    func push(_ data: Data) {
        if pending != nil { dropped += 1 }
        pending = data
        pump()
    }

    private func pump() {
        guard inflight < maxInflight, let next = pending else { return }
        pending = nil
        startDecode(next)
    }

    /// 绑定承载画面的 UIImageView。视图重建时把最近一帧直接交给它，避免闪一下黑。
    func attach(_ view: UIImageView) {
        guard previewView !== view else { return }
        previewView = view
        view.image = image
    }

    /// 手动转 90°（在相机上报的角度之上叠加）。
    /// 已经在跑取景时立刻重解最近一帧，画面马上跟着转，不用等下一帧。
    func rotateQuarter() {
        guard !cameraReportsOrientation else { return }
        manualTurns = (manualTurns + 1) % 4
        UserDefaults.standard.set(manualTurns, forKey: LivePreviewConfig.turnsKey)
        DebugLog.shared.add("取景：手动旋转 +90°（当前 \(manualTurns * 90)°）")
        reDecodeLastFrame()
    }

    /// 转回 0°（长按 ↻）。不常用，但转错了要能一键回到原点。
    func resetRotation() {
        guard !cameraReportsOrientation, manualTurns != 0 else { return }
        manualTurns = 0
        UserDefaults.standard.set(0, forKey: LivePreviewConfig.turnsKey)
        DebugLog.shared.add("取景：手动旋转复位 0°")
        reDecodeLastFrame()
    }

    /// 相机上报姿态变化。竖拍时画面自动转正，不用人点。
    /// 相邻两次相同值不重复处理（1.2 秒轮询一次，不动就没必要重解）。
    func setCameraRotation(_ degrees: Int) {
        let normalized = ((degrees % 360) + 360) % 360
        guard normalized != cameraRotation else { return }
        cameraRotation = normalized
        reDecodeLastFrame()
    }

    /// 用最近一帧按当前方向重解一次，让旋转立刻可见（不等下一帧）。
    private func reDecodeLastFrame() {
        guard let data = lastData, inflight < maxInflight else { return }
        startDecode(data)
    }

    func clear() {
        generation &+= 1
        pending = nil
        lastData = nil
        image = nil
        previewView?.image = nil
        if fps != 0 { fps = 0 }
        aspectRatio = nil
        pixelSize = nil
        cameraReportsOrientation = false
        seenEXIF.removeAll()
        if cameraRotation != 0 { cameraRotation = 0 }
        loggedFirstFrame = false
        stamps.removeAll()
        lastFPSPublish = .distantPast
        dropped = 0
        perfStart = Date()
        decodeCostSum = 0; decodeCostCount = 0
        hopCostSum = 0; hopCostCount = 0
    }

    // MARK: 解码

    private func startDecode(_ data: Data) {
        lastData = data
        inflight += 1
        let gen = generation
        let turns = effectiveTurns
        let seq = nextSequence
        nextSequence += 1
        let startedAt = CFAbsoluteTimeGetCurrent()
        let queue = decodeQueue
        queue.async { [weak self] in
            let decoded = LivePreviewStore.decode(data, turns: turns)
            let decodedAt = CFAbsoluteTimeGetCurrent()
            Task { @MainActor [weak self] in
                guard let self else { return }
                let arrivedAt = CFAbsoluteTimeGetCurrent()
                self.record(cost: decodedAt - startedAt, hop: arrivedAt - decodedAt)
                defer {
                    self.inflight -= 1
                    self.pump()          // 有空位了，把压着的最新一帧送进去
                }
                guard gen == self.generation else { return }       // 上一轮取景的帧
                guard seq > self.presentedSequence else { return }  // 并行乱序：旧帧作废
                self.presentedSequence = seq
                guard let decoded else { return }

                // 这一行是整条链路里唯一的高频动作：换掉 UIImageView 的图，
                // 不经过 @Published，SwiftUI 一帧都不重算。
                self.present(decoded.image)

                // 下面这些都是低频的元数据，只在值真的变了才 published。
                // UIImage.size 已经把方向算进去了：转 90° 的帧宽高互换，
                // 所以这里拿到的就是「会上屏看到的」比例。
                let ratio = decoded.image.size.width / max(decoded.image.size.height, 1)
                if self.aspectRatio != ratio {
                    self.aspectRatio = ratio
                    UserDefaults.standard.set(Double(ratio), forKey: LivePreviewConfig.aspectKey)
                }
                let pixels = CGSize(width: decoded.pixelWidth, height: decoded.pixelHeight)
                if self.pixelSize != pixels { self.pixelSize = pixels }
                let reports = decoded.exifOrientation != 1
                if self.cameraReportsOrientation != reports {
                    self.cameraReportsOrientation = reports
                }
                // 每种非 1 方向只记一次：一路看到 EXIF 6 就是相机在替我们
                // 上报姿态，那手动按钮就可以彻底退休了。
                if reports, self.seenEXIF.insert(decoded.exifOrientation).inserted {
                    DebugLog.shared.add("取景：EXIF 方向出现 \(decoded.exifOrientation)（相机上报了方向）")
                }
                if !self.loggedFirstFrame {
                    self.loggedFirstFrame = true
                    DebugLog.shared.add(String(
                        format: "取景：首帧 %d×%dpx · EXIF 方向 %d · 手动旋转 %d° · 显示比例 %.2f",
                        decoded.pixelWidth, decoded.pixelHeight,
                        decoded.exifOrientation, turns * 90, Double(ratio)
                    ))
                }
                self.countFrame()
            }
        }
    }

    private func present(_ img: UIImage) {
        image = img
        previewView?.image = img
    }

    private func record(cost: Double, hop: Double) {
        decodeCostSum += cost; decodeCostCount += 1
        hopCostSum += hop; hopCostCount += 1
    }

    private func countFrame() {
        let now = Date()
        stamps.append(now)
        stamps.removeAll { now.timeIntervalSince($0) > 1 }
        guard now.timeIntervalSince(lastFPSPublish) >= LivePreviewConfig.fpsPublishInterval else { return }
        lastFPSPublish = now
        let shown = stamps.count
        if fps != shown { fps = shown }

        // 每 2 秒一条，够定位瓶颈又不至于把日志冲爆
        let span = now.timeIntervalSince(perfStart)
        if span >= 2 {
            let decodeMs = decodeCostCount > 0 ? decodeCostSum / Double(decodeCostCount) * 1000 : 0
            let hopMs = hopCostCount > 0 ? hopCostSum / Double(hopCostCount) * 1000 : 0
            DebugLog.shared.add(String(
                format: "取景性能：解码 %.1fms · 等主线程 %.1fms · 上屏 %d fps · 2s丢帧 %d · 并行 %d/%d",
                decodeMs, hopMs, shown, dropped, inflight, maxInflight
            ))
            perfStart = now
            decodeCostSum = 0; decodeCostCount = 0
            hopCostSum = 0; hopCostCount = 0
            dropped = 0
        }
    }

    // MARK: 像素处理

    struct Decoded {
        let image: UIImage
        let pixelWidth: Int
        let pixelHeight: Int
        let exifOrientation: Int
    }

    /// 后台线程执行：一边解 JPEG 一边按显示尺寸降采样，
    /// 主线程拿到的就已经是一张能直接上屏的图（ShouldCacheImmediately 逼它当场解完，
    /// 否则真正解码会推迟到渲染时，又落回主线程）。
    ///
    /// 方向处理分两层：
    /// 1. 相机自己在 JPEG 里写了 EXIF 方向 → CGImageSource 直接摆正（WithTransform）；
    /// 2. 没写（富士 PTP 取景流的常态）→ 用 `turns` 给 UIImage 打个方向标记。
    ///    这一步是零拷贝的：只是告诉 UIImageView「按这个方向画」，图像素一个都不动。
    nonisolated private static func decode(_ data: Data, turns: Int) -> Decoded? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }

        var exif: Int = 1
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let raw = props[kCGImagePropertyOrientation] as? UInt32 {
            exif = Int(raw)
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: LivePreviewConfig.maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        var orientation: UIImage.Orientation = .up
        if exif == 1, turns != 0 {
            switch turns {
            case 1: orientation = .right
            case 2: orientation = .down
            default: orientation = .left
            }
        }
        let image = UIImage(cgImage: cg, scale: 1, orientation: orientation)
        return Decoded(
            image: image,
            pixelWidth: cg.width,
            pixelHeight: cg.height,
            exifOrientation: exif
        )
    }
}

// MARK: - 画面

/// 直接操作 UIImageView，而不是 SwiftUI 的 Image(uiImage:)。
/// 后者每帧都要重建视图树、重新做一次布局与缩放，前者只是换一下指针。
struct LivePreviewView: UIViewRepresentable {

    @ObservedObject var store: LivePreviewStore

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleAspectFit
        view.clipsToBounds = true
        view.isUserInteractionEnabled = false
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        // 关键：这张图的"先天尺寸"是 640×480pt（UIImage scale=1），
        // 抗压缩优先级一旦是默认值，UIKit 会坚持要这么大。
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        // 帧不经过 SwiftUI：store 直接把 UIImage 交给这个 view。
        store.attach(view)
        return view
    }

    /// 只接受父容器给的尺寸 —— 绝不把 640×480 的图像点尺寸当理想尺寸报上去。
    ///
    /// 这一条是全屏取景"显示不全 + 回不到主界面"的根因：
    /// UIViewRepresentable 默认会用 `uiView.sizeThatFits(proposal)` 的返回值
    /// 作为理想尺寸。UIImageView 手里有一张 640×480pt 的图，很容易就把这个
    /// 尺寸报上去，于是：
    /// - 卡片里：视图按 640×480 画，再被 clipShape 裁成中间一块 → 画面"放大后缺边"
    /// - 全屏页：整层被撑到 640pt 宽，左上角的关闭按钮跑到屏幕外 → 退不出去
    /// 画面缩放交给 contentMode(.scaleAspectFit)，尺寸只由父容器决定。
    func sizeThatFits(_ proposal: ProposedViewSize,
                      uiView: UIImageView,
                      context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        // SwiftUI 只在低频状态变化（fps、旋转、尺寸）时走到这里，
        // 顺手把绑定和最近一帧补齐；日常每帧由 store.present 直接上屏。
        store.attach(view)
        // 用同一对象判断，避免同一张图被重复赋值触发重绘
        if view.image !== store.image {
            view.image = store.image
        }
    }
}

// MARK: - 帧率

/// 只订阅帧率的小视图 —— 放在标题行里，不让它牵动整页。
struct LiveFPSBadge: View {

    @ObservedObject var store: LivePreviewStore

    var body: some View {
        Text("\(store.fps) fps")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
    }
}
