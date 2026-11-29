//
//  AppState.swift
//  FujiLive
//
//  两条通道的统一状态层。
//
//  usb  : USBCameraSource（ImageCaptureCore，官方 PTP 主机端）
//  wifi : FujiCameraClient（富士私有 PTP-IP）
//
//  上层 UI 只认 CameraAsset / AssetCell，不关心照片是怎么来的。
//

import Foundation
import SwiftUI
import Combine
import UIKit
import PhotosUI

/// 列表是否显示 RAW。放文件级是为了能在存储属性的初始化器里用（那里不能引用 Self）
private let showRawFilesKey = "fujilive.showRawFiles"

/// 拍完怎么落地（Live 图 / 直出 / 只存原图）
private let shotOutputKey = "fujilive.shotOutput"

/// 是否已经给过一次「开箱即用的默认预设」。只做一次，之后绝不覆盖用户的选择。
private let presetAppliedKey = "fujilive.shotPresetApplied"

/// 直出强度（关/轻/标准/强）
private let developStrengthKey = "fujilive.developStrength"

/// 直出时是否在 App 里留一份原始 JPEG 备查
private let keepOriginalKey = "fujilive.keepOriginal"
private let keepRAWForPostKey = "fujilive.keepRAWForPost"

/// 上次用的通道。杀进程重开后不用再手点一次
private let transportKey = "fujilive.transport"

/// 联机取景的画面尺寸（大/中/小）。尺寸越大帧率越低，见 LiveViewSize。
private let liveViewSizeKey = "fujilive.liveViewSize"

/// 上次退出时相机还是连着的。
///
/// 这是「杀进程后连不上」的自愈开关：App 被划掉之后相机会重新枚举 USB
/// （X-M5 实测要 30 秒左右），用户重开 App 时相机恰好还在那个窗口里，
/// 于是点一次连接失败一次，看起来就像「彻底坏了」。
/// 记住这个状态，重开时就自己安静地去接管，用户什么都不用做。
private let wasConnectedKey = "fujilive.wasConnected"

struct AssetCell: Identifiable {
    let id: String
    let index: Int
    let name: String
    let sizeText: String
    let formatText: String
    let capturedAt: Date?

    var thumbnail: UIImage? = nil
    var thumbnailFailed: Bool = false
    var isConverting: Bool = false

    /// 视频不进「单张合成」流程，点了会打开剪辑器挑封面帧和片段
    var isVideo: Bool = false
    var durationText: String = ""

    /// RAW（.RAF）。取图时只回传内嵌 JPEG，不解马赛克
    var isRaw: Bool = false
}

/// 一次视频剪辑会话：源文件已经回传到本地，队列里带着一个可复用的取帧器
struct VideoEditSession: Identifiable {
    let id: String
    let name: String
    let url: URL
    let extractor: VideoFrameExtractor

    var directory: URL { url.deletingLastPathComponent() }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// 一次多视频拼接会话：2–4 段各自独立的素材，每段有自己的取帧器。
/// 单段不走拼接（防呆：入口就拦），用普通「视频转 Live」。
/// 各段的源文件在不同的临时目录里，关闭面板时逐段清理。
struct VideoStitchSession: Identifiable {
    let id = UUID()
    let clips: [VideoEditSession]

    func cleanup() {
        clips.forEach { $0.cleanup() }
    }
}

/// 拍完之后这张照片怎么落地。
///
/// `.live`      合成 1.5 秒运镜，存成可长按播放的 Live 图（原来的行为）
/// `.developed` 自动直出：先体检，只在确实翻车时补光/压高光/纠白平衡，
///              判定"不需要动"就原样输出（零重编码），然后存静图
/// `.still`     联机拍摄：不碰视频、不做运镜，原图直接进相册 —— 出图最快，
///              而且给的是相机原始 JPEG，后期想怎么处理都不受我们二次编码影响
enum ShotOutput: String, CaseIterable, Identifiable {
    case live
    case developed
    case still

    var id: String { rawValue }

    var title: String {
        switch self {
        case .live:      return "Live 图"
        case .developed: return "直出"
        case .still:     return "联机拍摄"
        }
    }

    var subtitle: String {
        switch self {
        case .live:      return "合成 1.5 秒运镜，存成 Live 图"
        case .developed: return "自动补光压高光，风味不变，存静图"
        case .still:     return "不生成动态，原文件直存；RAW 保持 .RAF 不转 JPEG"
        }
    }

    /// 短标签，给三张并排的卡片用
    var shortTitle: String {
        switch self {
        case .live:      return "Live 图"
        case .developed: return "直出"
        case .still:     return "原图"
        }
    }

    var icon: String {
        switch self {
        case .live:      return "livephoto"
        case .developed: return "wand.and.stars"
        case .still:     return "camera.aperture"
        }
    }

    /// 处理阶段显示在顶部状态条上的字
    var pendingText: String {
        switch self {
        case .live:      return "生成 Live 图"
        case .developed: return "分析直出"
        case .still:     return "存原图"
        }
    }

    /// 是不是「不生成动态」的那两种。视频处理、录制入口都按这个判。
    var isStaticPhoto: Bool { self != .live }

    /// 「按机身快门」提示语的后半句
    var afterShutterHint: String {
        switch self {
        case .live:      return "拍完自动出 Live 图"
        case .developed: return "拍完自动直出"
        case .still:     return "拍完自动存原文件"
        }
    }
}

// MARK: - 直出预设
//
// 借鉴的不是某个修图功能，而是「边拍边修」那套工作流：先把基础配方配好，
// 之后每一张都沿同一套逻辑落地，拍摄现场不再调参。
//
// 预设刻意做成「配方」而非运行时分支：选中时一次性写入
// shotOutput / developStrength / watermark，deliverPhoto 与所有下游
// 一行都不用改，也不会出现「预设显示一套、实际跑另一套」。
enum ShotPreset: String, CaseIterable, Identifiable {
    case daily
    case portrait
    case film
    case clean
    /// 「用户手调过」的显示态，不是一个可以选的配方
    case custom

    var id: String { rawValue }

    static var selectable: [ShotPreset] { [.daily, .portrait, .film, .clean] }

    var title: String {
        switch self {
        case .daily:    return "日常直出"
        case .portrait: return "人像"
        case .film:     return "胶片感"
        case .clean:    return "纯净原片"
        case .custom:   return "自定义"
        }
    }

    var subtitle: String {
        switch self {
        case .daily:    return "自动补光压高光，加一行参数水印 · 拍完就能发"
        case .portrait: return "轻修正 + 更克制的水印，先保住肤色"
        case .film:     return "胶片齿孔 + 日期 + 胶片模拟，直出就有氛围"
        case .clean:    return "不加工、不水印，原始文件直存；拍到 RAF 就保持 .RAF，不转 JPEG"
        case .custom:   return "你手调过的组合，不会被预设覆盖"
        }
    }

    var icon: String {
        switch self {
        case .daily:    return "sun.max"
        case .portrait: return "person.crop.square"
        case .film:     return "film"
        case .clean:    return "camera.aperture"
        case .custom:   return "slider.horizontal.3"
        }
    }

    struct Recipe {
        let output: ShotOutput
        let strength: DevelopStrength
        var watermark: WatermarkSettings
    }

    /// 基准是 WatermarkSettings()：关、极简、自动墨色、等宽、机型+参数+胶片模拟，
    /// 没有日期和地点。签名留空，应用时再填回用户原来写的那串。
    var recipe: Recipe? {
        var wm = WatermarkSettings()
        switch self {
        case .daily:
            wm.enabled = true
            return Recipe(output: .developed, strength: .light, watermark: wm)
        case .portrait:
            wm.enabled = true
            wm.showExposure = false
            wm.showFilmSim = false
            return Recipe(output: .developed, strength: .light, watermark: wm)
        case .film:
            wm.enabled = true
            wm.style = .film
            wm.showDate = true
            return Recipe(output: .developed, strength: .standard, watermark: wm)
        case .clean:
            return Recipe(output: .still, strength: .off, watermark: wm)
        case .custom:
            return nil
        }
    }

    /// 从当前三个设置反推显示态。用户手动改了任何一项，立刻显示「自定义」。
    static func detect(output: ShotOutput,
                       strength: DevelopStrength,
                       watermark: WatermarkSettings) -> ShotPreset {
        for preset in selectable {
            guard let r = preset.recipe else { continue }
            if r.output == output, r.strength == strength,
               r.watermark.matches(ignoringSignature: watermark) {
                return preset
            }
        }
        return .custom
    }
}

extension WatermarkSettings {
    /// 签名是用户手填的固定文字，不参与预设匹配 —— 否则改一个字就跳成「自定义」。
    func matches(ignoringSignature other: WatermarkSettings) -> Bool {
        var a = self, b = other
        a.signature = ""
        b.signature = ""
        return a == b
    }
}

/// 联机拍摄模式下「刚拍到的那一张」。只留缩略图，不留原图 ——
/// 一张 26 MP 的 JPEG 解出来接近 100 MB，留在内存里迟早被系统杀掉。
struct ShotPreview: Identifiable {
    let id = UUID()
    let thumbnail: UIImage
    let name: String
    let bytes: Int
    let at: Date
    /// 「原图直存」/「RAW 内嵌 JPEG」这类备注，显示在缩略图旁边
    let note: String
    /// 直出模式下，处理前那张的小图。长按缩略图时拿它做对比；
    /// 跳过处理时是 nil（本来就没动，没什么好比的）
    var before: UIImage? = nil
    /// 「纯净原片」+ RAW 时，归档在 App 里的 .RAF 原件。
    /// 缩略图只是内嵌预览，真原件在这里，成片页可以一键导出。
    var rawFileURL: URL? = nil
    /// 可直接分享的本地文件（相册里已经有一份，这里是为了「拍完立刻发」不用去翻相册）
    var shareFileURL: URL? = nil
    /// 这张是 Live 图：分享必须走相册（iOS 只允许系统相册把配对好的静图+视频发出去）
    var isLivePhoto: Bool = false

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

@MainActor
final class AppState: ObservableObject {

    // MARK: - 通道

    @Published var transport: Transport = Transport(rawValue: UserDefaults.standard.string(forKey: transportKey) ?? "") ?? .usb {
        didSet {
            guard oldValue != transport else { return }
            UserDefaults.standard.set(transport.rawValue, forKey: transportKey)
            disconnect()
            // 手动切到 Wi-Fi 就不再自动接管了，切回来也不接管 —— 用户明确表达过意图
            UserDefaults.standard.set(false, forKey: wasConnectedKey)
            toastText = String(localized: "已切换到 \(transport.title)")
        }
    }

    @Published private(set) var linkState: CameraLinkState = .idle
    @Published var cameraInfo: String = ""

    // Wi-Fi 参数
    // SDK p32：相机与手机不在同一网段时，IP 要去机身「连接设置 → 信息」里查，
    // 所以这个值必须记住，不能每次冷启动都弹回 192.168.0.1。
    private static let wifiHostKey = "fujilive.wifi.host"
    private static let wifiNameKey = "fujilive.wifi.name"

    @Published var host: String = UserDefaults.standard.string(forKey: AppState.wifiHostKey) ?? "192.168.0.1" {
        didSet { UserDefaults.standard.set(host, forKey: AppState.wifiHostKey) }
    }
    @Published var deviceName: String = UserDefaults.standard.string(forKey: AppState.wifiNameKey) ?? "FujiLive" {
        didSet { UserDefaults.standard.set(deviceName, forKey: AppState.wifiNameKey) }
    }

    /// 局域网扫描结果（SDK FTLPTPIP 的 PCSS DISCOVERY）。手输地址始终可用。
    @Published private(set) var wifiCandidates: [WiFiCamera] = []
    @Published private(set) var isScanningWiFi = false

    // 生成参数
    @Published var options = MotionOptions()

    /// USB 通道：机身上按快门后，是否自动回传并出图
    @Published var autoImportFromBody: Bool = true

    /// 拍完怎么落地：合成 Live 图，还是联机拍摄模式直接存原图。
    /// 存盘 —— 这是「今天想怎么拍」的选择，切一下就该一直生效。
    @Published var shotOutput: ShotOutput = ShotOutput(rawValue: UserDefaults.standard.string(forKey: shotOutputKey) ?? "") ?? .developed {
        didSet {
            guard oldValue != shotOutput else { return }
            UserDefaults.standard.set(shotOutput.rawValue, forKey: shotOutputKey)
            DebugLog.shared.add("拍摄模式 → \(shotOutput.title)")
            if shotOutput == .developed {
                // 预热 Core Image 管线：第一次要编译滤镜，1.4 秒 vs 之后 0.3 秒。
                // 这笔钱在这里付掉，别让按下快门的那一次等。
                Task.detached(priority: .utility) { AutoDeveloper.shared.warmUp() }
            }
        }
    }

    /// 联机拍摄模式下刚拍到的那一张（缩略图），界面拿它做预览
    @Published private(set) var lastShot: ShotPreview?
    /// 本次连接里存了多少张（直出和原图都算）。断开就清零。
    @Published private(set) var stillShotCount = 0
    /// 本次连接里，直出有多少张是「判定不需要动」的。
    /// 这个数字要显示出来 —— 用户得能看到我们确实在克制。
    @Published private(set) var skippedCount = 0

    /// 「直出」的强度。默认「轻」：要的是风味不变，不是好看。
    @Published var developStrength: DevelopStrength =
        DevelopStrength(rawValue: UserDefaults.standard.string(forKey: developStrengthKey) ?? "") ?? .light {
        didSet {
            guard oldValue != developStrength else { return }
            UserDefaults.standard.set(developStrength.rawValue, forKey: developStrengthKey)
            DebugLog.shared.add("直出强度 → \(developStrength.title)")
        }
    }

    /// 直出时在 App 沙盒里留一份原始 JPEG（最近 50 张）。
    /// 相册里只放成片，不重复占两倍空间；需要回滚时从「设置 → 直出预设 → 直出记录」取。
    /// 直出 / Live 图模式下，拍 RAW 时是否额外把原件归档，供后期换胶片模拟。
    /// 默认开：这个 App 的核心工作流就是「先拍到，胶片模拟后面再决定」。
    @Published var keepRAWForPost: Bool =
        UserDefaults.standard.object(forKey: keepRAWForPostKey) as? Bool ?? true {
        didSet {
            guard oldValue != keepRAWForPost else { return }
            UserDefaults.standard.set(keepRAWForPost, forKey: keepRAWForPostKey)
            DebugLog.shared.add("留 RAW 供后期：\(keepRAWForPost ? "开" : "关")")
        }
    }

    @Published var keepOriginalJPEG: Bool =
        UserDefaults.standard.object(forKey: keepOriginalKey) as? Bool ?? true {
        didSet {
            guard oldValue != keepOriginalJPEG else { return }
            UserDefaults.standard.set(keepOriginalJPEG, forKey: keepOriginalKey)
        }
    }

    /// 水印。默认关，开了就一直生效（Live 图和直出都画，联机原图模式不画）。
    /// 存盘：调一次版式要花一分钟，不该每次开 App 重调。
    @Published var watermark: WatermarkSettings = WatermarkSettings.load() {
        didSet {
            guard oldValue != watermark else { return }
            watermark.persist()
            if oldValue.enabled != watermark.enabled {
                DebugLog.shared.add(watermark.enabled
                    ? String(localized: "水印 → 开 · \(watermark.style.title)")
                    : "水印 → 关")
            } else if oldValue.style != watermark.style {
                DebugLog.shared.add("水印版式 → \(watermark.style.title)")
            }
            // 只有用户亲手打开「地点」时才弹定位授权 —— 存图那一刻绝不弹。
            if watermark.showPlace && !oldValue.showPlace {
                activatePlace()
            }
        }
    }

    /// 当前生效的预设。故意做成计算属性而不是另存一份状态：
    /// 用户手动改了任一细项，它立刻变「自定义」，不需要额外同步。
    var shotPreset: ShotPreset {
        ShotPreset.detect(output: shotOutput, strength: developStrength, watermark: watermark)
    }

    /// 选一个预设 = 把配方写进现有三个设置。签名是用户手填的，保留不动。
    func applyPreset(_ preset: ShotPreset) {
        guard var recipe = preset.recipe else { return }
        recipe.watermark.signature = watermark.signature
        shotOutput = recipe.output
        developStrength = recipe.strength
        watermark = recipe.watermark
        DebugLog.shared.add("直出预设 → \(preset.title)")
    }

    /// 把留底的原始 JPEG 存回相册（「直出记录」里的回溯动作）。
    func restoreOriginal(_ record: DevelopStore.Record) async {
        guard let url = record.originalFileURL else {
            toastText = "这张的原图留底已被清理（只保留最近 50 张）"
            return
        }
        do {
            try await PhotoLibrarySaver.saveStill(fileURL: url, creationDate: record.at)
            toastText = String(localized: "已把 \(record.name) 的原始 JPEG 存回相册")
            DebugLog.shared.add("直出记录：存回原图 \(record.name)")
        } catch {
            toastText = String(localized: "存回原图失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 定位（水印地点）
    //
    //  定位是异步的（等授权 + 等 GPS + 联网反查），水印渲染是同步且跑在后台线程的。
    //  两边靠 PlaceCache 交接：这里只管状态与时机，画的时候直接读缓存。

    @Published private(set) var placeStatus: PlaceService.Status = .idle
    @Published private(set) var placeText: String = PlaceCache.shared.text

    private let placeService = PlaceService()
    private var placeWired = false

    private func wirePlaceIfNeeded() {
        guard !placeWired else { return }
        placeWired = true
        placeService.onChange = { [weak self] status in
            guard let self else { return }
            self.placeStatus = status
            if case .ready(let name) = status { self.placeText = name }
        }
        placeStatus = placeService.status
    }

    /// 打开「地点」水印开关时调用：会弹系统定位授权（这是唯一会弹的地方）
    func activatePlace() {
        wirePlaceIfNeeded()
        placeService.activate()
    }

    /// 冷启动 / 回前台：已授权才顺手刷新一次，没授权就不打扰
    func warmUpPlace() {
        guard watermark.enabled, watermark.showPlace else { return }
        wirePlaceIfNeeded()
        placeService.warmUp()
    }

    /// 存图前：缓存过期就等最多 2.5 秒。定位慢的时候宁可这张不带地点，也不卡住存图。
    private func ensurePlaceForWatermark() async {
        guard watermark.enabled, watermark.showPlace else { return }
        wirePlaceIfNeeded()
        await placeService.ensureFresh(maxAge: 300, wait: 2.5)
    }

    /// 列表里是否列出 RAW（.RAF / .DNG）。
    /// 关掉就只列 JPEG，和以前的版本一样。
    @Published var showRawFiles: Bool = UserDefaults.standard.object(forKey: showRawFilesKey) as? Bool ?? true {
        didSet {
            guard oldValue != showRawFiles else { return }
            UserDefaults.standard.set(showRawFiles, forKey: showRawFilesKey)
            usb.includeRAW = showRawFiles
            if transport == .usb, isConnected {
                usb.rebuildAssets(limit: 200)
                applyUSBAssets()
            }
        }
    }

    /// 视频 → Live 图的预设（截多长、从哪截、封面取哪帧）。
    /// 改动即存盘：这些参数是「设一次，之后一直这么用」的东西，
    /// 不该因为后台被杀而回到默认值。
    @Published var videoPreset = VideoAutoPreset.load() {
        didSet {
            guard oldValue != videoPreset else { return }
            videoPreset.save()
        }
    }

    // 运行时状态
    @Published var busyText: String?
    @Published var errorText: String?
    @Published var toastText: String?
    @Published private(set) var assets: [AssetCell] = []
    @Published private(set) var lastArtifact: LivePhotoArtifact?

    /// 当前打开的视频剪辑会话。
    /// 不管是点「取消」还是下滑关掉面板，源文件都要删掉，否则每编辑一次就留几百 MB 垃圾。
    @Published var videoSession: VideoEditSession? {
        didSet {
            guard let old = oldValue, old.id != videoSession?.id else { return }
            old.cleanup()
        }
    }

    /// 当前打开的多视频拼接会话。清理规则同 videoSession：换会话或关闭时删源文件。
    @Published var stitchSession: VideoStitchSession? {
        didSet {
            guard let old = oldValue, old.id != stitchSession?.id else { return }
            old.cleanup()
        }
    }

    let wifi = FujiCameraClient()
    let usb = USBCameraSource()

    /// usb 里的同名字段不是 @Published（那个类不发通知），
    /// 所以这里做一份镜像给界面用。
    @Published private(set) var isTetherMode = false
    @Published private(set) var tetherSummary = ""

    /// 联机取景的画面尺寸。存盘：这是一次选好就该一直生效的偏好。
    ///
    /// 默认「中」：官方示例用的是 L（约 1024 宽），那是演示画质用的；
    /// 取景框在手机上只有 390pt 宽，640 已经够，1024 是拿帧率换来的清晰度。
    @Published var liveViewSize: LiveViewSize =
        LiveViewSize(rawValue: UserDefaults.standard.integer(forKey: liveViewSizeKey)) ?? .medium {
        didSet {
            guard oldValue != liveViewSize else { return }
            UserDefaults.standard.set(liveViewSize.rawValue, forKey: liveViewSizeKey)
            usb.liveViewSize = liveViewSize
            DebugLog.shared.add("取景尺寸 → \(liveViewSize.logText)")
            // 尺寸是开流那一刻写给相机的，正在取景就得重开一次才生效
            if isLiveViewOn {
                stopLiveView()
                startLiveView()
            }
        }
    }

    /// 联机取景的画面与帧率。刻意**不**放在 AppState 的 @Published 上：
    /// 它们每秒变十几次，谁订阅 AppState 谁就得跟着重算整页，
    /// 那正是以前「帧率上不去、界面还发涩」的主因。见 LivePreviewView.swift。
    let livePreview = LivePreviewStore()
    /// 有没有收到过第一帧。只在 0↔1 切换时发布 —— 用来决定取景框显示画面还是提示。
    @Published private(set) var livePreviewHasFrame = false
    @Published private(set) var isLiveViewOn = false
    @Published private(set) var isRecording = false
    /// 录制起点。界面用它算已录时长，停止后归零。
    @Published private(set) var recordingStartedAt: Date?
    /// 取景失败/停止的原因，直接显示在取景框里，不再让用户对着一片黑猜
    @Published private(set) var liveViewMessage: String?
    /// 按了软件快门但相机不曝光，已经切到「等你按机身快门」状态。
    /// 这时界面上不该再显示错误，而是给一句明确的指路 —— 看门狗已经在跑了，
    /// 机身一拍就会自动回传出图。
    @Published private(set) var awaitingBodyShutter = false

    private var cancellables = Set<AnyCancellable>()
    private var previousArtifact: LivePhotoArtifact?

    init() {
        usb.includeRAW = showRawFiles
        // 属性的 didSet 在初始化时不触发，这里手动同步一次
        usb.liveViewSize = liveViewSize

        // Wi-Fi 状态镜像 + 掉线自愈
        // SDK 手册 p86：相机掉线不会主动通知，只能从后续通信错误里发现。
        // FujiCameraClient 在 socket 断开时会把 state 落到 .failed，
        // 这里接着复用 USB 那套分段重试。手动连接失败（本来就没 ready）不重试。
        wifi.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self = self, self.transport == .wifi else { return }
                let wasReady = self.linkState.isReady
                self.linkState = state.linkState
                if state.isReady {
                    self.cameraInfo = self.wifi.cameraInfo
                } else if wasReady, case .failed = state {
                    DebugLog.shared.add("Wi-Fi 从已连接变为失败，安排自动重连")
                    self.scheduleReconnect(reason: "Wi-Fi 连接中断")
                }
            }
            .store(in: &cancellables)

        // USB 回调
        usb.onStateChange = { [weak self] state in
            guard let self = self else { return }
            guard self.transport == .usb else {
                self.linkState = state
                return
            }
            let wasReady = self.linkState.isReady
            self.linkState = state
            if state.isReady {
                self.noteLinkUp()
            } else if state.isFailed && wasReady {
                // 相机掉了：拔线、自动关机、被系统重新枚举，都从这里自愈。
                // 注意只在「本来是连着的」时候触发 —— 手动连失败不重试，
                // 否则会变成一直点一直错的死循环。
                self.scheduleReconnect(reason: "相机已断开")
            }
        }

        usb.onCatalogReady = { [weak self] in
            guard let self = self, self.transport == .usb else { return }
            self.applyUSBAssets()
        }

        usb.onNewAsset = { [weak self] asset in
            guard let self = self else { return }
            Task { await self.handleNewUSBAsset(asset) }
        }

        // 联机模式下机身上按快门 → 相机不通知，看门狗比对句柄后发现 → 这里回传
        usb.onTetherObject = { [weak self] handle in
            guard let self = self else { return }
            self.enqueueTetherObject(handle)
        }

        // 相机自动关机后，界面不能继续假装「已连接」——
        // 否则用户按快门没反应，只会以为 App 坏了
        usb.onCameraUnresponsive = { [weak self] message in
            guard let self = self else { return }
            self.liveViewMessage = message
            self.toastText = message
            self.isLiveViewOn = false
            self.clearLivePreview()
        }
    }

    var isConnected: Bool { linkState.isReady }
    var isBusy: Bool { busyText != nil }

    // MARK: - 连接

    /// 局域网里找相机。按 SDK FTLPTPIP 的 PCSS DISCOVERY 广播，
    /// 一台都没扫到也不算错误 —— 相机可能只允许单播，或本地网络权限没给。
    func scanWiFi() {
        guard !isScanningWiFi else { return }
        isScanningWiFi = true
        wifiCandidates = []
        Task { [weak self] in
            let found = await FujiWiFiDiscovery.shared.scan()
            guard let self else { return }
            self.wifiCandidates = found
            self.isScanningWiFi = false
            DebugLog.shared.add("Wi-Fi 扫描完成：发现 \(found.count) 台")
            if found.isEmpty {
                self.toastText = "没扫到相机 · 可直接填机身「信息」里的 IP"
            } else {
                self.toastText = String(localized: "找到 \(found.count) 台相机 · 点一下填入地址")
                // 只有一台、而且还没连上时，顺手把地址填好，少一次手输
                if found.count == 1, !self.isConnected {
                    self.host = found[0].host
                }
            }
        }
    }

    func connect() {
        cancelReconnect()
        run("连接相机") {
            try await self.attemptConnect(announce: true)
            self.noteLinkUp()
        }
    }

    /// 真正连一次。用户点「连接」和后台自愈都走这里，区别只有要不要出声。
    private func attemptConnect(announce: Bool, waitSeconds: Int = 55) async throws {
        switch transport {
        case .usb:
            try await usb.connect(waitSeconds: waitSeconds)
            // usb.connect() 在「上一次还没收尾」时会安静地直接返回，
            // 这里必须自己验一下 —— 否则自动重连会把一次空转当成成功。
            guard usb.isReady else {
                throw FujiError.usbSessionFailed(usb.deviceInfo.isEmpty ? "会话未就绪" : usb.deviceInfo)
            }
            applyUSBAssets()
            syncTetherState()
            if usb.isTetherMode {
                // 相机不暴露存储卡，但 PTP 通道通了 —— 这就是联机拍摄需要的会话
                if announce { toastText = "TETHER 已连接 · 正在打开取景" }
                // 连上就直接出画面：联机拍摄不开取景等于盲拍
                startLiveView()
            } else {
                if announce { toastText = "USB 已连接 · 按机身快门即可自动出图" }
                // 缩略图慢慢补，不占着这层遮罩
                Task { await loadUSBThumbnails(limit: 18) }
            }

        case .wifi:
            await wifi.connect(host: host, deviceName: deviceName)
            guard wifi.isConnected else {
                throw FujiError.wifiConnectFailed(host: host,
                                                  port: wifi.currentPort,
                                                  detail: wifi.state.label)
            }
            linkState = .ready
            cameraInfo = wifi.cameraInfo
            if announce { toastText = "已连接，遥控模式就绪" }
            // 胶片条慢慢补：8 张缩略图在无线上是 8 次来回，
            // SDK p136 明确把 Wi-Fi 归为慢连接，别让它挡住「连接成功」这一刻。
            Task { await self.loadWiFiAssets(count: 8) }
        }
    }

    /// 连上了：记一笔「上次是连着相机的」，并把任何重连任务停掉。
    private func noteLinkUp() {
        UserDefaults.standard.set(true, forKey: wasConnectedKey)
        if reconnectTask != nil {
            reconnectTask?.cancel()
            reconnectTask = nil
        }
        reconnectNote = nil
    }

    func disconnect() {
        // 用户主动断开 = 明确表达「不要再连了」，自愈逻辑必须停手
        UserDefaults.standard.set(false, forKey: wasConnectedKey)
        cancelReconnect()
        wifi.disconnect()
        usb.disconnect()
        assets = []
        linkState = .idle
        cameraInfo = ""
        isTetherMode = false
        tetherSummary = ""
        isLiveViewOn = false
        clearLivePreview()
        isRecording = false
        recordingStartedAt = nil
        awaitingBodyShutter = false
        lastShot = nil
        stillShotCount = 0
        skippedCount = 0
    }

    // MARK: - 自动重连（杀进程 / 拔插线 / 相机休眠后自愈）

    /// 正在自动重连时给界面看的一句话。nil 表示没在重连。
    @Published private(set) var reconnectNote: String?

    private var reconnectTask: Task<Void, Never>?
    private var bootstrapped = false
    /// 进后台时取景是不是开着。回前台要接回来。
    private var liveViewBeforeBackground = false
    /// 进后台时的收尾任务（等取景流真的关掉）
    private var backgroundSuspension: Task<Void, Never>?

    /// 冷启动自愈。
    ///
    /// 上一版的问题是：杀进程后重开，界面停在「未连接」，用户点连接 →
    /// 相机还在上一次会话之后的 ~30 秒重枚举窗口里 → 搜索 55 秒什么也没有 →
    /// 失败提示让人以为线坏了。其实再等一会儿、或者多点一次就成。
    /// 现在只要上次是连着的，开机就自己安静地去接管，不弹窗、不挡界面。
    func bootstrap() {
        guard !bootstrapped else { return }
        bootstrapped = true
        // 第一次引入预设时给一个开箱即用的默认配方，只做一次。
        // 之后用户选过任何模式、手调过任何水印，都不会再被覆盖。
        if !UserDefaults.standard.bool(forKey: presetAppliedKey) {
            UserDefaults.standard.set(true, forKey: presetAppliedKey)
            applyPreset(.daily)
        }
        // 水印要地点的话，冷启动就先把定位跑起来（不弹窗，只复用已给的授权），
        // 等第一张照片存下来时缓存里已经有地名了
        warmUpPlace()
        guard transport == .usb else { return }
        guard UserDefaults.standard.bool(forKey: wasConnectedKey) else { return }
        DebugLog.shared.add("启动自愈：上次是连着相机的，自动接管（相机重新枚举约需 30 秒）")
        // 冷启动只给两轮：相机确实在的话 60 秒内一定出来了；
        // 不在就别一直转 —— 用户会自己点「连接」，那时的提示更明确。
        scheduleReconnect(reason: "启动接管", maxRounds: 2)
    }

    /// 相机掉了之后自动重连。
    ///
    /// 为什么不能只试一次：X-M5 在「会话被系统掐断 / 被拔线 / 杀进程」之后
    /// 要 ~30 秒才重新枚举 USB，而浏览器一旦看到设备，开会话本身只要 0.4 秒。
    /// 所以这里分段重试，越往后给的时间越长，全程在界面上报进度。
    private func scheduleReconnect(reason: String, maxRounds: Int? = nil) {
        guard transport == .usb || transport == .wifi else { return }
        guard UserDefaults.standard.bool(forKey: wasConnectedKey) else { return }
        guard reconnectTask == nil else { return }

        reconnectTask = Task { [weak self] in
            guard let self else { return }
            // (第一次等多久, 这一轮搜索多久)
            // USB 要等系统重新枚举设备，给到 55 秒；Wi-Fi 只是 TCP 重连，短得多。
            let full: [(delay: UInt64, wait: Int)] = self.transport == .wifi
                ? [(1_000_000_000, 8), (3_000_000_000, 10),
                   (6_000_000_000, 15), (10_000_000_000, 20)]
                : [(1_500_000_000, 20), (4_000_000_000, 30),
                   (8_000_000_000, 45), (12_000_000_000, 55)]
            let plan = Array(full.prefix(max(1, maxRounds ?? full.count)))

            for (index, step) in plan.enumerated() {
                if Task.isCancelled { break }
                // 有别的活儿在跑（回传、直出、剪辑）就别去动会话，等下一轮
                if self.busyText != nil {
                    DebugLog.shared.add("自动重连 \(index + 1)/\(plan.count) 跳过：还有任务在跑")
                    continue
                }
                self.reconnectNote = String(localized: "\(reason) · 正在自动重连（\(index + 1)/\(plan.count)）")
                DebugLog.shared.add("自动重连 \(index + 1)/\(plan.count) · 等 \(step.delay / 1_000_000_000) 秒后搜索 \(step.wait) 秒")
                try? await Task.sleep(nanoseconds: step.delay)
                if Task.isCancelled { break }

                do {
                    // 第 3 轮起换一只新浏览器：前两轮还没看到设备，
                    // 有可能是 iOS 那张设备表卡住了，重新枚举一次最省事
                    if index >= 2 && transport == .usb { usb.recycleBrowser() }
                    try await self.attemptConnect(announce: false, waitSeconds: step.wait)
                    self.noteLinkUp()
                    self.toastText = "相机已重新连上"
                    DebugLog.shared.add("自动重连成功（第 \(index + 1) 次）")
                    break
                } catch {
                    DebugLog.shared.add("自动重连 \(index + 1)/\(plan.count) 失败：\(error.localizedDescription)")
                    if index == plan.count - 1 {
                        self.reconnectNote = nil
                        // 四轮都没成：别再让下次冷启动继续折腾。
                        // 真要连的话用户会自己点「连接」，那时给的是明确的错误提示。
                        UserDefaults.standard.set(false, forKey: wasConnectedKey)
                        self.toastText = self.transport == .wifi
                            ? "还是没连上 · 检查机身是否仍在无线模式，或手动点一次连接"
                            : "还是没连上 · 拔插一次数据线，或按一下机身快门唤醒"
                    }
                }
            }

            self.reconnectTask = nil
            if self.reconnectNote != nil { self.reconnectNote = nil }
        }
    }

    /// 停止正在进行的自动重连（用户点了「停止」，或者自己去点连接了）
    func cancelReconnect() {
        guard reconnectTask != nil || reconnectNote != nil else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectNote = nil
        // 重连流程被掐断时，连接状态多半停在「连接中」半路 ——
        // 不复位的话界面会永远转圈，日志里相机明明已经移除了，界面还挂着连接中。
        if case .connecting = linkState { linkState = .idle }
        if case .handshaking = linkState { linkState = .idle }
        DebugLog.shared.add("自动重连已停止")
    }

    // MARK: - 前后台

    /// 进后台：把取景流主动关掉。
    ///
    /// 取景是相机那边开着的 OpenCapture 会话，只有主机能关。App 被划掉时
    /// 我们一行代码都跑不到，相机会一直停在取景态、缓冲区里压着没删的帧，
    /// 下一次连接 0x101C 只会回 0xA002 —— 用户看到的就是「连不上」或者「黑屏」。
    /// 把这件事提前到进后台这一刻做，并且申请一点后台时间等它真的关完。
    func enterBackground() {
        // RAW 转换会话在后台可能被系统掐断：相机会停在「会话已打开」，
        // 之后 ImageCaptureCore 再也枚举不到，只能拔线。进后台先主动收尾。
        if rawConvState != nil {
            DebugLog.shared.add("进入后台 · 主动结束 RAW 转换会话（防止相机卡死）")
            conversionInterrupted = true
            let token = UIApplication.shared.beginBackgroundTask(withName: "FujiLive.rawSession")
            Task { @MainActor in
                await self.endRawConversionSession()
                if token != .invalid { UIApplication.shared.endBackgroundTask(token) }
            }
        }

        guard transport == .usb, usb.isTetherMode else { return }
        liveViewBeforeBackground = isLiveViewOn
        DebugLog.shared.add("进入后台 · 主动关掉取景流（防止被系统杀掉后相机卡在取景态）")

        let token = UIApplication.shared.beginBackgroundTask(withName: "FujiLive.pauseLiveView")
        backgroundSuspension = Task { @MainActor in
            await usb.suspendLiveViewForBackground()
            isLiveViewOn = false
            clearLivePreview()
            if token != .invalid { UIApplication.shared.endBackgroundTask(token) }
        }
    }

    /// 回前台：取景接回来。会话要是已经没了，重连逻辑会接管。
    func becomeActive() {
        // 换了个地方拍（比如从西湖开到千岛湖），回前台时把地点刷一遍
        warmUpPlace()
        if conversionInterrupted {
            conversionInterrupted = false
            toastText = "转换已中断（App 进过后台）。请确认相机状态，必要时拔插数据线再重连。"
        }
        guard transport == .usb, linkState.isReady, usb.isTetherMode else { return }
        guard liveViewBeforeBackground else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            // 后台那段收尾可能还没跑完（被挂起在半路），等它跑完再开流
            if let pending = self.backgroundSuspension { _ = await pending.value }
            self.backgroundSuspension = nil
            guard self.linkState.isReady, self.liveViewBeforeBackground, !self.isLiveViewOn else { return }
            DebugLog.shared.add("回到前台 · 恢复取景")
            self.startLiveView()
        }
    }

    // MARK: - 联机取景与机身快门

    /// 清空取景画面。
    ///
    /// `livePreviewHasFrame` 只在真的变化时才赋值 —— @Published 每次赋值都会发通知，
    /// 每帧都写一遍就等于每帧都让整页重算一次，白拆了。
    private func clearLivePreview() {
        livePreview.clear()
        if livePreviewHasFrame { livePreviewHasFrame = false }
    }

    /// 开取景。
    ///
    /// 这里只把 JPEG 交给 `livePreview`（后台解码 + 独立订阅），
    /// 帧率上限也交给相机自己 —— 按官方 LiveView 示例的做法不节流，
    /// 详见面流循环里的注释。
    func startLiveView() {
        guard usb.isTetherMode, !isLiveViewOn else { return }
        usb.onLiveViewFrame = { [weak self] data in
            guard let self else { return }
            self.livePreview.push(data)
            if !self.livePreviewHasFrame { self.livePreviewHasFrame = true }
            // 以前这里每帧都写 `liveViewMessage = nil`。@Published 的 setter
            // **即使值没变也会发 objectWillChange**，于是整个 CaptureView /
            // LiveViewScreen 每帧重算一遍 body —— 52 帧/秒拉回来的画面，
            // 上屏只剩 19。错误提示只在它真的存在时需要清一次。
            if self.liveViewMessage != nil { self.liveViewMessage = nil }
        }
        // 取景可能被相机或超时终止，这时要把按钮状态改回来，
        // 否则界面一直显示「正在接收画面…」，看着就像卡死了。
        usb.onLiveViewStateChange = { [weak self] on, failure in
            guard let self else { return }
            self.isLiveViewOn = on
            self.clearLivePreview()
            if let failure {
                self.liveViewMessage = failure
                DebugLog.shared.add("取景停止：\(failure)")
            }
        }
        // 相机姿态：取景循环每 1.2 秒问一次 0xD109，竖拍时画面自动转正。
        usb.onCameraRotation = { [weak self] degrees in
            self?.livePreview.setCameraRotation(degrees)
        }
        clearLivePreview()
        usb.startLiveView()
        isLiveViewOn = true
        liveViewMessage = nil
    }

    func stopLiveView() {
        guard isLiveViewOn || usb.isLiveViewOn else { return }
        usb.stopLiveView()
        usb.onLiveViewFrame = nil
        usb.onLiveViewStateChange = nil
        usb.onCameraRotation = nil
        isLiveViewOn = false
        liveViewMessage = nil
        clearLivePreview()
    }

    // MARK: - 相机姿态诊断

    /// 诊断：读一遍相机全部属性 → 请用户把相机转成竖拍 → 再读一遍，
    /// 两次的差集就是「随机身姿态变化的属性」。
    ///
    /// 为什么要做这个：X-M5 这台固件读不到 0xD109（libgphoto2 里标注为
    /// DetectImageRotation），但姿态信息如果存在，一定藏在某条属性里。
    /// 拿两次快照一对就出来了，比盲扫属性码安全得多 —— 全是只读操作。
    @Published var rotationCheckPrompt = false
    @Published private(set) var rotationCheckRunning = false
    @Published private(set) var rotationCheckResult: String?
    private var rotationSnapshotA: [UInt16: UInt16] = [:]

    /// 旋转标定已撤销：4 步标定实测证明 0xD22F 在 X-M5 上是无效数据
    /// （同一姿态两轮读出完全不同的值），所以这台机身没有可用的姿态属性，
    /// 竖拍只能靠预览框右上角的 ↻ 手动旋转。

    func startRotationCheck() {
        guard usb.isTetherMode else {
            toastText = "先连上相机再做姿态诊断"
            return
        }
        guard !rotationCheckRunning else { return }
        rotationCheckRunning = true
        rotationCheckResult = "正在读取相机属性（0/280），约需 1–2 分钟…"
        DebugLog.shared.add("姿态诊断：开始快照 A")
        if isLiveViewOn { stopLiveView() }   // 全量读属性要独占 PTP，别和取景抢
        Task {
            let a = await usb.snapshotProperties()
            rotationSnapshotA = a
            rotationCheckRunning = false
            DebugLog.shared.add("姿态诊断：快照 A 读到 \(a.count) 条属性")
            if a.isEmpty {
                rotationCheckResult = "一条属性都没读到 —— 相机的 PTP 通道半卡了。拔插数据线重连后再试一次。"
                return
            }
            rotationCheckPrompt = true
        }
    }

    func cancelRotationCheck() {
        rotationCheckPrompt = false
        rotationSnapshotA = [:]
        rotationCheckResult = "已取消诊断"
    }

    func continueRotationCheck() {
        rotationCheckPrompt = false
        guard !rotationSnapshotA.isEmpty else { return }
        rotationCheckRunning = true
        rotationCheckResult = "正在读取相机属性 B…"
        DebugLog.shared.add("姿态诊断：开始快照 B")
        Task {
            let b = await usb.snapshotProperties()
            rotationCheckRunning = false
            DebugLog.shared.add("姿态诊断：快照 B 读到 \(b.count) 条属性")
            let diffs = rotationSnapshotA.keys.compactMap { code -> String? in
                guard let old = rotationSnapshotA[code], let new = b[code], old != new else { return nil }
                return String(format: "0x%04X  %d → %d", code, old, new)
            }.sorted()
            if diffs.isEmpty {
                rotationCheckResult = String(localized: "两次快照（\(b.count) 条）没有差异 —— 这台固件不上报机身姿态，竖拍只能手动旋转。")
            } else {
                rotationCheckResult = String(localized: "随姿态变化的属性（\(diffs.count) 条）：\n") + diffs.prefix(20).joined(separator: "\n")
            }
            DebugLog.shared.add("姿态诊断：差异 \(diffs.count) 条 · " + diffs.joined(separator: " | "))
        }
    }

    /// 录制开关。相机档位必须放在「视频」上 —— 照片档位下按下去拍的是照片，
    /// 那种情况取回来的不是 MOV，下面 handleTetherObject 会如实告诉用户。
    func toggleRecording() {
        // 联机拍摄模式只做照片。视频这一路在这台机身上本来就没法从电脑端控制
        // （SDK 手册 1.8：录制相关的控制只在 Camera Priority 模式下有效，
        //  而且「◎ 录制键」这个功能 SDK 完全不覆盖），所以干脆不做。
        guard shotOutput == .live else {
            toastText = String(localized: "\(shotOutput.title)模式不录视频 · 需要动态请切到「Live 图」")
            DebugLog.shared.add("联机录制：当前是\(shotOutput.title)模式，拒绝进入录制")
            return
        }

        let starting = !isRecording
        run(starting ? "开始录制" : "停止录制") {
            guard self.usb.isTetherMode else { throw FujiError.notConnected }

            let result = await self.usb.tetherRecording(starting: starting)
            guard result.ok else {
                // 这台机身不认电脑的录制指令。
                //
                // DeviceInfo 里 X-M5 只有 24 个 opcode，0x9020 / 0x9021 一个都没声明；
                // 而 0xD208 只有快门那一套枚举（REC_START 不在白名单里）。
                // 所以不弹「录制指令被拒」这种让人以为坏了的错误，直接指路：
                // 机身按录制键，停止后看门狗会把写好的 MOV 取回来，走「视频→Live 图」预设。
                self.awaitingBodyShutter = starting
                self.toastText = starting
                    ? "请在机身上按录制键 · 停止后自动取回并出 Live 图"
                    : "已停止录制 · 等相机把 MOV 写完"
                DebugLog.shared.add("联机录制：指令未生效（\(result.mechanism)：\(result.detail)）→ 改为机身操作")
                return
            }

            self.isRecording = starting
            if starting {
                self.recordingStartedAt = Date()
                self.toastText = String(localized: "开始录制 · \(result.mechanism)")
            } else {
                self.recordingStartedAt = nil
                self.toastText = "已停止录制 · 相机写文件要几秒，完成后自动出 Live 图"
            }
        }
    }

    /// 看门狗一次经常冒出好几个句柄（连拍、包围曝光，或者富士缓冲重排编号）。
    ///
    /// 以前每个句柄各开一个 Task：两条回传同时跑，抢同一条 PTP 通道；
    /// 抢输的那条拿到 `InvalidObjectHandle`，还会把错误弹到屏幕上 ——
    /// 明明照片已经进相册了，用户却看到一个大红报错（22:02:13 就是这样）。
    /// 现在排一条队，一张一张取。
    private var tetherDeliverQueue: [UInt32] = []
    private var tetherDelivering = false

    private func enqueueTetherObject(_ handle: UInt32) {
        guard !tetherDeliverQueue.contains(handle) else { return }
        tetherDeliverQueue.append(handle)
        guard !tetherDelivering else { return }
        tetherDelivering = true
        Task { @MainActor in
            while !tetherDeliverQueue.isEmpty {
                let next = tetherDeliverQueue.removeFirst()
                await handleTetherObject(next)
            }
            tetherDelivering = false
        }
    }

    /// 机身上按了快门（或录制结束），看门狗发现了新对象。
    private func handleTetherObject(_ handle: UInt32) async {
        guard transport == .usb, usb.isTetherMode, !isBusy else { return }

        // 取对象会占住 PTP 通道，取景必须让位，否则两边都失败
        let wasLive = usb.isLiveViewOn
        if wasLive { await usb.pauseLiveView() }

        // 机身快门拍到了，「等你按快门」这个提示就该撤了
        if awaitingBodyShutter {
            awaitingBodyShutter = false
            DebugLog.shared.add("联机：机身快门已触发，解除等待提示")
        }

        busyText = "联机回传"
        var tempDir: URL?
        /// 回传或保存失败时不能删机身里的原件
        var failedToDeliver = false

        do {
            let fetch = try await usb.fetchTetherObject(handle: handle) { ratio in
                self.busyText = String(localized: "联机回传 \(Int(ratio * 100))%")
            }

            switch fetch.payload {
            case .file(let url):
                tempDir = url.deletingLastPathComponent()
                busyText = "处理视频"
                try await publishVideo(url: url, name: fetch.filename)
                isRecording = false
                recordingStartedAt = nil
                toastText = shotOutput.isStaticPhoto
                    ? String(localized: "收到视频 \(fetch.filename) · 已原样存进相册")
                    : String(localized: "收到视频 \(fetch.filename) · 已按预设出图")

            case .memory(let data):
                if fetch.isMovie {
                    // 名字是 MOV 但走的是内存分支（体积小）
                    busyText = "处理视频"
                    try await handleTetherMovie(data: data, name: fetch.filename)
                    isRecording = false
                    recordingStartedAt = nil
                    toastText = shotOutput.isStaticPhoto
                    ? String(localized: "收到视频 \(fetch.filename) · 已原样存进相册")
                    : String(localized: "收到视频 \(fetch.filename) · 已按预设出图")
                } else if let rawName = fetch.rawSourceName {
                    // payload 是抽出来的全尺寸 JPEG，rawOriginal 才是相机给的 RAF 原件。
                    if isRecording { endRecordingUnexpectedly() }
                    busyText = shotOutput.pendingText
                    if shotOutput == .still, let original = fetch.rawOriginal {
                        // 纯净原片：保持 .RAF 原格式输出，不封装成 JPEG。
                        // data 只在内存里用来做界面缩略图。
                        try await deliverRAWOriginal(data: original, name: rawName,
                                                     previewJPEG: data)
                    } else {
                        try await deliverPhoto(data: data, name: fetch.filename, note: "RAW 内嵌 JPEG")
                        toastText = String(localized: "收到 RAW \(rawName) · 已用内嵌 JPEG 出片")
                    }
                } else if fetch.isRaw {
                    // 兜底：别的调用路径给了未转换的 RAW 数据
                    if isRecording { endRecordingUnexpectedly() }
                    let jpeg = try RAWPreview.jpeg(from: data)
                    busyText = shotOutput.pendingText
                    if shotOutput == .still {
                        try await deliverRAWOriginal(data: data, name: fetch.filename,
                                                     previewJPEG: jpeg)
                    } else {
                        try await deliverPhoto(data: jpeg,
                                               name: RAWPreview.jpegName(from: fetch.filename),
                                               note: "RAW 内嵌 JPEG")
                        toastText = String(localized: "收到 RAW \(fetch.filename) · 已用内嵌 JPEG 出片")
                    }
                } else {
                    if isRecording { endRecordingUnexpectedly() }
                    busyText = shotOutput.pendingText
                    try await deliverPhoto(data: data, name: fetch.filename)
                    toastText = shotOutput == .live
                        ? String(localized: "\(fetch.filename) 已生成 Live 图")
                        : String(localized: "\(fetch.filename) 已存")
                }
            }
        } catch FujiError.tetherObjectGone(let gone) {
            // 过期句柄：相机缓冲重排/回收后这个编号已经没了。
            // 不是故障，不弹窗，也不用删（本来就没东西可删）。
            failedToDeliver = true
            DebugLog.shared.add("联机：对象 0x\(String(format: "%08X", gone)) 已不存在 · 跳过")
        } catch let error as FujiError {
            failedToDeliver = true
            // 这条是**后台**路径（机身快门 / 连拍多出来的那几张），用户并没有
            // 在这里按任何按钮 —— 弹模态错误只会打断他，而且上一张往往已经存好了。
            // 但权限类问题必须直说，那是要用户去改设置的。
            if case .photoLibraryDenied = error {
                errorText = error.errorDescription
            } else {
                toastText = "有 1 张没能取回 · 详情见日志"
            }
            DebugLog.shared.add("联机自动出图失败：\(error.localizedDescription)")
        } catch {
            failedToDeliver = true
            toastText = "有 1 张没能取回 · 详情见日志"
            DebugLog.shared.add("联机自动出图失败：\(error.localizedDescription)")
        }

        // 临时视频目录用完必须删，一次几百 MB
        if let dir = tempDir { try? FileManager.default.removeItem(at: dir) }

        // ★ 把这张从机身内存里删掉。
        //
        // SDK 手册 1.5：联机拍的照片全落在机身**易失内存**里，不是 SD 卡；
        // 4.1.8.3 XSDK_ReadImage 的语义就是「从缓冲区顶部取出**并删除**」；
        // 4.2.16.1 StartLiveView 明确「缓冲区非空时返回 BUSY」。
        //
        // 以前只取不删 → 缓冲区越攒越多 → 拍完第一张取景就再也起不来
        // （0x1018/0xD173 全回 0xA002，0x101C 回 OK 却 0 帧）。
        // 删的时机必须在「已经存进相册之后」，传失败就留着，不能丢用户的东西。
        if !failedToDeliver {
            await usb.deleteTetherObject(handle: handle)
        }

        busyText = nil
        if wasLive {
            // 相机刚把 3 MB 文件写完，这会儿还在忙态。直接开取景会「0x101C 回 OK
            // 但一帧不出」，然后一直黑到拔线 —— 等它真正闲下来再开。
            busyText = "恢复取景"
            await usb.waitUntilIdle(timeout: 3)
            busyText = nil
            startLiveView()
        }
    }

    /// 录着却收到了照片：说明机身档位不在「视频」，刚才那一下其实拍的是照片。
    /// 必须把录制状态收回来，否则看门狗会一直暂停，后面什么都不出图。
    private func endRecordingUnexpectedly() {
        isRecording = false
        recordingStartedAt = nil
        DebugLog.shared.add("联机录制：收到的是照片而不是视频，判定机身不在视频档位")
        toastText = "机身档位不在「视频」，这一下拍成了照片"
    }

    /// 联机录的视频没法整段留在内存里等合成，先落盘再走和相册导入一样的路径。
    private func handleTetherMovie(data: Data, name: String) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tether-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ext = (name as NSString).pathExtension.isEmpty ? "MOV" : (name as NSString).pathExtension
        let url = dir.appendingPathComponent("clip.\(ext)")
        try data.write(to: url)
        try await publishVideo(url: url, name: name)
    }

    /// USB 侧的状态不是 @Published，改动后要手动搬一次给界面。
    private func syncTetherState() {
        isTetherMode = usb.isTetherMode
        if let info = usb.tetherInfo {
            var parts: [String] = []
            // 机型字符串必须过滤：GetDeviceInfo 一旦解析错位，UTF-16 会把二进制
            // 解成一堆生僻字，直接拼上来就是满屏乱码。
            let model = PTPTether.displaySafe(info.model, limit: 16)
            if !model.isEmpty { parts.append(model) }
            parts.append("PTP 通道已通")
            parts.append(info.supports(PTPTether.Opcode.initiateCapture) ? "声明支持 0x100E" : "未声明 0x100E")
            tetherSummary = parts.joined(separator: " · ")
        } else {
            tetherSummary = isTetherMode ? "PTP 通道已通" : ""
        }
    }

    // MARK: - TETHER 探测

    /// 相机切到 USB TETHER 模式后，它不再把自己当存储卡，普通连接会因为
    /// 「存储卡里没东西」直接失败。所以探测走 allowEmptyCatalog 连一次，
    /// 连上之后只发只读命令，把相机的真实回应摊开给人看。
    func runTetherProbe() async -> String {
        guard !isBusy else { return "正在忙，等当前任务结束再试。" }

        transport = .usb
        busyText = "TETHER 探测"
        defer { busyText = nil }

        if !usb.isReady {
            var narrowError: Error?
            do {
                try await usb.connect(allowEmptyCatalog: true)
            } catch {
                narrowError = error
            }

            // 窄掩码只在“设备确实不在”时才值得再试一次；会话层错误重试没意义。
            if !usb.isReady, narrowError is FujiError {
                do {
                    try await usb.connect(allowEmptyCatalog: true, wideMask: true)
                } catch {
                    let hint = """
                    连接阶段就失败了，一条 PTP 命令都没发出去。

                    这一步通常不是协议问题，而是相机没进 PTP 模式，或者系统没枚举到设备：
                    · 机身「网络/USB 设置 → 连接模式」选 USB TETHER SHOOTING AUTO 或 FIXED
                    · 换一根数据线，纯充电线只能供电
                    · 先插线再开机，有些机身反过来才认
                    · 关掉省电自动关机，相机休眠会直接断连

                    两次尝试（普通掩码 / 宽掩码）的细节都在「协议调试日志」里。
                    """
                    return "\(error.localizedDescription)\n\n\(hint)"
                }
            } else if let narrowError {
                return narrowError.localizedDescription
            }

            applyUSBAssets()
        }

        let probe = await usb.probeTether()
        syncTetherState()
        if usb.isTetherMode { cameraInfo = usb.deviceInfo }
        return probe.text
    }

    // MARK: - 拍一张

    /// 快门按钮。拍完是合成 Live 图还是只存原图，看 `shotOutput`。
    func shoot() {
        run("按下快门") {
            guard self.isConnected else { throw FujiError.notConnected }

            switch self.transport {
            case .usb:
                if self.usb.isTetherMode {
                    // **不再暂停取景**。
                    //
                    // 两轮实测（21:38 / 21:44）都表明：只要取景一停，
                    // 紧接着的第一条 PTP 命令就回空响应，之后整条通道全死，
                    // 连重新开取景的 0x101C 都不响应 —— 只能拔线。
                    // 21:38 那次以为元凶是 0x1018；21:44 这版把 0x1018 摘掉了，
                    // 结果一样死，说明问题在「停」这个动作本身：
                    // 取景循环每秒 50 次 GetObject/DeleteObject，通道是热的；
                    // 一停就冷，相机/ImageCaptureCore 那边进入不响应状态。
                    //
                    // 官方 SDK 示例本来就是取景与快门两个线程并行、全程不断流，
                    // 快门命令排在两帧之间即可（实测延迟 20–40ms，看不出来）。
                    // 取景循环那边会识别 isCapturing，拍摄期间不计失帧、不触发自救。
                    let wasLive = self.usb.isLiveViewOn

                    do {
                        let shot = try await self.usb.tetherCapture { step in
                            self.busyText = String(localized: "联机 · \(step)")
                        }
                        // 快门一完成就把取景放回来：合成 Live 图还要一两秒，
                        // 让人对着黑框等是最难受的
                        if wasLive { self.startLiveView() }

                        self.busyText = self.shotOutput.pendingText
                        if self.shotOutput == .still, let raw = shot.rawData {
                            // 纯净原片：相机给的是 RAF 就交付 RAF 原件。
                            // shot.data 是内嵌 JPEG，只拿来做界面缩略图，
                            // 不封装成 JPEG 当成品、不进相册。
                            try await self.deliverRAWOriginal(
                                data: raw,
                                name: shot.rawName ?? "TETHER_\(String(format: "%04d", shot.handle)).RAF",
                                previewJPEG: shot.data)
                        } else {
                            try await self.deliverPhoto(data: shot.data, name: shot.name,
                                                        note: shot.note ?? "原图直存")
                        }
                        // 存进相册后再从机身内存删掉，否则缓冲区满了取景就起不来
                        await self.usb.deleteTetherObject(handle: shot.handle)
                        if self.shotOutput == .live {
                            self.toastText = "联机拍摄完成 · 已生成 Live 图"
                        }
                    } catch FujiError.tetherSoftShutterUnusable(let detail) {
                        // 快门命令被相机接受，但 8 秒内没有产出照片对象。
                        //
                        // 注意成因有两类，别一律说「这台不认电脑快门」：
                        //   · 相机收下了 InitiateCapture 却没动作（固件策略/档位问题）；
                        //   · 拍了但预览缓冲没被取走，对象列表一直不刷新（PTP 层问题）。
                        // 无论哪种，用户此刻都只能按机身快门 —— 所以切成「等你按」，
                        // 看门狗每 0.25 秒扫一次，拍完自动出图，不再弹大错误。
                        if wasLive { self.startLiveView() }
                        self.awaitingBodyShutter = true
                        self.toastText = String(localized: "请按机身快门 · \(self.shotOutput.afterShutterHint)")
                        DebugLog.shared.add("联机拍摄：软快门未出图 → 切到机身快门等待（\(detail)）")
                        return
                    } catch {
                        if wasLive { self.startLiveView() }
                        throw error
                    }
                } else {
                    // CARD READER：相机不开放 PTP，电脑快门基本按不动。
                    // 以前这里调完 requestTakePicture 就返回，界面上什么都没发生 ——
                    // 看起来就是「App 坏了」。现在如实报告，并且挂一个 8 秒的观察：
                    // 相机真拍了，新文件看门狗会自动回传；没拍就明说为什么。
                    let before = self.usb.assets.count
                    let attempt = await self.usb.triggerShutter()
                    guard attempt.accepted else {
                        throw FujiError.usbShutterUnavailable("\(attempt.mechanism)：\(attempt.detail)")
                    }
                    self.toastText = "已发出快门指令 · 等相机写入"
                    self.watchForCardReaderShot(baseline: before)
                }

            case .wifi:
                // 先记下 1 号位当前是哪张。拍完之后它变了，才说明新照片已经写到卡上；
                // 直接取 1 号位会有竞态：相机还没写完，取回来的可能是上一张。
                let beforeObjectID = try? await self.wifi.imageInfo(index: 1).objectID

                self.busyText = "等待快门释放"
                _ = try await self.wifi.triggerShutter()

                self.busyText = "等相机写入"
                var newObjectID: UInt32?
                // SDK p136 把 Wi-Fi 明确归为慢连接；原来 12 秒对无线长曝光不够，
                // 放宽到 30 秒，中途给一句进度，别让人以为按了没反应。
                for round in 0..<60 {
                    if round == 20 { self.busyText = "相机还在写入 · 无线回传会更久" }
                    try await Task.sleep(nanoseconds: 500_000_000)
                    if let info = try? await self.wifi.imageInfo(index: 1),
                       info.objectID != beforeObjectID {
                        newObjectID = info.objectID
                        break
                    }
                }

                self.busyText = "回传原图"
                if let objectID = newObjectID {
                    DebugLog.shared.add("Wi-Fi 新照片已就位 · objectID \(objectID)")
                    let data = try await self.wifi.downloadImage(objectID: objectID, index: 1)
                    try await self.deliverPhoto(data: data, name: nil)
                } else {
                    DebugLog.shared.add("Wi-Fi 等新照片超时，退回按序号取 1 号位")
                    let data = try await self.wifi.downloadImage(index: 1)
                    try await self.deliverPhoto(data: data, name: nil)
                }
            }
        }
    }

    /// CARD READER 模式下按了电脑快门之后，等 8 秒看卡上有没有多出文件。
    ///
    /// 有 → 新文件看门狗已经在回传了，不打扰。
    /// 没有 → 说明相机根本没拍。这时候必须出声，否则用户只会觉得「按了没反应」。
    private func watchForCardReaderShot(baseline: Int) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self else { return }
            guard self.linkState.isReady, self.transport == .usb, self.usb.isTetherMode == false else { return }
            let now = self.usb.assets.count
            guard now <= baseline else {
                DebugLog.shared.add("USB 快门：卡上多了 \(now - baseline) 个文件，交给看门狗处理")
                return
            }
            DebugLog.shared.add("USB 快门：8 秒内卡上没有新文件，判定相机没有拍")
            self.toastText = "相机没拍 · 当前是 U 盘模式，请看下面的说明"
            self.errorText = FujiError.usbShutterUnavailable(
                "指令发出去了，但 8 秒内卡上没有出现新照片。").errorDescription
        }
    }

    /// 改完相机 USB 模式后重新判定 CARD READER / TETHER。
    ///
    /// 只拔插线是没用的：App 这边 `isTetherMode` 还是上一次的结论，
    /// 取景按钮依旧灰着。所以必须真的重开会话。
    func reprobeUSB() {
        run("重新检测相机") {
            self.usb.stopLiveView()
            self.isLiveViewOn = false
            self.clearLivePreview()
            self.liveViewMessage = nil

            try await self.usb.reconnect()
            self.applyUSBAssets()
            self.syncTetherState()

            if self.usb.isTetherMode {
                self.toastText = "已切到 TETHER 模式 · 正在打开取景"
                self.startLiveView()
            } else {
                self.toastText = "相机还是 U 盘模式（CARD READER）· 请改机身菜单里的 USB 模式"
                Task { await self.loadUSBThumbnails(limit: 18) }
            }
        }
    }

    // MARK: - 相机胶卷里选一张 → 转 Live 图

    func convertToLive(id: String) {
        guard let cell = assets.first(where: { $0.id == id }) else { return }

        // 视频：开了自动预设就直接出图，否则（或想微调时）开剪辑器
        if cell.isVideo {
            if videoPreset.autoGenerate {
                autoConvertCameraVideo(id: id)
            } else {
                openVideoEditor(id: id)
            }
            return
        }

        run(String(localized: "取回 \(cell.name)")) {
            guard self.isConnected else { throw FujiError.notConnected }

            self.markConverting(id, true)
            defer { self.markConverting(id, false) }

            let data = try await self.fullImage(for: cell)
            try await self.convertToLivePhoto(data: data)
        }
    }

    // MARK: - 视频 → Live 图

    /// 点视频格子：先把整段回传到本地，再打开剪辑器
    func openVideoEditor(id: String) {
        run("取回视频") {
            guard self.transport == .usb else {
                throw FujiError.videoUnsupported("视频剪辑目前只支持 USB 通道。Wi-Fi 通道没有视频下载指令。")
            }
            guard self.isConnected else { throw FujiError.notConnected }
            guard let asset = self.usb.listAssets().first(where: { $0.id == id }) else {
                throw FujiError.notConnected
            }

            self.markConverting(id, true)
            defer { self.markConverting(id, false) }

            self.busyText = String(localized: "回传 \(asset.name)")
            let url = try await self.usb.downloadFile(for: asset) { ratio in
                self.busyText = String(localized: "回传 \(asset.name) \(Int(ratio * 100))%")
            }

            self.busyText = "解析视频"
            let extractor = try await VideoFrameExtractor.make(url: url)
            self.videoSession = VideoEditSession(id: asset.id,
                                                 name: asset.name,
                                                 url: url,
                                                 extractor: extractor)
        }
    }

    func closeVideoEditor() {
        // 清理交给 didSet，避免「取消」和「下滑关闭」两条路径行为不一致
        videoSession = nil
    }

    // MARK: - 多视频拼接（双拼 / 三拼 / 四拼）

    /// 从相册多选视频开拼接。中途某段读不出来时，已落地的段要清理干净再抛错。
    func importVideosForStitch(_ items: [PhotosPickerItem]) {
        // 防呆但不拦人：只选了 1 段就不进拼接，直接按「单个视频转 Live」打开剪辑器。
        // 拼接至少要 2 段，但用户只选一段时意图仍然是「能用」，不该被弹错挡住。
        if items.count == 1 {
            DebugLog.shared.add("拼接入口只选了 1 段，自动降级为单个视频转 Live")
            toastText = "只选了 1 段视频，已按「视频转 Live」打开"
            importVideoFromLibrary(items[0])
            return
        }

        run("从相册导入") {
            guard !items.isEmpty else {
                throw FujiError.videoUnsupported("没有选中视频。拼接需要选 2–4 段视频。")
            }
            guard items.count <= 4 else {
                throw FujiError.videoUnsupported(String(localized: "拼接最多 4 段视频，当前选了 \(items.count) 段。"))
            }

            var sessions: [VideoEditSession] = []
            do {
                for (index, item) in items.enumerated() {
                    self.busyText = String(localized: "从相册读取视频 \(index + 1)/\(items.count)")
                    let movie: LibraryMovie? = try await item.loadTransferable(type: LibraryMovie.self)
                    guard let movie else {
                        throw FujiError.videoUnsupported(String(localized: "第 \(index + 1) 段视频没能读取。如果它存在 iCloud 上，先在「照片」里打开一次再试。"))
                    }
                    self.busyText = String(localized: "解析视频 \(index + 1)/\(items.count)")
                    let extractor = try await VideoFrameExtractor.make(url: movie.url)
                    sessions.append(VideoEditSession(id: "stitch-\(UUID().uuidString)",
                                                     name: movie.displayName,
                                                     url: movie.url,
                                                     extractor: extractor))
                }
            } catch {
                sessions.forEach { $0.cleanup() }
                throw error
            }

            self.stitchSession = VideoStitchSession(clips: sessions)
        }
    }

    /// 从「文件」App 多选视频开拼接
    func importFilesForStitch(_ urls: [URL]) {
        // 防呆但不拦人：只选了 1 个文件就按普通导入处理（视频开剪辑器、照片照样合成）
        guard urls.count != 1 else {
            DebugLog.shared.add("拼接入口只选了 1 个文件，自动降级为普通导入")
            toastText = "只选了 1 个文件，已按普通导入打开"
            importFiles(urls)
            return
        }

        run("从文件导入") {
            self.busyText = "读取文件"
            let staged = try SDFileImporter.stage(urls)
            let videos = staged.filter { $0.kind == .video }

            guard videos.count == staged.count else {
                staged.forEach { $0.cleanup() }
                throw FujiError.videoUnsupported(String(localized: "选的 \(staged.count - videos.count) 个文件不是视频，拼接只支持视频文件。"))
            }
            guard videos.count <= 4 else {
                staged.forEach { $0.cleanup() }
                throw FujiError.videoUnsupported(String(localized: "拼接最多 4 段视频，这次选中了 \(videos.count) 段。"))
            }

            var sessions: [VideoEditSession] = []
            do {
                for (index, file) in videos.enumerated() {
                    self.busyText = String(localized: "解析视频 \(index + 1)/\(videos.count)")
                    let extractor = try await VideoFrameExtractor.make(url: file.url)
                    sessions.append(VideoEditSession(id: "stitch-\(UUID().uuidString)",
                                                     name: file.name,
                                                     url: file.url,
                                                     extractor: extractor))
                }
            } catch {
                sessions.forEach { $0.cleanup() }
                throw error
            }

            self.stitchSession = VideoStitchSession(clips: sessions)
        }
    }

    func closeStitchEditor() {
        stitchSession = nil
    }

    /// 拼接编辑器里确认后调用：clips 带每段源文件、起点、时长
    func makeStitchedLivePhoto(clips: [StitchClipSource], coverClipIndex: Int) {
        guard stitchSession != nil else { return }
        // 防呆：单段拼接没有意义（等于普通转 Live），入口已拦，这里再兜一层
        guard clips.count >= 2 else {
            toastText = "拼接至少要 2 段视频。单个视频请用「视频转 Live」。"
            return
        }

        run("生成拼接 Live 图") {
            let builder = VideoLivePhotoBuilder()
            let artifact = try await builder.buildStitched(clips: clips,
                                                           coverClipIndex: coverClipIndex) { stage in
                Task { @MainActor [weak self] in self?.busyText = stage }
            }

            self.busyText = "写入相册"
            try await PhotoLibrarySaver.save(artifact)

            self.previousArtifact?.cleanup()
            self.previousArtifact = artifact
            self.lastArtifact = artifact
            self.toastText = String(localized: "拼接 Live 图已存入相册 · \(artifact.diskSizeText) · 长按可播放")
            self.closeStitchEditor()
        }
    }

    // MARK: - 视频按预设自动出图
    //
    //  和手动剪辑器的分工：
    //    · 想「拍完就不管」→ 走这里，参数来自设置里的预设
    //    · 想「这一条单独调」→ 长按/关闭自动后走剪辑器
    //
    //  两条路最后都调 VideoLivePhotoBuilder，产物完全一样。

    /// 点相机里的视频：回传整段 → 按预设截 → 存相册，全程不开剪辑器
    private func autoConvertCameraVideo(id: String) {
        guard let asset = usb.listAssets().first(where: { $0.id == id }) else { return }

        run(String(localized: "取回 \(asset.name)")) {
            guard self.transport == .usb else {
                throw FujiError.videoUnsupported("视频回传目前只支持 USB 通道。Wi-Fi 通道没有视频下载指令。")
            }
            guard self.isConnected else { throw FujiError.notConnected }

            self.markConverting(id, true)
            defer { self.markConverting(id, false) }

            self.busyText = String(localized: "回传 \(asset.name)")
            let url = try await self.usb.downloadFile(for: asset) { ratio in
                self.busyText = String(localized: "回传 \(asset.name) \(Int(ratio * 100))%")
            }
            // downloadFile 每次都会建一个独立目录，用完必须连目录一起删
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

            try await self.publishVideo(url: url, name: asset.name)
        }
    }

    /// 一段已经落到本地的视频 → Live 图。调用方负责删源文件。
    private func publishVideo(url: URL, name: String, forceLive: Bool = false) async throws {
        // 直出 / 联机拍摄都不做动态：MOV 原样进相册，省掉解码 + 重编码那一大圈。
        // 「视频转 Live」入口强制走动态，不受当前出图模式影响。
        if shotOutput.isStaticPhoto && !forceLive {
            busyText = "存视频"
            try await PhotoLibrarySaver.saveVideo(fileURL: url)
            toastText = String(localized: "已存视频 \(name) · \(shotOutput.title)模式不生成动态")
            DebugLog.shared.add("\(shotOutput.title)：视频原样入相册 \(name)")
            return
        }

        busyText = "解析视频"
        let extractor = try await VideoFrameExtractor.make(url: url)
        let total = extractor.duration

        guard total >= VideoEditOptions.minDuration else {
            throw FujiError.videoUnsupported("这段视频只有 \(String(format: "%.1f", total)) 秒，截不出 2 秒的动态。")
        }

        let edit = videoPreset.options(forTotal: total)
        DebugLog.shared.add("""
        视频自动出图 \(name) · 源 \(String(format: "%.2f", total))s · \
        片段 \(String(format: "%.2f", edit.segmentStart))–\
        \(String(format: "%.2f", edit.segmentStart + edit.segmentDuration))s · \
        封面 \(String(format: "%.2f", edit.coverTime))s
        """)

        let builder = VideoLivePhotoBuilder()
        let artifact = try await builder.build(from: url, options: edit) { stage in
            Task { @MainActor [weak self] in self?.busyText = stage }
        }

        busyText = "写入相册"
        try await PhotoLibrarySaver.save(artifact)

        previousArtifact?.cleanup()
        previousArtifact = artifact
        lastArtifact = artifact
        toastText = String(localized: "已存入相册 · \(artifact.diskSizeText) · 长按播放")
    }

    // MARK: - 从系统相册导入视频

    /// 用户从相册挑了一段视频：先落到本地，再打开同一个剪辑器。
    /// 和相机视频唯一的区别只是源文件从哪来，后面完全共用。
    func importVideoFromLibrary(_ item: PhotosPickerItem) {
        run("从相册导入") {
            self.busyText = "从相册读取视频"

            let movie: LibraryMovie?
            do {
                movie = try await item.loadTransferable(type: LibraryMovie.self)
            } catch let error as FujiError {
                throw error
            } catch {
                throw FujiError.videoUnsupported(String(localized: "从相册读取失败：\(error.localizedDescription)。如果这段视频存在 iCloud 上，先在「照片」里打开一次让它下载到本机。"))
            }

            guard let movie = movie else {
                throw FujiError.videoUnsupported("没能读到这段视频。如果它存在 iCloud 上，先在「照片」里打开一次，下载到本机后再试。")
            }

            if self.videoPreset.autoGenerate {
                // 自动模式：不进剪辑器，直接按预设截好存相册
                do {
                    try await self.publishVideo(url: movie.url, name: movie.displayName)
                } catch {
                    // 失败时别把文件删了，改成打开剪辑器让用户自己决定
                    self.busyText = "解析视频"
                    let extractor = try await VideoFrameExtractor.make(url: movie.url)
                    self.videoSession = VideoEditSession(id: "library-\(UUID().uuidString)",
                                                         name: movie.displayName,
                                                         url: movie.url,
                                                         extractor: extractor)
                    throw error
                }
                try? FileManager.default.removeItem(at: movie.url.deletingLastPathComponent())
            } else {
                self.busyText = "解析视频"
                let extractor = try await VideoFrameExtractor.make(url: movie.url)

                self.videoSession = VideoEditSession(id: "library-\(UUID().uuidString)",
                                                     name: movie.displayName,
                                                     url: movie.url,
                                                     extractor: extractor)
            }

        }
    }

    /// 用户在剪辑器里确定封面帧与片段后调用
    func makeLivePhotoFromVideo(options: VideoEditOptions) {
        guard let session = videoSession else { return }

        run("生成 Live 图") {
            let builder = VideoLivePhotoBuilder()
            let artifact = try await builder.build(from: session.url, options: options) { stage in
                Task { @MainActor [weak self] in self?.busyText = stage }
            }

            self.busyText = "写入相册"
            try await PhotoLibrarySaver.save(artifact)

            self.previousArtifact?.cleanup()
            self.previousArtifact = artifact
            self.lastArtifact = artifact
            self.toastText = String(localized: "已存入相册 · \(artifact.diskSizeText) · 长按可播放")
            self.closeVideoEditor()
        }
    }

    // MARK: - 从「文件」App / SD 卡导入

    /// 一次可以选一批。照片逐张合成，视频开剪辑器。
    ///
    /// 批处理的容错原则：单张失败不中断，最后统一汇报；
    /// 但「一个能用的都没有」要抛错，否则用户会觉得点了没反应。
    func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }

        run("从文件导入") {
            self.busyText = "读取文件"
            let staged = try SDFileImporter.stage(urls)

            var photos: [StagedFile] = []
            var raws: [StagedFile] = []
            var videos: [StagedFile] = []
            var unsupportedCount = 0

            for file in staged {
                switch file.kind {
                case .photo:
                    photos.append(file)
                case .video:
                    videos.append(file)
                case .raw:
                    raws.append(file)
                case .unsupported:
                    unsupportedCount += 1
                    file.cleanup()
                }
            }

            var succeeded = 0
            var failed = 0
            var rawOriginalCount = 0
            let rawAsOriginal = self.shotOutput == .still

            for (index, file) in photos.enumerated() {
                self.busyText = photos.count == 1
                    ? String(localized: "生成 \(file.name)")
                    : String(localized: "生成 Live 图 \(index + 1)/\(photos.count) · \(file.name)")

                do {
                    let data = try Data(contentsOf: file.url, options: .mappedIfSafe)
                    try await self.convertToLivePhoto(data: data)
                    succeeded += 1
                } catch {
                    failed += 1
                    DebugLog.shared.add("文件导入失败 \(file.name)：\(error.localizedDescription)")
                }
                file.cleanup()
            }

            // RAW：纯净原片模式原样输出 .RAF；其余模式取内嵌 JPEG 出图，不解马赛克。
            // 失败不中断整批。
            var rawFailed = 0
            for (index, file) in raws.enumerated() {
                self.busyText = raws.count == 1
                    ? String(localized: "解析 \(file.name) 的内嵌预览")
                    : "RAW \(index + 1)/\(raws.count) · \(file.name)"

                do {
                    // 不用 mmap：这个循环末尾会 cleanup 掉源文件
                    let raw = try Data(contentsOf: file.url)
                    let preview = try RAWPreview.jpeg(from: raw)
                    if rawAsOriginal {
                        try await self.deliverRAWOriginal(data: raw, name: file.name,
                                                          previewJPEG: preview)
                        rawOriginalCount += 1
                    } else {
                        try await self.convertToLivePhoto(data: preview)
                        DebugLog.shared.add("RAW 已用内嵌 JPEG 出图：\(file.name) · 预览 \(ByteCountFormatter.string(fromByteCount: Int64(preview.count), countStyle: .file))")
                    }
                    succeeded += 1
                } catch {
                    rawFailed += 1
                    failed += 1
                    DebugLog.shared.add("RAW 失败 \(file.name)：\(error.localizedDescription)")
                }
                file.cleanup()
            }

            // 视频：自动模式下逐个处理；否则一次只能开一个剪辑器，多出来的先清掉
            var openedVideo: String?
            var videoSucceeded = 0
            var videoFailed = 0

            if self.videoPreset.autoGenerate {
                for (index, video) in videos.enumerated() {
                    self.busyText = videos.count == 1
                        ? String(localized: "生成 \(video.name)")
                        : String(localized: "视频 \(index + 1)/\(videos.count) · \(video.name)")

                    do {
                        try await self.publishVideo(url: video.url, name: video.name)
                        videoSucceeded += 1
                    } catch {
                        videoFailed += 1
                        DebugLog.shared.add("视频自动出图失败 \(video.name)：\(error.localizedDescription)")
                    }
                    video.cleanup()
                }
            } else if let video = videos.first {
                videos.dropFirst().forEach { $0.cleanup() }
                self.busyText = "解析视频"
                let extractor = try await VideoFrameExtractor.make(url: video.url)
                self.videoSession = VideoEditSession(id: "file-\(UUID().uuidString)",
                                                     name: video.name,
                                                     url: video.url,
                                                     extractor: extractor)
                openedVideo = video.name
            }

            // 一个都处理不了时，给出具体原因，而不是弹一句「完成」
            if succeeded == 0, videoSucceeded == 0, openedVideo == nil {
                if rawFailed > 0, rawFailed == raws.count {
                    throw FujiError.rawUnsupported(rawFailed)
                }
                if videoFailed > 0 { throw FujiError.videoUnsupported("视频没能自动出图，可以点它单独用剪辑器处理。") }
                throw FujiError.fileNothingUsable
            }

            var parts: [String] = []
            if succeeded > 0 { parts.append(String(localized: "\(succeeded) 张已落地")) }
            if rawOriginalCount > 0 {
                parts.append(String(localized: "\(rawOriginalCount) 张 RAF 原件已保留 · 可在设置里导出"))
            }
            if videoSucceeded > 0 { parts.append(String(localized: "\(videoSucceeded) 段视频已出图")) }
            if let openedVideo = openedVideo { parts.append(String(localized: "视频已打开：\(openedVideo)")) }
            if videos.count > 1, openedVideo != nil { parts.append(String(localized: "另有 \(videos.count - 1) 个视频未处理")) }
            if !raws.isEmpty, rawFailed == 0, !rawAsOriginal {
                parts.append(String(localized: "其中 \(raws.count) 张 RAW 用内嵌 JPEG 出图"))
            }
            if rawFailed > 0 { parts.append(String(localized: "\(rawFailed) 张 RAW 取不到预览")) }
            if unsupportedCount > 0 { parts.append(String(localized: "\(unsupportedCount) 个格式不支持")) }
            if failed > 0 { parts.append(String(localized: "\(failed) 张失败")) }
            if videoFailed > 0 { parts.append(String(localized: "\(videoFailed) 段视频失败")) }
            self.toastText = parts.joined(separator: " · ")
        }
    }

    /// 文件选择器自己弹的错误（比如文件权限被拒），取消不算错误
    func noteFileImporterError(_ error: Error) {
        if (error as? CocoaError)?.code == .userCancelled { return }
        errorText = String(localized: "打开文件失败：\(error.localizedDescription)")
    }

    func refreshGallery() {        run("刷新列表") {
            switch self.transport {
            case .usb:
                self.usb.rebuildAssets(limit: 200)
                self.applyUSBAssets()
                await self.loadUSBThumbnails(limit: 18)

            case .wifi:
                await self.loadWiFiAssets(count: 8)
            }
        }
    }

    // MARK: - USB 列表

    private func applyUSBAssets() {
        let previous = assets
        let source = usb.listAssets()

        assets = source.map { asset in
            let old = previous.first(where: { $0.id == asset.id })
            return AssetCell(
                id: asset.id,
                index: asset.index,
                name: asset.name,
                sizeText: asset.sizeText,
                formatText: asset.formatText,
                capturedAt: asset.capturedAt,
                thumbnail: old?.thumbnail,
                thumbnailFailed: false,
                isConverting: false,
                isVideo: asset.isVideo,
                durationText: asset.durationText,
                isRaw: asset.isRaw
            )
        }

        if transport == .usb {
            cameraInfo = usb.deviceInfo
        }
    }

    private func loadUSBThumbnails(limit: Int) async {
        let source = Array(usb.listAssets().prefix(limit))

        for asset in source {
            guard !Task.isCancelled else { return }
            do {
                let data = try await usb.thumbnail(for: asset)
                guard let image = UIImage(data: data) else { continue }
                if let position = assets.firstIndex(where: { $0.id == asset.id }) {
                    assets[position].thumbnail = image
                }
            } catch {
                if let position = assets.firstIndex(where: { $0.id == asset.id }) {
                    assets[position].thumbnailFailed = true
                }
            }
        }
    }

    // MARK: - Wi-Fi 列表

    private func loadWiFiAssets(count: Int) async {
        var items: [AssetCell] = []
        for index in 1...count {
            let id = "wifi-\(index)"
            var cell = AssetCell(id: id,
                                 index: index,
                                 name: "IMG_\(String(format: "%04d", index))",
                                 sizeText: "—",
                                 formatText: "JPG",
                                 capturedAt: nil)
            do {
                let data = try await wifi.thumbnail(index: index)
                cell.thumbnail = UIImage(data: data)
            } catch {
                // 序号越界很正常（卡里没那么多张），标灰即可
                cell.thumbnailFailed = true
            }
            items.append(cell)
            assets = items
        }
    }

    // MARK: - 取原图

    private func fullImage(for cell: AssetCell) async throws -> Data {
        switch transport {
        case .usb:
            guard let asset = usb.listAssets().first(where: { $0.id == cell.id }) else {
                throw FujiError.notConnected
            }

            // RAW 不解马赛克：只把相机写进去的那张全尺寸 JPEG 取出来
            if asset.isRaw {
                busyText = String(localized: "读取 \(asset.name) 的内嵌预览")
                return try await usb.embeddedJPEG(for: asset) { ratio in
                    self.busyText = String(localized: "读取 \(asset.name) 内嵌预览 \(Int(ratio * 100))%")
                }
            }

            busyText = String(localized: "回传 \(asset.name)")
            return try await usb.fullImage(for: asset) { ratio in
                self.busyText = String(localized: "回传 \(asset.name) \(Int(ratio * 100))%")
            }

        case .wifi:
            return try await wifi.downloadImage(index: cell.index)
        }
    }

    // MARK: - USB 机身快门自动出图

    private func handleNewUSBAsset(_ asset: CameraAsset) async {
        applyUSBAssets()

        guard autoImportFromBody, transport == .usb, !isBusy else {
            // 三个条件哪个没过都要留痕。上次排查时这里完全静默，
            // 日志里只有「轮询到 2 个文件」，看不出为什么没回传。
            DebugLog.shared.add("USB 新文件 \(asset.name) 未自动处理："
                                + String(localized: "开关=\(autoImportFromBody) 通道=\(transport) 忙=\(isBusy)"))
            toastText = asset.isVideo
                ? String(localized: "相机里多了一段 \(asset.name)，点它可以转 Live 图")
                : String(localized: "相机里多了一张 \(asset.name)")
            return
        }

        busyText = String(localized: "回传 \(asset.name)")
        do {
            if asset.isVideo {
                // 视频要整段落盘，不能走 fullImage（会整段读进内存）
                let url = try await usb.downloadFile(for: asset) { ratio in
                    self.busyText = String(localized: "回传 \(asset.name) \(Int(ratio * 100))%")
                }
                defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                try await publishVideo(url: url, name: asset.name)
            } else if asset.isRaw {
                if shotOutput == .still {
                    // 纯净原片：整段回传 RAF 原件（只读内嵌 JPEG 那一段是拿不到原件的）。
                    // 预览从同一份字节里抽，只在内存里用来做缩略图。
                    busyText = String(localized: "回传 RAF 原件 \(asset.name)")
                    let url = try await usb.downloadFile(for: asset) { ratio in
                        self.busyText = String(localized: "回传 RAF 原件 \(Int(ratio * 100))%")
                    }
                    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                    let raw = try Data(contentsOf: url)   // 不用 mmap：临时目录马上要删
                    let preview = (try? RAWPreview.jpeg(from: raw)) ?? Data()
                    try await deliverRAWOriginal(data: raw, name: asset.name,
                                                 previewJPEG: preview)
                } else {
                    let data = try await usb.embeddedJPEG(for: asset)
                    try await deliverPhoto(data: data, name: asset.name, note: "RAW 内嵌 JPEG")
                    if keepRAWForPost {
                        await archiveRAWForPost(asset)
                    }
                }
            } else {
                let data = try await usb.fullImage(for: asset)
                try await deliverPhoto(data: data, name: asset.name)
            }
        } catch let error as FujiError {
            errorText = error.errorDescription
            DebugLog.shared.add("自动出图失败：\(error.localizedDescription)")
        } catch {
            errorText = error.localizedDescription
            DebugLog.shared.add("自动出图失败：\(error.localizedDescription)")
        }
        busyText = nil
    }

    /// 直出/Live 图模式下额外留存 RAF 原件（后期换模拟的原料）。
    /// 放在出图之后顺序执行：先把能发的成片交给用户，再慢慢回传原件。
    private func archiveRAWForPost(_ asset: CameraAsset) async {
        do {
            let url = try await usb.downloadFile(for: asset) { ratio in
                self.busyText = String(localized: "留存 RAW \(asset.name) \(Int(ratio * 100))%")
            }
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let raw = try Data(contentsOf: url)
            let archived = try RAFStore.archive(raw, name: RAWPreview.rafName(from: asset.name))
            DebugLog.shared.add("已留存 RAW 供后期换模拟：\(archived.lastPathComponent)")
            toastText = "已出图 · RAW 原件也留好了（后期可换模拟）"
        } catch {
            DebugLog.shared.add("留存 RAW 失败 \(asset.name)：\(error.localizedDescription)")
        }
        busyText = nil
    }

    // MARK: - 合成

    private func convertToLivePhoto(data: Data) async throws {
        busyText = "生成 Live 图"
        // 水印要地点：缓存过期就最多等 2.5 秒（定位在后台继续跑，等不到就先出图）
        await ensurePlaceForWatermark()
        let builder = LivePhotoBuilder()
        let artifact = try await builder.build(from: data,
                                               options: options,
                                               watermark: watermark) { stage in
            Task { @MainActor [weak self] in self?.busyText = stage }
        }

        busyText = "写入相册"
        try await PhotoLibrarySaver.save(artifact)

        previousArtifact?.cleanup()
        previousArtifact = artifact
        lastArtifact = artifact
        let mark = watermark.enabled && watermark.hasAnyContent ? " · 含水印" : ""
        let stillImage = UIImage(contentsOfFile: artifact.photoURL.path)
        lastShot = ShotPreview(thumbnail: stillImage ?? UIImage(),
                               name: artifact.photoURL.lastPathComponent,
                               bytes: Int(artifact.diskSize),
                               at: Date(),
                               note: "Live 图" + mark,
                               isLivePhoto: true)
        toastText = String(localized: "已存入相册 · \(artifact.diskSizeText) · 长按可播放\(mark)")
    }

    // MARK: - 拍到的照片怎么落地

    /// 所有「拍到了 JPEG」的路径都走这里，按 `shotOutput` 分流。
    /// RAW 原件在纯净原片模式下不走这里，直接去 `deliverRAWOriginal`。
    ///
    /// 分成三条之后，联机拍摄模式可以完全不碰 AVFoundation 和运镜渲染 ——
    /// 从回传完成到存进相册只剩「写文件 + 交给 Photos」两步，一张 3 MB 的
    /// JPEG 通常 0.2 秒内就落地了，不用再等合成。
    private func deliverPhoto(data: Data, name: String?, note: String = "原图直存") async throws {
        switch shotOutput {
        case .live:
            try await convertToLivePhoto(data: data)
        case .developed:
            try await saveDeveloped(data: data, name: name, note: note)
        case .still:
            try await saveStill(data: data, name: name, note: note)
        }
    }

    /// 直出：体检 → 决定动还是不动 → 动就重编码，不动就原样存。
    ///
    /// 核心约束是「能不改就不改」：判定不需要动时，输出的是**输入的原始字节**，
    /// 不经过 Core Image、不经过 JPEG 编码，连一个量化表都不重算。
    private func saveDeveloped(data: Data, name: String?, note: String) async throws {
        busyText = "分析影调"
        // 水印要地点：必须在后台影调任务之前把地名落到缓存里（那边同步读）
        await ensurePlaceForWatermark()
        let strength = developStrength
        // 值类型先取出来：AutoDeveloper 在后台线程跑，不能在里面碰 @MainActor 的属性
        let wm = watermark

        // 26MP 的 Core Image 处理绝不能压在主线程上：0.3~0.9 秒足够卡出一个
        // 掉帧的取景框。AutoDeveloper 本身不持有可变状态，可以放心跨线程。
        let outcome = await Task.detached(priority: .userInitiated) { () -> DevelopOutcome? in
            AutoDeveloper.shared.develop(jpeg: data, strength: strength, watermark: wm)
        }.value

        guard let outcome else {
            DebugLog.shared.add("直出：读不出来（不是可解 JPEG？），退回原图直存")
            try await saveStill(data: data, name: name, note: note + " · 分析失败")
            return
        }

        busyText = outcome.wasSkipped ? "存原图" : "存直出"

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FujiLive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let filename = name ?? "FUJI_\(Int(Date().timeIntervalSince1970)).jpg"
        let url = dir.appendingPathComponent(filename)
        try outcome.data.write(to: url, options: .atomic)

        try await PhotoLibrarySaver.saveStill(fileURL: url)

        // 原图留底 + 参数 sidecar（都在 App 沙盒里，相册只留成片）
        var keptName: String?
        if keepOriginalJPEG, !outcome.wasSkipped {
            keptName = DevelopStore.keepOriginal(data, name: filename)
        }
        DevelopStore.save(DevelopStore.Record(
            name: filename,
            at: Date(),
            strength: strength.rawValue,
            skipped: outcome.wasSkipped,
            elapsed: outcome.elapsed,
            pixelWidth: outcome.pixelWidth,
            pixelHeight: outcome.pixelHeight,
            stats: outcome.stats,
            plan: outcome.plan,
            originalFileName: keptName
        ))

        // 缩略图：成片一张 +（动过的话）处理前一张，长按对比用
        let after = Self.thumbnail(from: outcome.data, maxPixel: 1600) ?? UIImage()
        let before = outcome.wasSkipped ? nil : Self.thumbnail(from: data, maxPixel: 1600)

        lastShot = ShotPreview(thumbnail: after,
                               name: filename,
                               bytes: outcome.data.count,
                               at: Date(),
                               note: outcome.note,
                               before: before,
                               shareFileURL: shareableFile(data: outcome.data, name: filename))
        stillShotCount += 1
        if outcome.wasSkipped { skippedCount += 1 }

        let mark = outcome.watermarked ? " · 含水印" : ""
        if outcome.wasSkipped {
            toastText = String(localized: "第 \(stillShotCount) 张 · 判定不需要动，原图直出\(mark)")
        } else {
            toastText = String(localized: "第 \(stillShotCount) 张 · \(outcome.plan.summary)\(mark)")
        }

        let detail = outcome.stats?.brief ?? "无体检数据"
        let stage = outcome.wasSkipped
            ? (outcome.watermarked ? "跳过影调+水印" : "跳过")
            : (outcome.watermarked ? "已处理+水印" : "已处理")
        DebugLog.shared.add(String(
            format: "直出：%@ · %@ · %.2fs · %dx%d · %@",
            stage,
            outcome.note,
            outcome.elapsed,
            outcome.pixelWidth,
            outcome.pixelHeight,
            detail
        ))
    }

    /// 联机拍摄模式：原图直接进相册，顺手留一张缩略图给界面。
    private func saveStill(data: Data, name: String?, note: String) async throws {
        busyText = "存原图"

        // 落一个临时文件交给 Photos —— 走 fileURL 才能保住 EXIF 不被重编码
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FujiLive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let filename = name ?? "FUJI_\(Int(Date().timeIntervalSince1970)).jpg"
        let url = dir.appendingPathComponent(filename)
        try data.write(to: url, options: .atomic)

        try await PhotoLibrarySaver.saveStill(fileURL: url)

        lastShot = ShotPreview(thumbnail: Self.thumbnail(from: data) ?? UIImage(),
                               name: filename,
                               bytes: data.count,
                               at: Date(),
                               note: note,
                               shareFileURL: shareableFile(data: data, name: filename))
        stillShotCount += 1
        toastText = "已存原图 · 第 \(stillShotCount) 张 · \(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))"
    }

    /// 「纯净原片」+ RAW：保持 .RAF 原格式输出。
    ///
    /// 三件事一件都不做：不抽内嵌 JPEG 当成品、不重编码、不改扩展名。
    /// 顺序是「先归档、再试相册」—— iOS 18 只认 X-M5 的未压缩 RAF，
    /// 压缩 RAW 会被 Photos 拒收；那时原件依然在 App 里，随时可导出。
    /// previewJPEG 只在内存里用来生成界面缩略图，不落盘、不进相册。
    private func deliverRAWOriginal(data: Data, name: String, previewJPEG: Data) async throws {
        busyText = "归档 RAF 原件"
        let rafName = RAWPreview.rafName(from: name)
        // 一张 40–60 MB，别在 @MainActor 上同步写盘（取景会掉帧）
        let archived = try await Task.detached(priority: .userInitiated) {
            try RAFStore.archive(data, name: rafName)
        }.value

        busyText = "存 RAF 原件"
        var libraryText = "已存入相册"
        do {
            try await PhotoLibrarySaver.saveRAW(fileURL: archived)
        } catch {
            // 相册是附加通道：拒收也好、没权限也好，原件已经归档，
            // 绝不能因此弹错误打断拍摄。原因写进日志，界面如实说明。
            let reason: String
            if case FujiError.photoLibraryDenied = error {
                reason = "相册权限没开"
            } else {
                reason = "系统相册不收这个 RAW（压缩 RAW 常见）"
            }
            libraryText = String(localized: "\(reason) · 原件已留在 App 内")
            DebugLog.shared.add("纯净原片：\(reason) · RAF 原件仍在 \(archived.lastPathComponent)（\(error.localizedDescription)）")
        }

        lastShot = ShotPreview(thumbnail: Self.thumbnail(from: previewJPEG) ?? UIImage(),
                               name: archived.lastPathComponent,
                               bytes: data.count,
                               at: Date(),
                               note: "RAF 原件 · 未转 JPEG",
                               rawFileURL: archived)
        stillShotCount += 1
        toastText = String(localized: "第 \(stillShotCount) 张 · RAF 原件 · \(libraryText)")
        DebugLog.shared.add("纯净原片：\(archived.lastPathComponent) \(data.count)B · 保持 RAF 格式输出 · \(libraryText)")
    }

    /// 为「分享」准备一份本地文件：放 Caches，只保留最近几张，避免无限增长。
    private func shareableFile(data: Data, name: String) -> URL? {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FujiLiveShare", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 只留最近 8 个
        if let items = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), items.count >= 8 {
            let sorted = items.sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
            for old in sorted.dropFirst(7) { try? FileManager.default.removeItem(at: old) }
        }

        let url = dir.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            DebugLog.shared.add("分享文件写入失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// 用 ImageIO 直接解一张小图，不解全图 —— 全尺寸 JPEG 解出来要几十上百 MB。
    private static func thumbnail(from data: Data, maxPixel: Int = 1400) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }

    // MARK: - 数据管理

    /// 恢复默认设置：清偏好 + 把内存里的状态同步回默认值。
    /// 不动任何文件，也不动相册。
    func resetSettingsToDefault() {
        AppDataManager.resetSettings()

        // 内存状态同步回默认（@Published 的属性不会因为清掉 defaults 自己变）
        transport = .usb
        liveViewSize = .medium
        shotOutput = .developed
        developStrength = .light
        keepOriginalJPEG = true
        keepRAWForPost = true
        showRawFiles = true
        autoImportFromBody = true
        watermark = WatermarkSettings()
        videoPreset = VideoAutoPreset()
        options = MotionOptions()
        host = "192.168.0.1"
        deviceName = "FujiLive"
        stillShotCount = 0
        skippedCount = 0
        lastShot = nil
        toastText = "已恢复默认设置"
        DebugLog.shared.add("恢复默认设置完成")
    }

    /// 清除 App 内缓存：RAF 归档、留底原图、直出记录、分享缓存、日志、临时文件。
    /// 全部在 App 沙盒内，**不读写系统相册**。返回释放的字节数。
    @discardableResult
    func clearLocalData() -> Int64 {
        let released = AppDataManager.clearLocalFiles()
        lastShot = nil
        lastArtifact?.cleanup()
        lastArtifact = nil
        stillShotCount = 0
        skippedCount = 0
        toastText = String(localized: "已清除 App 内缓存 · 释放 \(ByteCountFormatter.string(fromByteCount: released, countStyle: .file))")
        return released
    }

    // MARK: - 通用执行包装

    /// USB 通道的链路状态（RAW 换模拟界面直接显示它）
    var usbLinkState: CameraLinkState { usb.state }
    var isRAWConversionReady: Bool { usb.isRAWConversionMode && usb.state.isReady }

    /// 当前连接相机的型号（用于判断 RAF 是否为这台机身所拍）
    var currentCameraModel: String? {
        let name = usb.deviceName.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return nil }
        // ICCameraDevice.name 通常就是 "X-M5" 这样的型号
        // 如果 tetherInfo 里有更精确的 model 字段，优先用那个
        return usb.tetherInfo?.model.isEmpty == false
            ? usb.tetherInfo?.model
            : name
    }

    // MARK: - 视频转 Live（相册）

    /// 从相册选一段视频，**强制进剪辑器**（不管「视频自动出图」开关是什么）。
    /// 「视频转 Live → 手动挑选」这条入口用它。
    func importVideoForManualEdit(_ item: PhotosPickerItem) {
        run("从相册读取视频") {
            self.busyText = "从相册读取视频"
            let movie: LibraryMovie?
            do {
                movie = try await item.loadTransferable(type: LibraryMovie.self)
            } catch {
                throw FujiError.videoUnsupported(String(localized: "从相册读取失败：\(error.localizedDescription)。存在 iCloud 上的话，先在「照片」里打开一次。"))
            }
            guard let movie else {
                throw FujiError.videoUnsupported("没读到这段视频。存在 iCloud 上的话，先在「照片」里打开一次。")
            }
            self.busyText = "解析视频"
            let extractor = try await VideoFrameExtractor.make(url: movie.url)
            self.videoSession = VideoEditSession(id: "library-\(UUID().uuidString)",
                                                 name: movie.displayName,
                                                 url: movie.url,
                                                 extractor: extractor)
        }
    }

    /// 相册里选的视频批量转成 Live 图，不管当前出图模式是什么。
    /// 返回失败清单（成功已经写进相册）。
    func importVideosToLive(_ items: [PhotosPickerItem]) async -> [String] {
        var failures: [String] = []
        var ok = 0
        for (index, item) in items.enumerated() {
            busyText = String(localized: "视频转 Live \(index + 1)/\(items.count)")
            do {
                let movie: LibraryMovie? = try await item.loadTransferable(type: LibraryMovie.self)
                guard let movie else {
                    throw FujiError.videoUnsupported("没读到这段视频。存在 iCloud 上的话，先在「照片」里打开一次。")
                }
                try await publishVideo(url: movie.url, name: movie.displayName, forceLive: true)
                try? FileManager.default.removeItem(at: movie.url.deletingLastPathComponent())
                ok += 1
            } catch {
                DebugLog.shared.add("视频转 Live 失败：\(error.localizedDescription)")
                failures.append(String(localized: "第 \(index + 1) 段：\(error.localizedDescription)"))
            }
        }
        busyText = nil
        if ok > 0 {
            toastText = failures.isEmpty ? String(localized: "已生成 \(ok) 张 Live 图") : String(localized: "生成 \(ok) 张，失败 \(failures.count) 段")
        }
        return failures
    }

    // MARK: - 相机卡素材导入（CARD READER 模式）

    /// 把相机卡里选中的素材原样导入手机相册：
    ///   · JPEG/HEIF          → 原图存入相册（不重编码）
    ///   · RAF                → 原件归档 + 尝试存相册（压缩 RAW 相册可能不收，失败不报错）
    ///   · MOV/MP4            → 视频存相册
    /// 失败逐条收集，不影响其它文件。
    func importCardAssets(_ cells: [AssetCell]) async -> [String] {
        guard usb.state.isReady, transport == .usb else {
            return ["相机未连接。请把 USB 模式设为 USB CARD READER 后重连。"]
        }
        let assets = usb.listAssets()
        var failures: [String] = []
        var ok = 0

        for (index, cell) in cells.enumerated() {
            guard let asset = assets.first(where: { $0.id == cell.id }) else {
                failures.append(String(localized: "\(cell.name)：相机里找不到这个文件"))
                continue
            }
            busyText = String(localized: "导入素材 \(index + 1)/\(cells.count) · \(cell.name)")
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("FujiLive-import-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: dir) }

                if asset.isVideo {
                    let url = try await usb.downloadFile(for: asset) { ratio in
                        self.busyText = String(localized: "回传 \(asset.name) \(Int(ratio * 100))%")
                    }
                    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                    try await PhotoLibrarySaver.saveVideo(fileURL: url)
                    ok += 1
                } else if asset.isRaw {
                    let url = try await usb.downloadFile(for: asset) { ratio in
                        self.busyText = String(localized: "回传 \(asset.name) \(Int(ratio * 100))%")
                    }
                    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                    let data = try Data(contentsOf: url)
                    let archived = try RAFStore.archive(data, name: RAWPreview.rafName(from: asset.name))
                    // 相册对压缩 RAW 可能拒收，失败不算错——原件已在归档里
                    try? await PhotoLibrarySaver.saveRAW(fileURL: archived)
                    ok += 1
                } else {
                    let data = try await usb.fullImage(for: asset) { ratio in
                        self.busyText = String(localized: "回传 \(asset.name) \(Int(ratio * 100))%")
                    }
                    let out = dir.appendingPathComponent(asset.name)
                    try data.write(to: out)
                    try await PhotoLibrarySaver.saveStill(fileURL: out)
                    ok += 1
                }
            } catch {
                DebugLog.shared.add("素材导入失败 \(cell.name)：\(error.localizedDescription)")
                failures.append("\(cell.name)：\(error.localizedDescription)")
            }
        }

        busyText = nil
        if ok > 0 {
            toastText = failures.isEmpty ? String(localized: "已导入 \(ok) 个文件") : String(localized: "已导入 \(ok) 个，\(failures.count) 个失败")
        }
        return failures
    }

    // MARK: - RAW 后期：借相机换胶片模拟

    /// 相机 USB 模式设成 USB RAW CONV./BACKUP RESTORE 后，机身会变成一个 RAW 转换器：
    /// 把 RAF 传进去、指定模拟、它用自带的 X-Processor 重新渲染一张 JPEG 回来。
    /// 这条路线的保真度等于机内直出（实测 X-M5 与内嵌 JPEG 差 0.32/255）。
    func connectForRawConversion() {
        run("连接相机") {
            self.transport = .usb
            // 宽接入：RAW 转换模式下目录是空的，TETHER 也一样
            try await self.usb.connect(allowEmptyCatalog: true, waitSeconds: 30)
            self.linkState = self.usb.state
            self.cameraInfo = self.usb.deviceInfo
            if self.usb.isRAWConversionMode {
                self.cameraBattery = await self.usb.readCameraBattery()
                self.toastText = "已连接 · RAW 转换模式"
            } else {
                self.toastText = "已连接"
            }
        }
    }

    /// 批量把 RAF 交给相机重出，成功直接写相册，返回失败清单。

    /// RAW 转换会话状态 —— RAF 上传后复用，切模拟预览只改配置不重传 RAF
    private var rawConvState: USBCameraSource.RawConversionState?
    /// 相机电量百分比（RAW 转换模式连上后读一次）
    @Published private(set) var cameraBattery: Int?
    /// 进后台导致转换会话被主动收掉，回前台要提示重连
    @Published private(set) var conversionInterrupted = false

    /// 切模拟出相机预览（缩略图 640×480，~40KB，0.3–0.5s）
    func renderConversionPreview(sim: RawSimID) async throws -> Data {
        guard var state = rawConvState else { throw RawConversionError.notReady }
        let jpeg = try await usb.renderPreview(sim: sim, state: &state)
        rawConvState = state
        return jpeg
    }

    /// 切模拟出相机全尺寸（存相册）
    func renderConversionFull(sim: RawSimID) async throws {
        guard var state = rawConvState else { throw RawConversionError.notReady }
        let jpeg = try await usb.renderFull(sim: sim, state: &state)
        rawConvState = state
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FujiLive-raw-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let outURL = dir.appendingPathComponent("\(sim.title).jpg")
        try jpeg.write(to: outURL)
        try await PhotoLibrarySaver.saveStill(fileURL: outURL)
    }

    /// 上传 RAF 并开启转换会话（后续切模拟预览复用）。
    /// 返回值 = 这张照片拍摄时用的模拟（读不出来时 nil），用来做编辑器默认选中项。
    @discardableResult
    func beginRawConversionSession(rafData: Data) async throws -> RawSimID? {
        let state = try await usb.beginConversionSession(rafData: rafData)
        rawConvState = state
        guard let code = RawConversionProfile.filmSimCode(in: state.profile) else { return nil }
        return RawSimID.fromCameraProfileCode(code)
    }

    /// 结束转换会话
    func endRawConversionSession() async {
        guard let state = rawConvState else { return }
        rawConvState = nil
        await usb.endConversionSession(state)
    }

    func convertRAFsWithCamera(_ files: [RAFFile],
                               sim: RawSimID,
                               progress: ((Int, Int) -> Void)? = nil) async -> [String] {
        guard usb.state.isReady else {
            return ["相机未连接或不在 RAW 转换模式。请把相机 USB 模式设为 USB RAW CONV./BACKUP RESTORE。"]
        }
        var failures: [String] = []
        for (index, file) in files.enumerated() {
            busyText = String(localized: "相机换模拟 \(index + 1)/\(files.count) · \(file.name)")
            progress?(index, files.count)
            do {
                let jpeg = try await usb.convertRAF(url: file.url, sim: sim)
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("FujiLive-raw-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: dir) }
                let outName = (file.name as NSString).deletingPathExtension
                    + " · \(sim.title).jpg"
                let outURL = dir.appendingPathComponent(outName)
                try jpeg.write(to: outURL)
                try await PhotoLibrarySaver.saveStill(fileURL: outURL)
            } catch {
                DebugLog.shared.add("RAW 换模拟失败 \(file.name)：\(error.localizedDescription)")
                failures.append("\(file.name)：\(error.localizedDescription)")
                // 失败后相机可能被关了会话：批处理里尝试自愈一次，别让剩余文件全废
                if !usb.state.isReady {
                    try? await usb.connect(allowEmptyCatalog: true, waitSeconds: 15)
                }
            }
        }
        busyText = nil
        progress?(files.count, files.count)
        if failures.isEmpty, !files.isEmpty {
            toastText = String(localized: "\(files.count) 张已按 \(sim.title) 出片")
        }
        return failures
    }

    private func run(_ title: String, _ work: @escaping @MainActor () async throws -> Void) {
        guard busyText == nil else { return }
        busyText = title
        errorText = nil

        Task {
            do {
                try await work()
            } catch let error as FujiError {
                self.errorText = error.errorDescription
                DebugLog.shared.add("失败：\(error.localizedDescription)")
            } catch {
                self.errorText = error.localizedDescription
                DebugLog.shared.add("失败：\(error.localizedDescription)")
            }
            self.busyText = nil
        }
    }

    private func markConverting(_ id: String, _ value: Bool) {
        if let position = assets.firstIndex(where: { $0.id == id }) {
            assets[position].isConverting = value
        }
    }

    func clearTemporaryFiles() {
        let tmp = FileManager.default.temporaryDirectory
        let contents = (try? FileManager.default.contentsOfDirectory(at: tmp,
                                                                    includingPropertiesForKeys: nil)) ?? []
        for url in contents where url.lastPathComponent.hasPrefix("FujiLive-") {
            try? FileManager.default.removeItem(at: url)
        }
        lastArtifact = nil
        previousArtifact = nil
        toastText = "临时文件已清理"
    }
}

// MARK: - 状态类型互转

extension FujiCameraClient.State {
    var linkState: CameraLinkState {
        switch self {
        case .idle:                return .idle
        case .connecting:          return .connecting
        case .handshaking(let s):  return .handshaking(s)
        case .ready:               return .ready
        case .failed(let s):       return .failed(s)
        }
    }
}
