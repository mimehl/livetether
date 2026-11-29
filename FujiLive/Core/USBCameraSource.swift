//
//  USBCameraSource.swift
//  FujiLive
//
//  USB-C 直连通道，基于 Apple 官方的 ImageCaptureCore。
//
//  ── 为什么这条路比 Wi-Fi 稳 ──
//  Wi-Fi 走的是富士私有的 PTP-IP，需要自己握手、自己拼报文，新机身随时可能改细节。
//  USB 这条走的是系统自带的 PTP 主机端实现：iOS 自己完成设备枚举和会话管理，
//  我们只调用「列文件 / 下载 / 发 PTP 指令」这些公开接口。
//  iPhone 15 起是 USB-C，插上线就能用，不需要 MFi，也不需要用户改 Wi-Fi。
//
//  ── 流程（对照 Apple 文档 Device Discovery 一节）──
//   1. 建 ICDeviceBrowser，先设 delegate 再 start（没 delegate 时 start 会被忽略）
//   2. 授权：contentsAuthorizationStatus / requestContentsAuthorization
//      ⚠️ 这两个是 ICDeviceBrowser 的实例成员，不是 ICDevice 的类方法，别写错
//   3. ICCameraDevice.delegate 赋值 → requestOpenSession()
//   4. 等 deviceDidBecomeReady(withCompleteContentCatalog:) 才能读 mediaFiles
//   5. 缩略图 requestThumbnailData(options:completion:)
//      原图 requestReadData(atOffset:length:completion:) 分块读，按 fileSize 收口
//
//  ── 关于线程 ──
//  整个类标了 @MainActor。ImageCaptureCore 的对象（尤其 mediaFiles）不是线程安全的，
//  delegate 回调本来就落在主 run loop 上，所以这里统一回主线程处理，
//  异步入口用 nonisolated + Task 跳回主线程，避免跨线程读相机对象。
//
//  ── 关于「软件快门」──
//  ICCameraDevice.requestTakePicture() 文档上只标了 macOS，iOS 大概率调不到，
//  所以做运行期探测：responds(to:) 通过就直接调，否则退回发 PTP 0x100E InitiateCapture。
//  两条都失败也不算灾难 —— 机身上按快门同样会被 didAdd 回调捕获并自动出图，
//  那才是这条通道的主路径。
//

import Foundation
import CoreGraphics
import ImageCaptureCore

@MainActor
final class USBCameraSource: NSObject {

    // MARK: - 对外状态

    private(set) var state: CameraLinkState = .idle
    private(set) var deviceName: String = ""
    private(set) var deviceInfo: String = ""
    private(set) var photoCount: Int = 0
    private(set) var videoCount: Int = 0
    private(set) var rawCount: Int = 0
    /// RAW+JPEG 模式下与 JPEG 同名、因此被折叠掉的 RAW 数量
    private(set) var hiddenRawCount: Int = 0

    /// 是否把 RAW 列进列表。设置里可以关掉。
    var includeRAW: Bool = true

    /// 相机在 TETHER 模式下不把自己当存储卡，对象列表是空的。
    /// 这种会话没有照片可导，但可以发裸 PTP 命令 —— 联机拍摄走的就是这条路。
    private(set) var isTetherMode = false
    /// 相机 USB 模式是 RAW 转换模式（USB RAW CONV./BACKUP RESTORE）。
    /// 该模式下不支持列文件，但支持 PTP RAW 转换命令。
    private(set) var isRAWConversionMode = false
    /// 探测拿到的 DeviceInfo。nil 表示还没探测过或探测失败。
    private(set) var tetherInfo: PTPDeviceInfo?
    /// 探测时读到的富士私有属性值
    private(set) var tetherPropValues: [UInt16: UInt16] = [:]

    var onStateChange: (@MainActor (CameraLinkState) -> Void)?
    var onCatalogReady: (@MainActor () -> Void)?
    var onNewAsset: (@MainActor (CameraAsset) -> Void)?
    var onDownloadProgress: (@MainActor (Double) -> Void)?

    var isReady: Bool { state.isReady }

    // MARK: - 内部

    private var browser: ICDeviceBrowser?
    /// 浏览器是否已经 start 过。
    ///
    /// 浏览器是「被动观察者」：只要它活着，相机重新枚举、拔插、上电都会通过
    /// didAdd 告诉我们。以前每连一次就新建一个、一失败就 stop，结果是
    /// 「相机刚回来的时候没人看着」—— 之后只能等用户再点一次连接，
    /// 而那时相机还在 ~30 秒的重枚举窗口里，点一次失败一次。
    /// 现在浏览器跨连接复用，只有真正 disconnect 才停。
    private var browserStarted = false
    /// 断开时的收尾任务。重连前必须等它跑完，否则新旧会话会撞在一起。
    private var teardownTask: Task<Void, Never>?
    /// 最近一次断开收尾完成的时间。
    /// 相机从「关会话」到「重新出现在 USB 总线上」大约要 5–30 秒，
    /// 这段时间里无论怎么点连接都是零设备，只能等或者拔插。
    private(set) var lastDisconnectAt: Date?
    var camera: ICCameraDevice?
    private var catalogReady = false
    private var openSessionError: String?
    /// 卡内对象列表。只读暴露给上层：CARD READER 模式下要靠「数量有没有变」
    /// 来判断电脑快门到底有没有拍成。
    private(set) var assets: [CameraAsset] = []
    /// 最近一次触发自动出图的素材 id。相机在枚举、改名、改能力时都会重复发 didAdd，
    /// 没有这个去重就会出现「同一张照片生成好几张 Live 图」。
    private var lastAutoImportedID: String = ""

    /// 新文件看门狗。相机的 ObjectAdded 事件在 CARD READER 模式下并不可靠，
    /// 所以额外挂一个主动轮询做兜底 —— 这是「拍完自动出图」能否成立的关键。
    private var watchTask: Task<Void, Never>?
    private var knownIDs: Set<String> = []
    private var watchTick = 0

    private let chunkSize = 2 * 1024 * 1024
    private let pollInterval: UInt64 = 400_000_000     // 0.4 秒
    private let watchInterval: UInt64 = 1_500_000_000  // 1.5 秒

    func setState(_ new: CameraLinkState) {
        state = new
        onStateChange?(new)
    }

    // MARK: - 连接

    /// - Parameters:
    ///   - allowEmptyCatalog: TETHER 模式下相机不把自己当存储卡，对象列表本来就是空的。
    ///     探测时置 true，跳过「没读到照片」这条判定，否则连不上就没法发 PTP 命令。
    ///   - wideMask: 放宽设备类型掩码。SDK 里只有 camera / scanner 两种类型，
    ///     但 tether 模式下的机身可能被系统归到 scanner 甚至共享设备，窄掩码就会「设备数 0」。
    ///   - waitSeconds: 等设备出现的时长。用户手动点连接给足 55 秒；
    ///     后台自动重连会分几轮，每轮短一些，好在界面上持续报进度。
    func connect(allowEmptyCatalog: Bool = false, wideMask: Bool = false, waitSeconds: Int = 55) async throws {
        guard !state.isBusy else { return }
        // 上一次断开可能还在收尾（关取景流、关会话），必须等它跑完再开新的
        if let pending = teardownTask {
            _ = await pending.value
            teardownTask = nil
        }
        // 上一次的会话必须等它真正关掉再建新的。以前是 fire-and-forget 地发 close，
        // 立刻又 open，相机侧还挂着旧会话，新一轮就会连设备都枚举不到。
        // 注意 keepBrowser：浏览器要跨连接活着，见 browserStarted 的注释。
        await closeSessionGracefully(keepBrowser: true)
        setState(.connecting)

        // 1. 浏览器：复用已有的，没有再建。授权 API 挂在浏览器实例上
        var b = ensureBrowser(wideMask: wideMask)

        await requestAuthorization(b)

        if !browserStarted {
            b.start()
            browserStarted = true
            DebugLog.shared.add("USB 开始搜索设备（mask=0x\(String(b.browsedDeviceTypeMask.rawValue, radix: 16))）")
        } else {
            DebugLog.shared.add("USB 继续用已经在跑的浏览器搜索（mask=0x\(String(b.browsedDeviceTypeMask.rawValue, radix: 16))）")
        }

        // 2. 等设备出现。
        //    为什么要这么久：X-M5 在会话关闭/拔插之后要 ~30 秒才重新枚举 USB，
        //    旧窗口只有 25 秒，实测必然「第一次连接失败、再点一次才成」。
        //    22:44 那轮日志：22:44:17 开始搜 → 21 秒后放弃 → 22:44:47 相机才出现。
        //
        //    刚断开就点连接（收尾完成不到 2 秒）时多等一拍：相机这时还在往
        //    「重新枚举」这条路上走，开头几轮必定是零设备，抢跑没有意义。
        if let t = lastDisconnectAt, Date().timeIntervalSince(t) < 2 {
            DebugLog.shared.add("USB 刚断开不久，先等 1 秒让相机开始重新枚举")
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }

        var found: ICCameraDevice?
        var hintedReplug = false
        var recycled = false
        let rounds = max(4, Int(Double(max(1, waitSeconds)) / 0.4))
        for i in 0..<rounds {
            let all = b.devices ?? []
            if let device = all.compactMap({ $0 as? ICCameraDevice }).first {
                found = device
                break
            }
            // 每 2 秒记一次。设备数 0 = 系统根本没枚举到；有设备但转换不成
            // ICCameraDevice = 类型归类不对。这两种失败原因完全不同，必须分开看。
            if i % 5 == 0 {
                let desc = all.map { d in
                    "「\(d.name ?? "?")」type=0x\(String(d.type.rawValue, radix: 16)) \(type(of: d))"
                }.joined(separator: " / ")
                DebugLog.shared.add("USB 搜索中… 第 \(i) 轮 · 可见设备 \(all.count)\(desc.isEmpty ? "" : " · " + desc)")
            }
            // 15 秒还一个设备都没有：多半是相机卡在自己的 USB 重枚举里。
            // 干等到超时很难熬，而拔插一次能让它立刻重新枚举 —— 最快的解法，直接告诉用户。
            if i == 37, all.isEmpty, !hintedReplug {
                hintedReplug = true
                DebugLog.shared.add("USB 搜索：15 秒仍零设备，提示可拔插数据线")
                setState(.handshaking("等相机重新枚举（可拔下数据线再插一次）"))
            }
            // 30 秒仍零设备：iOS 那张设备表可能卡住了。
            // 换一只浏览器重新枚举一次，比继续盯着同一只空表等要有效。
            if i == 75, all.isEmpty, !recycled {
                recycled = true
                DebugLog.shared.add("USB 搜索：30 秒零设备，换一只新浏览器重新枚举")
                recycleBrowser()
                b = ensureBrowser(wideMask: wideMask)
                if !browserStarted {
                    b.start()
                    browserStarted = true
                }
            }
            try await sleep()
        }

        guard let cam = found else {
            // ⚠️ 这里**不能**停浏览器。
            // 停掉之后相机什么时候回来就没人知道了，只能等用户再点一次连接；
            // 而上层（AppState）是靠「自动重连 + 活着的浏览器」来自愈的。
            setState(.failed("没找到相机"))
            throw FujiError.usbNotFound
        }

        camera = cam
        deviceName = cam.name ?? "相机"
        DebugLog.shared.add("USB 发现设备：\(deviceName)，传输方式 \(cam.transportType ?? "未知")")

        // 3. 开会话。delegate 必须在 requestOpenSession 之前设好，否则拿不到回调
        cam.delegate = self
        setState(.handshaking("打开会话"))
        openSessionError = nil
        // SDK 把 requestOpenSession 导入为 async throws（旧版是同步 void）
        try await cam.requestOpenSession()

        var opened = false
        for _ in 0..<50 {
            if cam.hasOpenSession { opened = true; break }
            if openSessionError != nil { break }
            try await sleep()
        }

        if !opened {
            let detail = openSessionError ?? "会话未建立"
            camera = nil
            setState(.failed(detail))
            throw FujiError.usbSessionFailed(detail)
        }

        // 4. 等目录枚举完成。没等完就读 mediaFiles 会拿到空数组
        setState(.handshaking("枚举存储卡"))
        let catalogRounds = allowEmptyCatalog ? 20 : 150
        for _ in 0..<catalogRounds {
            if catalogReady { break }
            if cam.contentCatalogPercentCompleted >= 100 {
                catalogReady = true
                break
            }
            try await sleep()
        }

        if !catalogReady {
            DebugLog.shared.add("USB 目录枚举超时，按已枚举到的内容继续")
        }

        rebuildAssets(limit: 200)

        // 对象列表为空有两种完全不同的原因：卡确实空，或者相机在 TETHER 模式
        // —— 后者不把自己当存储卡，但 PTP 通道是通的。
        // 用一次 GetDeviceInfo 来区分：能解析出合法 DeviceInfo，就是联机会话。
        if photoCount == 0 && videoCount == 0 && rawCount == 0 && hiddenRawCount == 0 {
            setState(.handshaking("探测 PTP 通道"))
            let probe = await probeTether(timeout: 6)
            if probe.deviceInfoRead {
                isTetherMode = true
                // 再探测是否为 RAW 转换模式：读 0xD185 看是否返回合法配置
                do {
                    let (rdata, rresp, _) = try await sendPTPTracking(0x1015, params: [0xD185], timeout: 6)
                    if rresp?.isOK == true, rdata.count >= RawConversionProfile.minimumLength {
                        isRAWConversionMode = true
                        deviceInfo = String(localized: "\(deviceName) · RAW 转换模式")
                        DebugLog.shared.add("USB 探测：RAW 转换模式 — 0xD185 返回 \(rdata.count)B")
                    } else {
                        DebugLog.shared.add("USB 探测：0xD185 返回 0x\(String(rresp?.code ?? 0xFFFF, radix: 16))，非 RAW 转换模式")
                    }
                } catch {
                    DebugLog.shared.add("USB 探测：0xD185 读取出错，非 RAW 转换模式")
                }
                if isRAWConversionMode {
                    setState(.ready)
                    DebugLog.shared.add("USB 就绪（RAW 转换）：\(deviceInfo)")
                    onCatalogReady?()
                    return
                }
                // 存储数为 0 = 相机确实不把卡暴露出来（tether 模式的典型表现）；
                // 有存储但还是没对象 = 卡是空的。两种情况都用 PTP 拍照这条路。
                if let n = probe.storageCount, n > 0 {
                    deviceInfo = String(localized: "\(deviceName) · PTP 已通 · 存储卡为空")
                } else {
                    deviceInfo = String(localized: "\(deviceName) · TETHER 模式（相机不暴露存储卡）")
                }
                setState(.ready)
                DebugLog.shared.add("USB 就绪（TETHER）：\(deviceInfo)")
                onCatalogReady?()
                startTetherWatch()
                return
            }
            if !allowEmptyCatalog {
                // 这个会话什么都读不到，必须关掉再报错。
                // 留着它，相机就一直「被占用」，下一次连接又要白等 30 秒；
                // 更糟的是杀进程之后相机还挂着一个没人用的会话。
                camera = nil
                cam.delegate = nil
                try? await cam.requestCloseSession()
                setState(.failed("没读到照片"))
                throw FujiError.usbEmptyCatalog
            }
        }

        setState(.ready)
        DebugLog.shared.add("USB 就绪：\(deviceInfo)")
        // CARD READER 模式下把能力列出来：这台机身会不会同时保留 PTP 传输层，
        // 直接决定「U 盘模式能不能也开取景」。只读属性，不发任何命令。
        let caps = cam.capabilities.map { "\($0)" }.joined(separator: ",")
        DebugLog.shared.add("USB 能力（CARD READER）「\(caps)」")
        onCatalogReady?()
        startWatchingForNewFiles()
    }

    func disconnect() {
        stopWatching()
        let cam = camera
        cam?.delegate = nil

        // 收尾顺序：关取景流(0x1018) → 关 PTP 会话 → 清本地状态。
        // 这几步要等相机的 PTP 往返（几百毫秒），所以放后台跑，界面立刻回到「未连接」。
        // 顺序反了的话相机就停在「有会话、还开着取景流」的半开状态 ——
        // 之后不管谁连上来，0x101C 都只会回 0xA002，表现就是黑屏或者干脆连不上。
        let previous = teardownTask
        teardownTask = Task { [weak self] in
            if let previous { _ = await previous.value }
            guard let self else { return }
            await self.suspendLiveViewForBackground(scene: "断开")
            try? await cam?.requestCloseSession()
            self.camera = nil
            // ⚠️ 这里必须保留浏览器。
            // 浏览器是「相机重新枚举回来了」的唯一信息源：它活着，didAdd 会照常回调。
            // 以前断开时把它停掉，用户紧接着点连接就只能新建一只从零开始等，
            // 而相机这时正好处在自己 5–30 秒的重枚举窗口里 ——
            // 日志里「断开 1 秒后重连、连续 58 秒零设备」就是这么来的。
            self.resetLocal(keepBrowser: true)
            self.lastDisconnectAt = Date()
            DebugLog.shared.add("USB 已断开（取景与会话都收尾完毕）· 浏览器继续盯着设备")
        }
        // 不等收尾：界面马上要显示未连接。
        // 取景任务故意留给上面的 suspendLiveViewForBackground 去停 ——
        // 那里会等它把 0x1018 真发完，而不是 cancel 完就跑。
        isLiveViewOn = false
        setState(.idle)
    }

    /// 关会话并等它真的关掉。
    /// 差别在于「等」：相机侧会话没释放就重新 open，新一轮连设备都枚举不到 ——
    /// 日志里那次「第一次能看到 X-M5、12 秒后重试却是 0 个设备」就是这么来的。
    ///
    /// - Parameter keepBrowser: 重连时传 true。浏览器要一直活着，
    ///   相机在 ~30 秒后重新枚举时我们才能第一时间看到它。
    private func closeSessionGracefully(keepBrowser: Bool = false) async {
        if let cam = camera {
            stopWatching()
            cam.delegate = nil
            camera = nil
            try? await cam.requestCloseSession()
        }
        resetLocal(keepBrowser: keepBrowser)
    }

    private func resetLocal(keepBrowser: Bool = false) {
        stopWatching()
        stopLiveView()
        stopTetherWatch()
        camera = nil
        if !keepBrowser { stopBrowser() }
        catalogReady = false
        openSessionError = nil
        assets = []
        lastAutoImportedID = ""
        knownIDs = []
        watchTick = 0
        photoCount = 0
        videoCount = 0
        rawCount = 0
        hiddenRawCount = 0
        isTetherMode = false
        isRAWConversionMode = false
        tetherInfo = nil
        tetherPropValues = [:]
        pcModeReady = false
        isCapturing = false
        isRecording = false
        liveViewFrameCount = 0
        lastLiveViewFailure = nil
        openCaptureTx = nil
        ptpTransactionID = 1
        // 断线时把排队等锁的任务全部放行：它们会因为 camera == nil 立刻抛 notConnected，
        // 不能留在队列里永远等下去。
        ptpWaiters.forEach { $0.resume() }
        ptpWaiters.removeAll()
        ptpLocked = false
        deviceName = ""
        deviceInfo = ""
        setState(.idle)
    }

    // MARK: - 新文件看门狗

    /// 机身按快门之后，相机不一定会发 ObjectAdded。CARD READER 模式下尤其不可靠，
    /// 所以除了被动等事件，再加一层主动轮询：每 1.5 秒重新枚举一次，比较 id 集合。
    ///
    /// 有事件时约 0.2 秒响应；没有事件时 1.5 秒兜底。两条路都会走到 `onNewAsset`，
    /// 重复触发由 `lastAutoImportedID` 挡住。
    func startWatchingForNewFiles() {
        stopWatching()
        knownIDs = Set(assets.map { $0.id })
        watchTick = 0
        DebugLog.shared.add("USB 新文件看门狗启动 · 每 1.5 秒检查一次")

        watchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled, let self = self else { return }
                self.watchOnce()
            }
        }
    }

    func stopWatching() {
        watchTask?.cancel()
        watchTask = nil
    }

    private func watchOnce() {
        guard camera != nil, catalogReady else { return }

        let before = knownIDs
        let rebuilt = rebuildAssets(limit: 200)
        let after = Set(rebuilt.map { $0.id })
        knownIDs = after

        watchTick += 1
        // 每分钟一条心跳：出问题时能看出「到底有没有在查」，而不是一片空白。
        // 带上 knownIDs 的数量，才能区分「没扫到」和「扫到了但被判成已知」。
        if watchTick % 40 == 0 {
            DebugLog.shared.add("USB 轮询中 · 卡内 \(rebuilt.count) 个文件 · 已知 \(knownIDs.count) 个")
        }

        guard after != before else { return }

        DebugLog.shared.add("USB 轮询：文件数 \(before.count) → \(after.count)")
        onCatalogReady?()

        // 只把最新一张交给自动出图；视频要用户自己在剪辑器里挑帧，不自动处理
        guard let fresh = rebuilt.first(where: { !before.contains($0.id) }),
              fresh.id != lastAutoImportedID,
              !fresh.isVideo else {
            let fresh = rebuilt.first(where: { !before.contains($0.id) })
            DebugLog.shared.add("USB 轮询：新文件 \(fresh?.name ?? "?") 未自动处理"
                                + String(localized: "（视频=\(fresh?.isVideo ?? false) 已处理过=\(fresh?.id == lastAutoImportedID)）"))
            return
        }

        lastAutoImportedID = fresh.id
        DebugLog.shared.add("USB 轮询发现新文件：\(fresh.name)")
        onNewAsset?(fresh)
    }

    private func stopBrowser() {
        browser?.delegate = nil
        browser?.stop()
        browser = nil
        browserStarted = false
    }

    /// 换一只新浏览器重新枚举。只有重试到后面几轮才会用：
    /// 万一是 iOS 那边的设备表卡住了（一直报 0 个设备），
    /// 重新建一只、重新 start 是最便宜的解法。
    /// 立刻就会在 connect() 里被 ensureBrowser() 重建，中间不留观察空档。
    func recycleBrowser() {
        guard browser != nil else { return }
        DebugLog.shared.add("USB 换一只新浏览器重新枚举设备")
        stopBrowser()
    }

    /// 建浏览器（或复用已经建好的那个）。
    /// SDK 只定义了 camera(0x1) / scanner(0x2) 两种类型位，位置位里 local=0x100。
    /// 之前固定 camera|local，tether 模式下实测「设备数 0」；宽掩码把所有位置位都打开，
    /// 用来排除「设备其实在，只是被归类到 camera 以外」这种可能。
    private func ensureBrowser(wideMask: Bool) -> ICDeviceBrowser {
        let typeBits = ICDeviceTypeMask.camera.rawValue | ICDeviceTypeMask.scanner.rawValue
        let locationBits: UInt
        if wideMask {
            locationBits = ICDeviceLocationTypeMask.local.rawValue
                | ICDeviceLocationTypeMask.shared.rawValue
                | ICDeviceLocationTypeMask.bonjour.rawValue
                | ICDeviceLocationTypeMask.bluetooth.rawValue
        } else {
            locationBits = ICDeviceLocationTypeMask.local.rawValue
        }
        let mask = ICDeviceTypeMask(rawValue: typeBits | locationBits) ?? .camera

        if let existing = browser {
            // 掩码变了（探测 PTP 通道时会用宽掩码）：停下、改掩码，
            // 由连接流程重新 start —— 运行中改掩码不一定生效
            if existing.browsedDeviceTypeMask.rawValue != mask.rawValue {
                existing.stop()
                browserStarted = false
                existing.browsedDeviceTypeMask = mask
            }
            return existing
        }

        let b = ICDeviceBrowser()
        b.delegate = self
        b.browsedDeviceTypeMask = mask
        browser = b
        browserStarted = false
        return b
    }

    func sleep() async throws {
        try await Task.sleep(nanoseconds: pollInterval)
    }

    /// 外部相机的照片读取权限。iOS 14+ 提供，本工程最低 17。
    ///
    /// ⚠️ `ICAuthorizationStatus` 在 Swift 里是字符串枚举（NS_TYPED_ENUM），
    ///    不是带 `.authorized` 的整数枚举，所以这里只记录不硬判 ——
    ///    用户拒绝时后续目录会是空的，由 usbEmptyCatalog 那条提示引导去设置里打开。
    private func requestAuthorization(_ browser: ICDeviceBrowser) async {
        let status = await withCheckedContinuation { (cont: CheckedContinuation<ICAuthorizationStatus, Never>) in
            browser.requestContentsAuthorization { result in
                cont.resume(returning: result)
            }
        }
        DebugLog.shared.add("USB 目录访问授权：\(status.rawValue)")
    }

    // MARK: - 列表

    func listAssets() -> [CameraAsset] { assets }

    @discardableResult
    func rebuildAssets(limit: Int) -> [CameraAsset] {
        guard let camera = camera else {
            assets = []
            return []
        }

        let files = (camera.mediaFiles ?? []).compactMap { $0 as? ICCameraFile }
        let rawFiles = files.filter { Self.isRawFile($0) }
        let movieFiles = files.filter { !Self.isRawFile($0) && Self.isMovieFile($0) }
        let imageFiles = files.filter {
            !Self.isRawFile($0) && !Self.isMovieFile($0) && Self.isImageFile($0)
        }

        // RAW+JPEG 模式下同一张照片会存两份，文件名只差扩展名。
        // 默认只列 JPEG：RAW 里的内嵌预览和它就是同一张画面，列两遍只会让人点错。
        let photoStems = Set(imageFiles.map { Self.stem(of: $0) })
        let listedRaw = includeRAW ? rawFiles.filter { !photoStems.contains(Self.stem(of: $0)) } : []
        let duplicateRaw = includeRAW ? rawFiles.count - listedRaw.count : rawFiles.count

        let sorted = (imageFiles + listedRaw + movieFiles).sorted { lhs, rhs in
            let l = lhs.creationDate ?? Date.distantPast
            let r = rhs.creationDate ?? Date.distantPast
            if l != r { return l > r }
            return (lhs.name ?? "") > (rhs.name ?? "")
        }

        var result: [CameraAsset] = []
        for (offset, file) in sorted.prefix(limit).enumerated() {
            let name = file.name ?? "IMG_\(String(format: "%04d", offset + 1))"
            let stamp = Int(file.creationDate?.timeIntervalSince1970 ?? 0)
            let movie = Self.isMovieFile(file)
            result.append(
                CameraAsset(
                    id: "usb-\(stamp)-\(name)",
                    index: offset + 1,
                    name: name,
                    isRaw: Self.isRawFile(file),
                    byteSize: Int64(file.fileSize),
                    capturedAt: file.creationDate,
                    handle: file,
                    isVideo: movie,
                    duration: movie ? file.duration : 0
                )
            )
        }

        assets = result
        photoCount = imageFiles.count
        videoCount = movieFiles.count
        rawCount = listedRaw.count
        hiddenRawCount = duplicateRaw

        var info = deviceName
        if photoCount > 0 { info += String(localized: " · \(photoCount) 张") }
        if rawCount > 0 { info += String(localized: " · \(rawCount) 张 RAW") }
        if videoCount > 0 { info += String(localized: " · \(videoCount) 段视频") }
        if hiddenRawCount > 0 { info += String(localized: "（\(hiddenRawCount) 张 RAW 与 JPEG 同名，已折叠）") }
        deviceInfo = info

        return result
    }

    /// 文件名去掉扩展名，用来把 RAF 和同名 JPG 认成同一张
    private static func stem(of file: ICCameraFile) -> String {
        let name = file.name ?? ""
        return (name as NSString).deletingPathExtension.uppercased()
    }

    private static func isMovieFile(_ file: ICCameraFile) -> Bool {
        if let uti = file.uti, uti.hasPrefix("public.movie") { return true }
        let ext = ((file.name ?? "") as NSString).pathExtension.lowercased()
        return ["mov", "mp4", "m4v"].contains(ext)
    }

    private static func isRawFile(_ file: ICCameraFile) -> Bool {
        if file.isRaw { return true }
        let ext = ((file.name ?? "") as NSString).pathExtension.lowercased()
        return ext == "raf" || ext == "dng"
    }

    private static func isImageFile(_ file: ICCameraFile) -> Bool {
        if let uti = file.uti, uti.hasPrefix("public.image") { return true }
        let ext = ((file.name ?? "") as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "heic", "hif", "heif", "png"].contains(ext)
    }

    // MARK: - RAW：只取内嵌 JPEG
    //
    //  RAF 里本来就存了一张全分辨率 JPEG 预览。整段回传 30 MB 只是为了拿到它很不划算，
    //  所以先读 128 字节头部拿到偏移和长度，再按范围读那一段（通常 3–6 MB）。
    //  相机不支持随机读、或头部字段不可信时，退回整段下载 + 扫描。

    func embeddedJPEG(for asset: CameraAsset,
                      progress: (@MainActor (Double) -> Void)? = nil) async throws -> Data {
        guard let file = asset.handle as? ICCameraFile else { throw FujiError.notConnected }

        let total = Int64(file.fileSize)
        // 头部读失败不算致命：下面会退回整段下载
        let header = (try? await readChunk(file, offset: 0, length: RAWPreview.headerLength)) ?? Data()

        guard header.count >= RAWPreview.headerLength,
              let range = RAWPreview.embeddedRange(in: header) else {
            DebugLog.shared.add("USB RAW：头部没有可用的 JPEG 偏移，退回整段下载")
            let url = try await downloadFile(for: asset, progress: progress)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            return try RAWPreview.jpeg(from: url)
        }

        if total > 0, Int64(range.offset + range.length) > total {
            throw FujiError.rawNoPreview(String(localized: "\(asset.name) 头部记录的预览长度超出文件大小。"))
        }

        DebugLog.shared.add("USB RAW：跳过马赛克数据，只读内嵌 JPEG \(range.offset)+\(range.length) / 共 \(total) 字节")

        var buffer = Data()
        buffer.reserveCapacity(range.length)

        while buffer.count < range.length {
            if Task.isCancelled { throw FujiError.cancelled }
            let want = min(chunkSize, range.length - buffer.count)
            let chunk = try await readChunk(file,
                                            offset: Int64(range.offset + buffer.count),
                                            length: want)
            if chunk.isEmpty { break }
            buffer.append(chunk)
            progress?(Double(buffer.count) / Double(range.length))
        }

        guard buffer.count == range.length else {
            // 半截 JPEG 交给解码器只会得到一个「解码失败」，不如把实际字节数说清楚
            throw FujiError.rawNoPreview(String(localized: "内嵌预览只读到 \(buffer.count) / \(range.length) 字节，数据不完整。"))
        }
        return try RAWPreview.validatedJPEG(buffer)
    }

    // MARK: - 缩略图

    func thumbnail(for asset: CameraAsset) async throws -> Data {
        guard let file = asset.handle as? ICCameraFile else { throw FujiError.notConnected }

        return try await withTimeout(20) {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                file.requestThumbnailData(options: nil) { data, error in
                    if let error = error {
                        cont.resume(throwing: error)
                    } else if let data = data, !data.isEmpty {
                        cont.resume(returning: data)
                    } else {
                        cont.resume(throwing: FujiError.usbNoThumbnail)
                    }
                }
            }
        }
    }

    // MARK: - 原图

    func fullImage(for asset: CameraAsset, progress: (@MainActor (Double) -> Void)? = nil) async throws -> Data {
        guard let file = asset.handle as? ICCameraFile else { throw FujiError.notConnected }

        let total = Int64(file.fileSize)
        DebugLog.shared.add("USB 下载 \(asset.name)，标称 \(total) 字节")

        if total <= 0 {
            // 少数机身不报 fileSize，只能一路读到空块为止
            var buffer = Data()
            while buffer.count < 200 * 1024 * 1024 {
                let chunk = try await readChunk(file, offset: Int64(buffer.count), length: chunkSize)
                if chunk.isEmpty { break }
                buffer.append(chunk)
                if chunk.count < chunkSize { break }
            }
            guard !buffer.isEmpty else { throw FujiError.imageDecodeFailed }
            return buffer
        }

        var buffer = Data()
        buffer.reserveCapacity(Int(total))

        while Int64(buffer.count) < total {
            let remaining = total - Int64(buffer.count)
            let want = Int(min(Int64(chunkSize), remaining))
            let chunk = try await readChunk(file, offset: Int64(buffer.count), length: want)
            if chunk.isEmpty { break }
            buffer.append(chunk)
            let ratio = Double(buffer.count) / Double(total)
            progress?(ratio)
            onDownloadProgress?(ratio)
        }

        guard Int64(buffer.count) >= total else {
            throw FujiError.usbReadIncomplete(buffer.count, Int(total))
        }
        return buffer
    }

    // MARK: - 整段下载到文件（视频用）

    /// 视频动辄几十上百 MB，整段读进内存会直接爆掉，所以按块边读边写盘。
    /// 纯净原片模式整段回传 RAF 原件也用这条路（40–60 MB，同样不进内存)。
    func downloadFile(for asset: CameraAsset,
                      progress: (@MainActor (Double) -> Void)? = nil) async throws -> URL {
        guard let file = asset.handle as? ICCameraFile else { throw FujiError.notConnected }

        let total = Int64(file.fileSize)
        // 这条路不只服务视频：纯净原片模式要整段回传 RAF 原件也走这里
        DebugLog.shared.add("USB 整段下载 \(asset.name)，标称 \(total) 字节")

        let ext = (asset.name as NSString).pathExtension
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FujiLive-Video-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let url = directory.appendingPathComponent("source.\(ext.isEmpty ? "mov" : ext)")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: url) else {
            throw FujiError.writeFailed("无法创建临时视频文件")
        }
        defer { try? handle.close() }

        // 有些机身不报 fileSize，给一个上限免得无限读
        let ceiling = total > 0 ? total : 2 * 1024 * 1024 * 1024
        var written: Int64 = 0

        while written < ceiling {
            let want = Int(min(Int64(chunkSize), ceiling - written))
            if want <= 0 { break }
            let chunk = try await readChunk(file, offset: written, length: want)
            if chunk.isEmpty { break }
            try handle.write(contentsOf: chunk)
            written += Int64(chunk.count)
            if total > 0 {
                let ratio = Double(written) / Double(total)
                progress?(ratio)
                onDownloadProgress?(ratio)
            }
            if chunk.count < want { break }
        }

        if total > 0 && written < total {
            throw FujiError.usbReadIncomplete(Int(written), Int(total))
        }
        DebugLog.shared.add("USB 整段下载完成 \(written) 字节")
        return url
    }

    private func readChunk(_ file: ICCameraFile, offset: Int64, length: Int) async throws -> Data {        try await withTimeout(40) {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                file.requestReadData(atOffset: off_t(offset), length: off_t(length)) { data, error in
                    if let error = error {
                        cont.resume(throwing: error)
                    } else {
                        cont.resume(returning: data ?? Data())
                    }
                }
            }
        }
    }

    // MARK: - 快门

    /// 一次电脑快门的真实结果。
    ///
    /// `accepted` 的意思是「相机收下了这条指令」，不等于真的曝光 ——
    /// X-M5 在 TETHER 模式下就会回 OK 但不拍（见 tetherCapture 的注释）。
    /// 所以界面拿到 accepted 之后还要挂一个「等新文件」的观察，不能直接报成功。
    struct ShutterAttempt {
        let accepted: Bool
        let mechanism: String
        let detail: String
    }

    /// 尽力而为的软件快门。真正的可靠性来自「机身上按快门 → 新文件回调」。
    ///
    /// CARD READER 模式下这条路基本不通：相机把自己当读卡器，不开 PTP 传输层。
    /// 以前这里不管成功失败都直接 return，界面上就是「点了没反应」；现在如实返回，
    /// 让上层能给出可执行的提示。
    func triggerShutter() async -> ShutterAttempt {
        guard let cam = camera else {
            return ShutterAttempt(accepted: false, mechanism: "无设备", detail: "还没连上相机")
        }

        // ImageCaptureCore 只在相机开放 PTP 传输层时才允许发裸命令。
        // 元素类型在不同 SDK 版本里是 String 或枚举，统一转字符串判断。
        let caps = cam.capabilities.map { "\($0)" }.joined(separator: ",")
        let canPTP = caps.contains("PTPCommands")
        DebugLog.shared.add("USB 快门：模式 \(isTetherMode ? "TETHER" : "CARD READER") · PTP 通道 \(canPTP ? "可用" : "不可用")")

        guard canPTP else {
            return ShutterAttempt(
                accepted: false,
                mechanism: "PTP 通道不可用",
                detail: "相机当前是 CARD READER 模式，没有开放 PTP 传输层，设备能力里没有 PTPCommands")
        }

        // PTP InitiateCapture = 0x100E，必须带 12 字节容器头（sendPTP 负责）。
        do {
            let reply = try await sendPTP(PTPTether.Opcode.initiateCapture,
                                          params: [0, 0],      // storageID=0 默认卡，objectFormat=0 未指定
                                          timeout: 10)
            let label = reply.response?.label ?? "无响应容器"
            DebugLog.shared.add("USB 快门：PTP 0x100E → \(label)")
            guard reply.response?.isOK ?? false else {
                return ShutterAttempt(accepted: false,
                                      mechanism: "PTP 0x100E",
                                      detail: String(localized: "相机回了 \(label)"))
            }
            return ShutterAttempt(accepted: true,
                                  mechanism: "PTP 0x100E",
                                  detail: "相机接受了快门指令")
        } catch {
            DebugLog.shared.add("USB 快门：PTP 0x100E 超时或失败（\(error.localizedDescription)）")
            return ShutterAttempt(accepted: false,
                                  mechanism: "PTP 0x100E",
                                  detail: "相机没有响应（等了 10 秒）")
        }
    }

    /// 断开重连。用来在用户改完相机 USB 模式后重新判定 CARD READER / TETHER，
    /// 不重连的话 `isTetherMode` 永远是上一次的结论。
    func reconnect() async throws {
        // 注意这里不关浏览器：相机改完模式会重新枚举 USB，
        // 浏览器一直在跑才能更快看到它回来。
        await closeSessionGracefully(keepBrowser: true)
        try await connect()
    }

    // MARK: - 裸 PTP 命令（TETHER 探测与软件快门共用）

    /// 事务 ID 由发起方维护。ImageCaptureCore 自己也在用它那套，
    /// 所以探测时把每次的 txid 打出来，遇到 0x2004 InvalidTransactionID 才好定位。
    private var ptpTransactionID: UInt32 = 1

    // 取景循环（9 fps）和看门狗（1.2 s）会同时发命令。PTP 是一问一答的，
    // 两条流交叉发出去，事务号会错配，表现为「偶尔取回一张不该有的图」。
    // 这里做一把主线程上的等待锁，把命令排成一条队。
    private var ptpLocked = false
    private var ptpWaiters: [CheckedContinuation<Void, Never>] = []

    private func lockPTP() async {
        if !ptpLocked {
            ptpLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            ptpWaiters.append(continuation)
        }
    }

    private func unlockPTP() {
        if ptpWaiters.isEmpty {
            ptpLocked = false
        } else {
            ptpWaiters.removeFirst().resume()
        }
    }

    func sendPTP(_ opcode: UInt16,
                         params: [UInt32] = [],
                         outData: Data? = nil,
                         timeout: Double = 10) async throws -> (data: Data, response: PTPTether.Response?) {
        let r = try await sendPTPTracking(opcode, params: params, outData: outData, timeout: timeout)
        return (r.data, r.response)
    }

    /// 同 `sendPTP`，额外把这次用掉的 TransactionID 一起返回。
    ///
    /// 只有 `TerminateOpenCapture` 需要它：PTP 规定这条命令只接受**一个**参数，
    /// 就是 `InitiateOpenCapture` 当初用掉的 TransactionID。见 terminateOpenCapture()。
    private func sendPTPTracking(_ opcode: UInt16,
                                 params: [UInt32] = [],
                                 outData: Data? = nil,
                                 timeout: Double = 10) async throws
        -> (data: Data, response: PTPTether.Response?, tx: UInt32) {
        guard let cam = camera else { throw FujiError.notConnected }
        await lockPTP()
        defer { unlockPTP() }

        let tx = ptpTransactionID
        ptpTransactionID &+= 1
        let command = PTPTether.command(opcode, params: params, transactionID: tx)

        let raw = try await withTimeout(timeout) {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, Data), Error>) in
                cam.requestSendPTPCommand(command, outData: outData) { data, response, error in
                    if let error = error {
                        cont.resume(throwing: error)
                    } else {
                        cont.resume(returning: (data, response))
                    }
                }
            }
        }
        return (raw.0, PTPTether.parseResponse(raw.1), tx)
    }

    /// 探测结果。界面展示用 text；连接流程只看 deviceInfoRead 判断是不是联机会话。
    struct TetherProbe {
        let text: String
        /// GetDeviceInfo 是否拿到了合法数据 —— 这是「PTP 通道确实通」的唯一硬证据
        let deviceInfoRead: Bool
        let info: PTPDeviceInfo?
        let storageCount: Int?
        let propertyCount: Int

        var supportsCapture: Bool {
            info?.supports(PTPTether.Opcode.initiateCapture) ?? false
        }
    }

    /// 只读探测：发 GetDeviceInfo，再逐个读富士私有属性。
    /// 不写任何设置，相机状态不会被改变。
    @discardableResult
    func probeTether(timeout: Double = 10) async -> TetherProbe {
        var lines: [String] = []
        var didReadInfo = false
        var parsed: PTPDeviceInfo?
        var storageCount: Int?
        var okProps = 0

        func log(_ line: String) {
            lines.append(line)
            DebugLog.shared.add("探测 · \(line)")
        }
        func report(_ didReadInfo: Bool) -> TetherProbe {
            tetherInfo = parsed
            return TetherProbe(text: lines.joined(separator: "\n"),
                               deviceInfoRead: didReadInfo,
                               info: parsed,
                               storageCount: storageCount,
                               propertyCount: okProps)
        }

        guard let cam = camera else {
            log("没有已打开的会话，先连接相机")
            return report(false)
        }

        log(String(localized: "设备「\(deviceName)」 · hasOpenSession=\(cam.hasOpenSession)"))
        log("capabilities「\(cam.capabilities)」")
        log(String(localized: "存储卡里可见对象：\(cam.mediaFiles?.count ?? 0) 个"))

        // 1. GetDeviceInfo —— 整条链路的试金石
        do {
            let r = try await sendPTP(PTPTether.Opcode.getDeviceInfo, timeout: timeout)
            let label = r.response?.label ?? "无响应容器"
            log(String(localized: "GetDeviceInfo(0x1001) → \(label)，数据 \(r.data.count)B"))
            let accepted = r.response?.isOK ?? true
            if accepted, r.data.count >= 10 {
                didReadInfo = true
                let info = PTPTether.parseDeviceInfo(r.data)
                parsed = info
                info.summary.forEach(log)
                log(String(localized: "原始数据 \(r.data.hexDump(limit: 96))"))
            } else if !r.data.isEmpty {
                log(String(localized: "有 \(r.data.count)B 数据但不是 OK 响应，原始 \(r.data.hexDump(limit: 64))"))
            }
        } catch {
            log(String(localized: "GetDeviceInfo 失败：\(error.localizedDescription)"))
        }

        // 2. GetStorageIDs —— 判断相机到底还暴不暴露存储
        do {
            let r = try await sendPTP(PTPTether.Opcode.getStorageIDs, timeout: timeout)
            // 能拿到 OK 的存储列表，说明 PTP 通道一定是通的。
            // 有些固件的 GetDeviceInfo 会因为厂商扩展字段太长而被截断/拒绝，
            // 这时这条就是第二重证据 —— 不能因为一条命令失败就判定整条路不通。
            if r.response?.isOK ?? false, !didReadInfo {
                didReadInfo = true
                log("GetDeviceInfo 没拿到，但 GetStorageIDs 成功 —— PTP 通道仍然可用")
            }
            if r.data.count >= 4 {
                let n = Int(r.data.leUInt32(0))
                storageCount = n
                var ids: [String] = []
                for i in 0..<min(n, 4) {
                    let off = 4 + i * 4
                    if off + 4 <= r.data.count {
                        ids.append(String(format: "0x%08X", r.data.leUInt32(off)))
                    }
                }
                log("GetStorageIDs(0x1004) → \(r.response?.label ?? "-") · \(n) 个存储 \(ids.joined(separator: " "))")
            } else {
                log("GetStorageIDs(0x1004) → \(r.response?.label ?? "-") · 无数据")
            }
        } catch {
            log(String(localized: "GetStorageIDs 失败：\(error.localizedDescription)"))
        }

        // 3. 结论
        if let info = parsed {
            log("—— 判断 ——")
            // 数据不完整时不能把「没读到」说成「不支持」—— 这两个结论导向完全不同的修法
            func verdict(_ supported: Bool) -> String {
                if supported { return "是" }
                return info.truncatedAt == nil ? "否" : "未知（数据不完整）"
            }
            log(String(localized: "富士厂商扩展（VendorExtensionID=0x0E 或描述含 fujifilm）：\(verdict(info.isFujiVendor))"))
            log("支持 0x100E 软件触发快门：\(verdict(info.supports(PTPTether.Opcode.initiateCapture)))")
            log("支持 0x101C 开始开放拍摄（取景）：\(verdict(info.supports(PTPTether.Opcode.initiateOpenCapture)))")
            log("支持 0x1018 结束开放拍摄：\(verdict(info.supports(PTPTether.Opcode.terminateOpenCapture)))")
            log("支持 0x9022 富士取景预览：\(verdict(info.supports(PTPTether.Opcode.fujiGetCapturePreview)))")
            log("支持 0x9020 开始录制 / 0x9021 停止录制：\(verdict(info.supports(PTPTether.Opcode.fujiInitiateMovieCapture))) / \(verdict(info.supports(PTPTether.Opcode.fujiTerminateMovieCapture)))")
            log("支持 0x101B 分段读（视频落盘）：\(verdict(info.supports(PTPTether.Opcode.getPartialObject)))")
            log("支持 0x1015 读属性：\(verdict(info.supports(PTPTether.Opcode.getDevicePropValue)))")
            log("支持 0x1016 写属性：\(verdict(info.supports(PTPTether.Opcode.setDevicePropValue)))")
        }

        // 4. 富士私有属性
        log("—— 富士私有属性 ——")
        for prop in PTPTether.probeProperties {
            do {
                let r = try await sendPTP(PTPTether.Opcode.getDevicePropValue,
                                          params: [UInt32(prop.code)],
                                          timeout: timeout)
                let label = r.response?.label ?? "无响应容器"
                let value: String
                if r.data.count >= 2 {
                    let v = r.data.leUInt16(0)
                    tetherPropValues[prop.code] = v
                    okProps += 1
                    value = "值 0x\(String(format: "%04X", v))（\(v)）"
                } else {
                    value = "无数据"
                }
                log(String(format: "0x%04X %@ → %@ · %@", prop.code, prop.name, label, value))
            } catch {
                log(String(format: "0x%04X %@ → 异常 %@", prop.code, prop.name, error.localizedDescription))
            }
        }

        return report(didReadInfo)
    }

    // MARK: - 联机拍摄

    /// 读出当前对象句柄列表。失败返回空数组 —— 调用方按「没变化」处理。
    ///
    /// 取景帧（0x80000001）必须排除掉：它每取一帧就会重新出现，留着会让看门狗
    /// 以为「机身上又拍了一张」，跑去下载一张 50KB 的预览图当照片。
    private func objectHandles() async -> [UInt32] {
        guard let r = try? await sendPTP(PTPTether.Opcode.getObjectHandles,
                                         params: [0xFFFFFFFF, 0, 0],
                                         timeout: 8),
              r.response?.isOK ?? false,
              r.data.count >= 4 else { return [] }
        let count = Int(r.data.leUInt32(0))
        var out: [UInt32] = []
        out.reserveCapacity(min(count, 512))
        for i in 0..<min(count, 512) {
            let off = 4 + i * 4
            guard off + 4 <= r.data.count else { break }
            let handle = r.data.leUInt32(off)
            if handle == PTPTether.liveViewObjectHandle { continue }
            out.append(handle)
        }
        return out
    }

    // MARK: - 属性读写

    /// 读一个 UInt16 设备属性。失败返回 nil —— 调用方按「读不到」处理。
    private func readProp(_ code: UInt16, timeout: Double = 6) async -> UInt16? {
        guard let r = try? await sendPTP(PTPTether.Opcode.getDevicePropValue,
                                         params: [UInt32(code)],
                                         timeout: timeout),
              r.response?.isOK ?? false,
              r.data.count >= 2 else { return nil }
        return r.data.leUInt16(0)
    }

    /// 写一个 UInt16 设备属性。数据阶段就是裸的 2 字节小端值。
    ///
    /// 失败必须把响应码记下来：`AccessDenied`（属性只读）、`DevicePropNotSupported`
    /// （这个属性号在固件里不存在）、`无响应容器`（相机压根没回）对应三种完全不同的
    /// 修法，只记一个 "失败" 等于没记。
    @discardableResult
    private func writeProp(_ code: UInt16, _ value: UInt16, timeout: Double = 6) async -> Bool {
        var payload = Data()
        payload.appendLE(value)
        do {
            let r = try await sendPTP(PTPTether.Opcode.setDevicePropValue,
                                      params: [UInt32(code)],
                                      outData: payload,
                                      timeout: timeout)
            let ok = r.response?.isOK ?? false
            DebugLog.shared.add(String(format: "联机：写 0x%04X = 0x%04X → %@",
                                       code, value,
                                       r.response?.label ?? "无响应容器"))
            return ok
        } catch {
            DebugLog.shared.add(String(format: "联机：写 0x%04X = 0x%04X → 异常 %@",
                                       code, value, error.localizedDescription))
            return false
        }
    }

    /// 写 4 字节的整数属性。
    ///
    /// 大部分富士属性是 UINT16，但 `0xD208`（快门）按 SDK 的实现是**4 字节**：
    /// `CCameraParamRelease: movl $0xd208,%r8d ; movl $0x4,%r9d` —— 属性号 0xD208、
    /// 数据长度 4。长度不对时相机照样回 OK，就是不执行，这是「按了没反应」的根源之一。
    @discardableResult
    private func writeProp32(_ code: UInt16, _ value: UInt32, timeout: Double = 6) async -> Bool {
        var payload = Data()
        payload.append(UInt8(value & 0xFF))
        payload.append(UInt8((value >> 8) & 0xFF))
        payload.append(UInt8((value >> 16) & 0xFF))
        payload.append(UInt8((value >> 24) & 0xFF))
        do {
            let r = try await sendPTP(PTPTether.Opcode.setDevicePropValue,
                                      params: [UInt32(code)],
                                      outData: payload,
                                      timeout: timeout)
            let ok = r.response?.isOK ?? false
            DebugLog.shared.add(String(format: "联机：写 0x%04X = 0x%08X（4 字节）→ %@",
                                       code, value,
                                       r.response?.label ?? "无响应容器"))
            return ok
        } catch {
            DebugLog.shared.add(String(format: "联机：写 0x%04X = 0x%08X（4 字节）→ 异常 %@",
                                       code, value, error.localizedDescription))
            return false
        }
    }

    /// 取一个对象的完整数据 + 描述。
    func downloadObject(handle: UInt32) async throws -> (data: Data, info: PTPObjectInfo?) {
        var info: PTPObjectInfo?
        if let r = try? await sendPTP(PTPTether.Opcode.getObjectInfo, params: [handle], timeout: 10),
           let parsed = PTPTether.parseObjectInfo(r.data) {
            info = parsed
        }

        let obj = try await sendPTP(PTPTether.Opcode.getObject, params: [handle], timeout: 180)
        let ok = obj.response?.isOK ?? true
        guard ok, obj.data.count > 512 else {
            // 一条字节都没有 + 响应不是 OK，说明这个句柄在列表刷新之后已经没了
            // （富士联机缓冲会重排/回收编号）。这是「过期句柄」，不是故障 ——
            // 以前一律当成 tetherNoNewObject 往外抛，界面就会弹一个吓人的错误，
            // 而同一批里其它照片其实好好的。
            if obj.data.isEmpty, !ok {
                throw FujiError.tetherObjectGone(handle)
            }
            throw FujiError.tetherNoNewObject("对象 0x\(String(format: "%08X", handle)) 取回 \(obj.data.count) 字节（\(obj.response?.label ?? "-")）")
        }
        DebugLog.shared.add("联机：取回「\(info?.filename ?? "对象")」\(obj.data.count)B · 标称 \(info?.compressedSize ?? 0)B")
        return (obj.data, info)
    }

    // MARK: - 取联机对象（照片进内存，视频落盘）

    enum TetherPayload {
        case memory(Data)
        case file(URL)
    }

    struct TetherFetch {
        let payload: TetherPayload
        let info: PTPObjectInfo?
        /// 原始对象是 RAF/DNG，payload 已经换成抽出来的全尺寸 JPEG。
        /// 有值时 info 置 nil，下游不该再按 RAW 处理一遍。
        var rawSourceName: String? = nil
        /// 原始 RAW 的**完整字节**，一个字节都没改。
        ///
        /// 「纯净原片」要的就是它：保持 .RAF 原格式输出，不抽内嵌 JPEG 当成品、
        /// 不重编码。其他模式仍用 payload 里的 JPEG 当素材，忽略这一份。
        /// 这里只是多留一个已在 downloadObject 里读进内存的 Data 引用，不额外下载。
        var rawOriginal: Data? = nil

        var isMovie: Bool {
            if info?.isMovie == true { return true }
            // 少数机身不给 format，只能从名字猜
            let ext = (filename as NSString).pathExtension.lowercased()
            return ["mov", "mp4", "m4v"].contains(ext)
        }
        var isRaw: Bool { info?.isRaw ?? false }
        var filename: String {
            if let rawSourceName { return RAWPreview.jpegName(from: rawSourceName) }
            return info?.filename ?? "OBJECT.JPG"
        }
    }

    /// 取一个联机对象。
    ///
    /// 照片走 GetObject 一次读进内存（几 MB，无所谓）；
    /// 视频动辄几百 MB，整段塞内存会直接把 app 干掉，所以走 GetPartialObject
    /// 按 1 MB 分段落盘，回来的是文件 URL。
    func fetchTetherObject(handle: UInt32,
                           progress: (@MainActor (Double) -> Void)? = nil) async throws -> TetherFetch {
        var info: PTPObjectInfo?
        if let r = try? await sendPTP(PTPTether.Opcode.getObjectInfo, params: [handle], timeout: 8),
           let parsed = PTPTether.parseObjectInfo(r.data) {
            info = parsed
        }

        let size = Int64(info?.compressedSize ?? 0)
        let name = info?.filename ?? "OBJECT.BIN"

        // ★ RAW 必须排在「大文件」判定之前。
        //
        // X-M5 的一张 RAF 有 58 MB，下面那道 size > 40MB 的闸门会把它推去
        // downloadObjectToFile → .file 分支 → publishVideo → saveVideo，
        // 相册回 PHPhotosErrorDomain 3302 直接拒收（23:09 / 23:10 连着失败两次）。
        // 实际上 RAF 是照片，不是视频：直出/Live 用那张 3–6 MB 的内嵌 JPEG，
        // 「纯净原片」要的是整段原件，所以两种货都带回给上层（rawOriginal）。
        if (info?.isRaw ?? false) || RAWPreview.isRawName(name) {
            let (data, _) = try await downloadObject(handle: handle)
            // ObjectInfo 偶尔会把普通 JPEG 标成 0xB103；别把它再过一遍 RAW 解析
            guard !RAWPreview.isJPEG(data) else {
                return TetherFetch(payload: .memory(data), info: info)
            }
            let jpeg = try RAWPreview.jpeg(from: data)
            DebugLog.shared.add("联机 RAW：\(name) \(data.count)B → 内嵌 JPEG \(jpeg.count)B · 原件同时保留")
            return TetherFetch(payload: .memory(jpeg), info: nil,
                               rawSourceName: RAWPreview.rafName(from: name),
                               rawOriginal: data)
        }

        let looksBig = (info?.isMovie ?? false)
            || size > 40 * 1024 * 1024
            || ["mov", "mp4", "m4v"].contains((name as NSString).pathExtension.lowercased())

        if looksBig {
            let url = try await downloadObjectToFile(handle: handle,
                                                     size: size,
                                                     filename: name,
                                                     progress: progress)

            // ObjectInfo 拿不到时，大文件会一路走到这里（name 只是 OBJECT.BIN）。
            // 落盘后看一眼魔数：万一是 RAF，照样换成内嵌 JPEG，别当视频交给相册。
            if info == nil,
               let handleFD = try? FileHandle(forReadingFrom: url) {
                let head = handleFD.readData(ofLength: 16)
                try? handleFD.close()
                if RAWPreview.isRAF(head) {
                    // 必须先整段读进内存，再删临时目录：内存映射的 Data 在文件
                    // 被删掉之后不可靠，而纯净原片模式还要拿这份原件去归档。
                    let raw = try Data(contentsOf: url)
                    let jpeg = try RAWPreview.jpeg(from: raw)
                    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                    DebugLog.shared.add("联机 RAW（无 ObjectInfo）：\(url.lastPathComponent) → 内嵌 JPEG \(jpeg.count)B · 原件同时保留")
                    return TetherFetch(payload: .memory(jpeg), info: nil,
                                       rawSourceName: RAWPreview.rafName(from: name),
                                       rawOriginal: raw)
                }
            }
            return TetherFetch(payload: .file(url), info: info)
        }

        let (data, _) = try await downloadObject(handle: handle)
        return TetherFetch(payload: .memory(data), info: info)
    }

    private func downloadObjectToFile(handle: UInt32,
                                      size: Int64,
                                      filename: String,
                                      progress: (@MainActor (Double) -> Void)?) async throws -> URL {
        let ext = (filename as NSString).pathExtension
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FujiLive-Tether-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("object.\(ext.isEmpty ? "bin" : ext)")

        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let file = try? FileHandle(forWritingTo: url) else {
            throw FujiError.writeFailed("无法创建临时视频文件")
        }
        defer { try? file.close() }

        let chunk = 1_000_000
        var offset: Int64 = 0

        // GetPartialObject(对象句柄, 偏移, 本段字节数)
        while size <= 0 || offset < size {
            if Task.isCancelled { throw FujiError.cancelled }
            let want = size > 0 ? Int(min(Int64(chunk), size - offset)) : chunk
            guard want > 0 else { break }

            let r = try? await sendPTP(PTPTether.Opcode.getPartialObject,
                                       params: [handle, UInt32(offset), UInt32(want)],
                                       timeout: 60)
            guard let r, (r.response?.isOK ?? false), !r.data.isEmpty else {
                break
            }
            try file.write(contentsOf: r.data)
            offset += Int64(r.data.count)
            if size > 0 { progress?(Double(offset) / Double(size)) }
            if r.data.count < want { break }
        }

        if offset == 0 {
            // 固件不支持分段读 → 退回整段 GetObject，但要先挡住会爆内存的大文件
            if size > 400 * 1024 * 1024 {
                throw FujiError.tetherNoNewObject(
                    String(localized: "这台机身不支持分段下载，\(size / 1024 / 1024) MB 的片段整段读进内存会崩。请把片段录短一点。"))
            }
            DebugLog.shared.add("联机：分段读不可用，改整段读 \(filename)")
            let obj = try await sendPTP(PTPTether.Opcode.getObject, params: [handle], timeout: 300)
            guard (obj.response?.isOK ?? true), obj.data.count > 512 else {
                throw FujiError.tetherNoNewObject("对象 0x\(String(format: "%08X", handle)) 取回 \(obj.data.count) 字节（\(obj.response?.label ?? "-")）")
            }
            try file.write(contentsOf: obj.data)
            offset = Int64(obj.data.count)
            progress?(1)
        }

        guard offset > 512 else {
            try? FileManager.default.removeItem(at: dir)
            throw FujiError.tetherNoNewObject("对象 0x\(String(format: "%08X", handle)) 只取到 \(offset) 字节")
        }
        DebugLog.shared.add("联机：对象落盘 \(filename) \(offset)B")
        return url
    }

    // MARK: - 联机拍摄

    /// 一次联机拍摄是否正在进行。TETHER 看门狗据此让位 ——
    /// 否则它会把同一张新照片再取一遍，同一张图生成两个 Live 图。
    private(set) var isCapturing = false
    /// 是否在录制。录制期间看门狗不去取文件（MOV 还没写完）。
    private(set) var isRecording = false
    /// PC 拍摄态在本次会话里写成功过一次就不再重复写
    private var pcModeReady = false

    /// 联机拍摄。
    ///
    /// 时序对齐「机身上真的按一次快门」，而不是照搬固定延时：
    ///
    ///   写 0xD208 = 0x0200（S1 半按，触发机身自己的 AF）
    ///   → 轮询 0xD209 AFStatus，对焦结束就立刻往下走（不再睡满 5 秒）
    ///   → 写 0xD208 = 0x0304（S2 全按，相机拍）
    ///   → 写 0xD208 = 0x0004（松开，不然下次半按不会重新对焦）
    ///   → 每 100 ms 查一次新对象，出现就回传
    ///
    /// 三个容易踩的点：
    /// 1. **不要**在 S1 之后先发 InitiateCapture「踢一脚对焦」。没合焦时它必然被拒，
    ///    而这一发要占满一个超时 —— 老版本那 12 秒卡顿就是这么来的。对焦交给 S1。
    /// 2. `0xD208` 在部分机身上是只读的（AccessDenied）。写不进去时退回标准
    ///    InitiateCapture(0,0)，再不行就如实告诉用户只能用机身快门。
    /// 3. AFStatus 读不到（nil）说明这台机身不提供该属性，继续等没有意义，直接拍。
    func tetherCapture(progress: (@MainActor (String) -> Void)? = nil) async throws -> (data: Data, name: String, handle: UInt32, note: String?, rawData: Data?, rawName: String?) {
        try await performTetherCapture(progress: progress)
    }

    private func performTetherCapture(progress: (@MainActor (String) -> Void)?) async throws -> (data: Data, name: String, handle: UInt32, note: String?, rawData: Data?, rawName: String?) {
        guard camera != nil else { throw FujiError.notConnected }
        guard !isCapturing else { throw FujiError.tetherShutterRejected("上一次拍摄还没结束") }

        isCapturing = true
        defer { isCapturing = false }

        // 拍摄不关流、不暂停取景、也不写任何属性 —— 就发一条标准 InitiateCapture。
        //
        // 这套流程是**实测成功过的**（11-13 23:44 的日志，连续两次）：
        // ```
        // InitiateCapture(storage=0xFFFFFFFF format=0) → OK
        //   → 0.53s 后出现新对象 0x00000003 → GetObject 3323961B → 出图
        // ```
        // 同一台机身上 storage=0 的写法回 DevicePropNotSupported、无参数回
        // ParameterNotSupported —— 所以「相机拒绝软件快门」其实一直是参数写错。
        //
        // 反汇编 SDK 得到的「先写 0xD208 再 InitiateCapture」在 X-M5 上不成立：
        // 0xD208 写入只回 OK 不触发拍摄；更糟的是，之前为了半按去发 0x9027，
        // 而这台机身根本没声明支持 0x9027 —— 发一个未声明的 opcode 会让
        // ICCameraDevice 的通道从此只回空响应（21:49:27 就是这样死的）。
        //
        // 所以这里什么都不写、什么都不预热：一条命令，一次机会，重试也是它。
        let before = await objectHandles()
        DebugLog.shared.add("联机拍摄：拍前对象 \(before.count) 个")

        progress?("释放快门")
        var firing = await fireShutter(progress: progress)
        if case .rejected(let why) = firing, liveViewTask != nil {
            // 取景流开着时相机可能不接快门（它正忙着往外推画面）。
            // 只停我们这边的拉帧循环 —— 相机侧 OpenCapture 一个字都不动，
            // 拍完 AppState 会重新 startLiveView，循环沿用同一个会话接着拉。
            //
            // 注意只有「明确被拒」才重试。超时（.noAnswer）绝不能重发：
            // 那是相机正在曝光，重发等于按第二次快门。
            DebugLog.shared.add("联机拍摄：取景运行中快门被拒（\(why)），暂停拉帧后再试")
            await pauseLiveView(keepCaptureSession: true)
            try? await Task.sleep(nanoseconds: 150_000_000)
            let again = await fireShutter(progress: progress)
            switch again {
            case .fired(let how):  firing = .fired(why + " ｜ 暂停取景后 · " + how)
            case .noAnswer(let how): firing = .noAnswer(why + " ｜ 暂停取景后 · " + how)
            case .rejected(let how): firing = .rejected(why + " ｜ 暂停取景后 · " + how)
            }
        }

        let handle: UInt32
        switch firing {
        case .fired(let how):
            DebugLog.shared.add("联机拍摄：快门已接受（\(how)）")
            progress?("等相机写入")
            // OK 只代表相机收下了命令。慢门时它先回 OK，曝光还在后面，
            // 所以超过 6 秒还没图就把话说清楚，别让人盯着「等相机写入」发愣。
            let writingHint = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard !Task.isCancelled else { return }
                progress?("相机还在曝光 · 慢门/暗处会更久")
            }
            defer { writingHint.cancel() }
            let found = try await waitForFreshObject(after: before, how: how,
                                                     window: Self.afterShutterWindow)
            writingHint.cancel()   // 图已经到手，别再让提示改写成「还在曝光」
            handle = found

        case .noAnswer(let how):
            // 超时不是失败。InitiateCapture 是**阻塞**命令，相机的 OK 要等曝光
            // 全部结束才回来；镜头盖没开、暗处 AF 找焦点、慢门都会拖到几十秒。
            // 官方 SDK 自己给的超时就是 35 秒（CPTPCommand::InitiateCapture(...,35000)），
            // 我们以前用 12 秒，等于把「正常在曝光」判成了「相机不认软件快门」。
            DebugLog.shared.add("联机拍摄：快门命令 \(Int(Self.shutterReplyTimeout)) 秒没有回应 —— 按长曝光处理，继续等照片（\(how)）")
            progress?("等长曝光结束")
            do {
                handle = try await waitForFreshObject(after: before, how: how,
                                                      window: Self.longExposureWindow)
            } catch FujiError.tetherSoftShutterUnusable {
                throw FujiError.tetherShutterNoAnswer(how)
            }

        case .rejected(let how):
            DebugLog.shared.add("联机拍摄：快门命令被拒（\(how)）")
            throw FujiError.tetherShutterRejected(how)
        }

        // 记进看门狗基线，避免它把这张再取一遍
        tetherKnown.insert(handle)
        pendingTether.insert(handle)
        DebugLog.shared.add("联机拍摄：出现新对象 0x\(String(format: "%08X", handle))")

        progress?("回传照片")
        let (data, info) = try await downloadObject(handle: handle)
        let name = info?.filename ?? "TETHER_\(String(format: "%04d", handle)).JPG"

        // 机身「图像质量」设成 RAW / RAW+JPEG 时，TETHER 缓冲里下来的可能是 RAF。
        // 直出 / Live 图只能吃 JPEG，所以这里照样抽出内嵌的全尺寸预览；
        // 但原始字节也一并返回 —— 「纯净原片」要的是 RAF 原文件本身，不做转换。
        if (info?.isRaw ?? false) || RAWPreview.isRawName(name) || RAWPreview.isRAF(data) {
            let jpeg = RAWPreview.isJPEG(data) ? data : try RAWPreview.jpeg(from: data)
            let outName = RAWPreview.jpegName(from: name)
            DebugLog.shared.add("联机拍摄：RAW \(name) \(data.count)B → 内嵌 JPEG \(jpeg.count)B · 原件同时保留")
            return (jpeg, outName, handle, "RAW 内嵌 JPEG", data, RAWPreview.rafName(from: name))
        }

        return (data, name, handle, nil, nil, nil)
    }

    // MARK: - 快门

    /// 快门命令的结果。必须分三种，两种就会把「正在曝光」误判成「相机不认」。
    private enum ShutterFiring {
        /// 相机回了 OK。InitiateCapture 是阻塞命令，OK 时曝光已经结束。
        case fired(String)
        /// 相机明确拒绝（DeviceBusy / DevicePropNotSupported / 空响应），这次肯定没拍。
        case rejected(String)
        /// 超时：既没 OK 也没拒绝。命令大概率还在相机里执行 —— 长曝光就是这种。
        case noAnswer(String)
    }

    /// 等快门回应的上限。
    ///
    /// 官方 SDK 反汇编里 `Exec_ShootS2 → ShootingExec(35000) → InitiateCapture(sess,0,0,NULL,35000)`，
    /// 也就是富士自己认为一次拍摄可能要 35 秒才回话。以前这里写 12 秒，
    /// 镜头盖没开（暗处 AF 长时间找焦点 + 慢门）就必然超时，然后被当成失败重发三次 ——
    /// 实际上相机正在拍，重发只是白按快门。
    private static let shutterReplyTimeout: Double = 40
    /// 快门已回 OK 后等新对象的时间。
    ///
    /// 别被 OK 骗了：这台机身会**先**回 OK（实测 19ms），曝光和写卡才在后面。
    /// 22:02:33 那次盖着镜头盖，OK 用了 19ms，照片 21.5 秒后才出现在句柄表里 ——
    /// 以前窗口 10 秒，正好卡在中间，于是「拍到了」被报成「软快门未出图」。
    private static let afterShutterWindow: Double = 30
    /// 快门超时后等新对象的时间：要把「剩下的曝光 + 写卡」都算进去
    private static let longExposureWindow: Double = 90

    /// 按快门：标准 PTP `InitiateCapture(0x100E)`，storage 参数用 `0xFFFFFFFF`。
    ///
    /// 参数是整件事的关键。同一台 X-M5 的实测对照：
    /// ```
    /// InitiateCapture(0xFFFFFFFF, 0) → OK                    ← 0.5 秒后出图
    /// InitiateCapture(0,          0) → DevicePropNotSupported
    /// InitiateCapture()              → ParameterNotSupported
    /// ```
    /// 0xFFFFFFFF 在 ISO 15740 里表示「默认 / 任意存储」，让相机自己挑卡。
    /// 之前那些「相机拒绝软件快门」的结论，全都是参数写错造成的。
    ///
    /// 不做半按、也不写 0xD208：这台机身的 GetDeviceInfo 里没有 0x9026 / 0x9027，
    /// 发一个未声明的 opcode 会让 ICCameraDevice 通道退化成「只回空响应」，
    /// 之后连取景都救不回来，只能拔线。InitiateCapture 自己会完成对焦 + 曝光。
    ///
    /// 超时只重试「明确说忙」的情况。超时的是 `.noAnswer`，直接交回去等照片 ——
    /// 因为慢门/暗处对焦时，相机是**真的在拍**，重发就是第二张。
    private func fireShutter(progress: (@MainActor (String) -> Void)? = nil) async -> ShutterFiring {
        var notes: [String] = []

        for attempt in 1...3 {
            if Task.isCancelled {
                return .rejected(notes.joined(separator: " · ") + " · 已取消")
            }

            // 3 秒还没回音，就不再是「拒绝」，而是「相机在干活」。
            // 必须主动把这句话说出来，否则界面挂一行「释放快门」半分钟，看着就是卡死。
            let hint = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { return }
                progress?("相机工作中 · 对焦/曝光（暗处或慢门会更久）")
            }
            defer { hint.cancel() }

            let label: String
            let ok: Bool
            var timedOut = false
            do {
                let r = try await sendPTP(PTPTether.Opcode.initiateCapture,
                                          params: [PTPTether.storageAll, 0],
                                          timeout: Self.shutterReplyTimeout)
                label = r.response?.label ?? "无响应容器"
                ok = r.response?.isOK ?? false
            } catch {
                label = "超时"
                ok = false
                timedOut = true
            }
            notes.append("0x100E#\(attempt) → \(label)")
            let all = notes.joined(separator: " · ")

            if ok { return .fired(all) }
            // 超时不重发：相机很可能正在曝光，再发一条就是第二次快门
            if timedOut { return .noAnswer(all) }
            // 通道已经死了（空响应）就别再撞：重试不会变好，只会多卡几秒
            if label == "无响应容器" { return .rejected(all) }
            // 只对「忙」重试：DevicePropNotSupported 这类重发一百次也一样
            guard label.contains("Busy") || label.contains("忙") else { return .rejected(all) }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }

        return .rejected(notes.joined(separator: " · "))
    }

    /// 等照片写出来。
    ///
    /// 只轮询对象列表，**不再去取什么「拍摄预览」**：那一步靠 0x9022，而这台
    /// 机身没在 GetDeviceInfo 里声明 0x9022（探测日志里就是「支持 0x9022：否」）。
    /// 发未声明的 opcode 会把 ICCameraDevice 通道打成「只回空响应」的死状态，
    /// 比等不到照片严重得多。
    ///
    /// 实测成功那次：InitiateCapture OK 之后 0.53 秒出现新对象；正常窗口 10 秒很宽裕。
    /// 只有在「快门命令超时」（长曝光）时才用 90 秒那个窗口。
    private func waitForFreshObject(after before: [UInt32],
                                    how: String,
                                    window: Double = 10) async throws -> UInt32 {
        let started = Date()

        while Date().timeIntervalSince(started) < window {
            if Task.isCancelled { throw FujiError.cancelled }

            let now = await objectHandles()
            if let fresh = now.first(where: { !before.contains($0) }) {
                let cost = String(format: "%.2f", Date().timeIntervalSince(started))
                DebugLog.shared.add("联机拍摄：出现新对象 0x\(String(format: "%08X", fresh)) · 用时 \(cost)s")
                return fresh
            }

            try? await Task.sleep(nanoseconds: 120_000_000)
        }

        DebugLog.shared.add("联机拍摄：\(Int(window)) 秒内没有新对象（\(how)）")
        throw FujiError.tetherSoftShutterUnusable(String(localized: "\(how)，\(Int(window)) 秒内没有产生新照片"))
    }


    /// 读富士事件队列（0xD212）。
    ///
    /// 元素是 6 字节：`{code: u16, value: u32}`。空队列时有的固件只回 2 字节的 0，
    /// 所以长度不足 6 就当作「没有事件」，不当成一条 0x0000 事件。
    func readEvents() async -> [(code: UInt16, value: UInt32)] {
        guard let r = try? await sendPTP(PTPTether.Opcode.getDevicePropValue,
                                         params: [UInt32(PTPTether.FujiProp.currentState)],
                                         timeout: 2),
              r.response?.isOK ?? false,
              r.data.count >= 6 else { return [] }
        var out: [(code: UInt16, value: UInt32)] = []
        var offset = 0
        while offset + 6 <= r.data.count {
            out.append((r.data.leUInt16(offset), r.data.leUInt32(offset + 2)))
            offset += 6
        }
        return out
    }



    // MARK: - 联机录制

    struct RecordResult {
        let ok: Bool
        let mechanism: String
        let detail: String
    }

    /// 开始 / 停止录制。
    ///
    /// 以前只写了一次 S2 + 一次 InitiateCapture，等于「按住不放」，机身既不会开始
    /// 也不会结束录制 —— 视频功能从来没有真正发生过。现在两条路：
    ///
    ///   A. 富士私有 `0x9020 InitiateMovieCapture` / `0x9021 TerminateMovieCapture`
    ///      （libgphoto2 ptp.h 里的 PTP_OC_FUJI_*，手柄/云台控制录像走的就是这套）
    ///   B. 完整模拟一次按键：S1 → S2 → 松开。机身档位在「视频」时，这就是开始/停止。
    ///
    /// 前提：机身档位必须放在视频（MOVIE），否则 S2 拍的是照片 —— 这一点没法从
    /// PTP 侧强行改，只能在界面上提示，并在取回文件时按实际格式兜底。
    func tetherRecording(starting: Bool) async -> RecordResult {
        guard camera != nil else {
            return RecordResult(ok: false, mechanism: "-", detail: "没连相机")
        }

        if !pcModeReady {
            pcModeReady = await writeProp(PTPTether.FujiProp.pcMode, 1)
        }

        // 顺手记一下驱动模式。机身档位在照片上时，这一下拍出来的是照片 ——
        // 值本身各机型不同，但和「回来的文件是 JPG 还是 MOV」一起看就能定性。
        if let rec = await readProp(PTPTether.FujiProp.recMode, timeout: 3) {
            DebugLog.shared.add(String(format: "联机录制：RecMode(0xD019)=0x%04X", rec))
        }

        // 路线 A：富士私有录制指令
        let opcode = starting ? PTPTether.Opcode.fujiInitiateMovieCapture
                              : PTPTether.Opcode.fujiTerminateMovieCapture
        if tetherInfo?.supports(opcode) ?? false {
            let r = try? await sendPTP(opcode, params: [], timeout: 10)
            if r?.response?.isOK ?? false {
                isRecording = starting
                let text = "0x\(String(format: "%04X", opcode)) 已受理"
                DebugLog.shared.add("联机录制：\(text)")
                return RecordResult(ok: true, mechanism: "富士私有指令", detail: text)
            }
            DebugLog.shared.add("联机录制：0x\(String(format: "%04X", opcode)) → \(r?.response?.label ?? "无响应容器")，改用按键序列")
        } else {
            DebugLog.shared.add("联机录制：设备信息里没有 0x\(String(format: "%04X", opcode))，用按键序列")
        }

        // 路线 B（模拟按键序列）已实测无效，直接放弃。
        //
        // 21:19:59 / 21:21:06 两次实测：往 0xD208 写半按/全按全部回 OK，
        // 但机身一次都没动。现在知道原因了：0xD208 是 CameraState（机身操作态），
        // 不是快门按钮，写得进去也不代表按了快门。所以不再走这条路 ——
        // 再发一遍只会让相机白忙 0.3 秒，还可能把半按状态留在机身上。
        // 录制请用富士私有的 0x9020 / 0x9021（上面已优先尝试），不行就回界面引导。
        DebugLog.shared.add("联机录制：0xD208 按键序列无效（该属性不是快门），不再尝试")
        return RecordResult(ok: false,
                            mechanism: "机身录制键",
                            detail: "这台固件不接受远程录制指令，请在机身上按录制键")
    }

    // MARK: - 实时取景

    /// 取景画面每帧都会回调出来（JPEG 数据）
    var onLiveViewFrame: (@MainActor (Data) -> Void)?
    /// 取景自己停了（相机没画面、连续失败）时通知界面，否则按钮状态会和实际不一致
    var onLiveViewStateChange: (@MainActor (Bool, String?) -> Void)?
    /// 相机姿态（0/90/180/270，顺时针）。取景期间轮询 0xD109，
    /// 值变了才回调 —— 取景帧是裸 JPEG 不带方向，这是唯一能知道「竖拍了」的路子。
    var onCameraRotation: (@MainActor (Int) -> Void)?
    /// 取景尺寸。开流时写给相机，改它需要重开一次取景才生效。
    /// 默认中档：取景框只有 390pt 宽，640 像素已经够看，L 档纯粹是拿帧率换清晰度。
    var liveViewSize: LiveViewSize = .medium
    private(set) var isLiveViewOn = false
    private(set) var lastLiveViewFailure: String?
    private(set) var liveViewFrameCount = 0

    private var liveViewTask: Task<Void, Never>?
    /// 上一轮取景可能还在收尾（发 TerminateOpenCapture）。新一轮必须等它结束，
    /// 否则两条 0x101C / 0x1018 交叉，相机那边会一直停在「开放拍摄」状态。
    private var liveViewPreviousTask: Task<Void, Never>?
    /// 每一轮取景一个编号。老循环的收尾不能改新一轮的状态。
    private var liveViewToken = 0
    /// 当前这次取景会话用掉的 TransactionID。关取景时必须原样带回去。
    private var openCaptureTx: UInt32?

    /// 「相机那边的取景流还开着，只是我们本地不拉了」。
    ///
    /// 置位时：
    ///  · 循环收尾**不发** 0x1018 —— 实测它一旦成功会终结整个 PTP 会话；
    ///  · 下一轮循环**不发** 0x101C —— 相机的流本来就还开着，重复开流撞 0xA002。
    ///
    /// 拍摄走的就是这条路：AppState.shoot 调 pauseLiveView(keepCaptureSession: true)，
    /// 拍完 startLiveView 时接着用同一个会话，既不用重开流（不黑屏），
    /// 也不会把会话弄死。
    private var keepCaptureSessionOpen = false

    /// 相机姿态轮询的节流状态。开流前探一次 0xD109，读得到才轮询。
    private var lastRotationPoll = Date.distantPast
    private var rotationPollingEnabled = false
    private var lastCameraRotation: Int?
    /// 实际用来判断姿态的属性。目前只有 0xD109 一条 —— 0xD22F 已被标定否定。
    private var rotationPropCode: UInt16?
    /// 轮询连续失败次数，用来判断「取景期间到底读不读得到」
    private var rotationPollFails = 0

    /// 关闭取景会话。
    ///
    /// 这是实测出来最要命的一条：`TerminateOpenCapture` 只接受**一个**参数，
    /// 即 `InitiateOpenCapture` 用掉的那个 TransactionID（PTP 规范如此）。
    /// 老代码传的是 `[0, 0]` 两个参数，X-M5 直接回 `ParameterNotSupported`，
    /// 但相机**并不会因此退出取景态** —— 于是之后再开取景，属性写入和
    /// `0x101C` 全部回 `0xA002`（相机忙），预览就永久黑掉，只能拔线重来。
    /// 日志里 00:39:19 之后那一串 0xA002 就是这么来的。
    ///
    /// 参数按 `[tx]` → `[0]` → `[]` 依次试，谁先 OK 用谁，并把结果写进日志，
    /// 换机身时看日志就能知道这台该用哪种。
    ///
    /// ⚠️ 关不掉时 **绝不能把 openCaptureTx 清空**。那是唯一能关掉这个会话的钥匙：
    /// 21:21:18 那轮就是这么坏的 —— 刚拍完照相机在写 3 MB 文件，0x1018 一律回
    /// `0xA002`，旧代码三次都失败后把 tx 扔了，于是之后每次关会话都只能发 `[0]`，
    /// 相机永远回忙，取景从此黑到拔线。失败就留着 tx，并重试几轮等它闲下来。
    @discardableResult
    private func terminateOpenCapture(tx: UInt32?, attempts: Int = 3) async -> PTPTether.Response? {
        let key = tx ?? openCaptureTx
        /// 手里本来就攥着的那把钥匙才值得留。调用方偶尔会传一个「开失败」的事务号过来
        /// （那压根不是有效会话），把它留下来会让后面每一轮收尾都白忙。
        let wasHeld = (openCaptureTx != nil && key == openCaptureTx)

        var candidates: [[UInt32]] = []
        if let key { candidates.append([key]) }
        candidates.append([0])
        candidates.append([])

        for attempt in 1...max(1, attempts) {
            for params in candidates {
                guard let r = try? await sendPTP(PTPTether.Opcode.terminateOpenCapture,
                                                 params: params,
                                                 timeout: 5) else { continue }
                let label = r.response?.label ?? "无响应容器"
                DebugLog.shared.add("取景：TerminateOpenCapture 参数\(params.count)个\(params.isEmpty ? "" : " \(params.map { String(format: "0x%X", $0) }.joined(separator: ","))") → \(label)")
                if r.response?.isOK ?? false {
                    openCaptureTx = nil
                    return r.response
                }
            }
            if attempt < attempts {
                // 0xA002 = 相机正忙着写刚拍的那张，给它缓一缓再关
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }

        // 没关掉：钥匙留着，下一轮还得靠它
        if wasHeld, let key { openCaptureTx = key }
        return nil
    }

    /// 等相机把手上的活儿干完。
    ///
    /// 拍照 / 停止录制之后它会短暂处于「忙」态（0xA002），这时候去写取景属性
    /// 或者开 0x101C，画面是开不出来的。用 CurrentState 当闲忙信号：
    /// 读得到且为 0 就算闲。读不到当「还忙」，但总等待时间封顶，别卡死界面。
    func waitUntilIdle(timeout: Double = 4) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let v = await readProp(PTPTether.FujiProp.currentState, timeout: 1.2), v == 0 {
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// 开取景之前把旧会话收干净。相机忙的时候要反复等，一次失败就放弃会直接黑屏。
    /// 返回 false 表示现在开不了新会话 —— 这时候**绝对不能**发 0x101C，
    /// 相机照样回 OK，但永远不会给帧。
    private func prepareSessionForOpen() async -> Bool {
        for round in 1...3 {
            guard let tx = openCaptureTx else { return true }
            DebugLog.shared.add("取景：发现有没关掉的取景会话（tx 0x\(String(format: "%X", tx))），第 \(round) 次收尾")
            if await terminateOpenCapture(tx: tx, attempts: 2) != nil {
                return true
            }

            // 关不掉只有三种可能，得分开处理，否则会一直卡在黑屏上：
            //   a) 相机内存缓冲区里还压着没删的照片 —— **最常见**，也是本次的病根；
            //   b) 相机真的忙（正在写文件）→ 等它闲下来再关；
            //   c) 会话其实早就没了（相机拍完照自己退了流）。
            // (a) 按 SDK 手册 4.1.8：ReadImage 的语义是「取出并删除」，只有缓冲区空了
            //     StartLiveView 才不会回 BUSY；我们以前只取不删，缓冲区一满取景就死。
            if round == 1 {
                await drainPendingTetherObjects(includeBaseline: true)
                if await terminateOpenCapture(tx: tx, attempts: 2) != nil { return true }
            }

            // (c) 的判决书：0xD173 只有在「没有取景会话」时才写得进去（21:19:54 实测）
            if await writeProp(PTPTether.FujiProp.liveViewQuality, 1, timeout: 3) {
                DebugLog.shared.add("取景：0xD173 写得进去 → 旧会话其实已经不在了，清掉事务号继续")
                openCaptureTx = nil
                return true
            }

            await waitUntilIdle(timeout: 2.0)
        }

        // 最后一搏：把相机内存彻底清一遍再关
        await drainPendingTetherObjects(includeBaseline: true)
        if let tx = openCaptureTx, await terminateOpenCapture(tx: tx, attempts: 3) != nil {
            return true
        }
        return openCaptureTx == nil
    }

    /// 开流前探一次相机姿态（0xD109）。
    ///
    /// 为什么必须问相机：取景帧是裸 JPEG，富士不写 EXIF 方向，
    /// 画面内容永远是传感器方向（横的）。0xD109 是机身重力传感器给出的
    /// 「当前转角」，是唯一能自动判断竖拍的信息源。
    ///
    /// 值的语义没有公开文档，两种可能都存在：直接是角度（0/90/180/270），
    /// 或者是档位（0/1/2/3）。这里按「>3 当角度，否则 ×90」统一成角度，
    /// 原始值写日志 —— 万一映射不对，看日志就能立刻定位。
    ///
    /// 读不到就直接放弃本会话的自动旋转。以前是在取景循环里连试 4 次、
    /// 每次超时 1 秒，开取景的头 4 秒帧率被生生拖垮，结果一样是读不到。
    private func probeRotationOnce() async -> Bool {
        // 首选 0xD109 DetectImageRotation（语义有文档）
        if let r = try? await sendPTP(PTPTether.Opcode.getDevicePropValue,
                                      params: [UInt32(PTPTether.FujiProp.detectedRotation)],
                                      timeout: 0.8),
           r.response?.isOK ?? false, r.data.count >= 2 {
            let raw = Int(r.data.leUInt16(0))
            let deg = rotationDegrees(fromRaw: raw)
            rotationPropCode = PTPTether.FujiProp.detectedRotation
            lastCameraRotation = deg
            DebugLog.shared.add("取景：相机姿态 0xD109 = 0x\(String(format: "%04X", raw)) → \(deg)°")
            onCameraRotation?(deg)
            return true
        }

        // X-M5 固件 1.20 回 DevicePropNotSupported —— 这台机身的 0xD109 不存在。
        //
        // 曾经把 0xD22F 当候选（姿态诊断里它随横竖变化），但 4 步标定把它否了：
        // 同样的动作两轮读出「186/93/30/2」和「1/35/5/5」，取景期间更是每 1.2 秒
        // 在 0…621 之间乱跳 —— 这不是姿态，是取回来的无效数据。
        // 结论：X-M5 在 USB 上没有可读的机身姿态（官方 SDK 也没有这个 API）。
        // 所以不再轮询任何候选属性：白占 PTP 通道，还会刷满日志。
        DebugLog.shared.add("取景：0xD109 不可读（0xD22F 已证实为噪声）· 竖拍靠手动旋转")
        rotationPropCode = nil
        return false
    }

    /// 取景中的姿态轮询。只在开流前探测成功后才跑，读失败静默跳过。
    ///
    /// 为什么要计失败次数：取景时 PTP 通道被取帧占着，属性读有可能排队排到超时。
    /// 如果这台机身取景期间根本读不到，那自动旋转就只能退化成「开流那一刻的方向」，
    /// 得让日志明确说出来，而不是静默不生效。
    private func pollCameraRotation() async {
        guard let code = rotationPropCode else { return }
        guard let r = try? await sendPTP(PTPTether.Opcode.getDevicePropValue,
                                         params: [UInt32(code)],
                                         timeout: 0.6),
              r.response?.isOK ?? false, r.data.count >= 2 else {
            rotationPollFails += 1
            if rotationPollFails == 5 {
                DebugLog.shared.add("取景：姿态轮询连续 5 次读不到（取景中通道太挤）· 改为开流那一刻判断方向")
            }
            return
        }
        rotationPollFails = 0
        let raw = Int(r.data.leUInt16(0))

        let deg = rotationDegrees(fromRaw: raw)
        guard deg != lastCameraRotation else { return }
        lastCameraRotation = deg
        DebugLog.shared.add("取景：相机姿态变化 → \(deg)°")
        onCameraRotation?(deg)
    }

    private func rotationDegrees(fromRaw raw: Int) -> Int {
        raw > 3 ? (((raw % 360) + 360) % 360) : raw * 90
    }

    /// 读一次姿态候选属性 0xD22F 的原始值（实验用）。
    /// 标定结论是噪声（见 probeRotationOnce 注释），留着只为将来别的机身试。
    func readRotationCandidate() async -> Int? {
        guard let r = try? await sendPTP(PTPTether.Opcode.getDevicePropValue,
                                         params: [UInt32(PTPTether.FujiProp.rotationCandidate)],
                                         timeout: 1.0),
              r.response?.isOK ?? false, r.data.count >= 2 else { return nil }
        return Int(r.data.leUInt16(0))
    }

    /// 读一遍相机声明的全部属性（只读，不改任何设置）。
    ///
    /// 用途：「转动相机找姿态属性」的诊断。前后两次快照的差集，
    /// 就是随机身姿态变化的属性 —— 如果 0xD109 不可读，这是找出
    /// 这台固件到底用哪条属性上报姿态的唯一办法。
    /// 全量只读快照。280 条逐条读，每条 0.4s 超时 —— 不加整体限时的话，
    /// 一旦相机的 PTP 通道半卡（大多数属性都等满超时），这一趟要几分钟，
    /// 外面看起来就像 App 死了。所以：每 40 条落一次日志，超整体预算就提前收工。
    /// snapshotInProgress 期间 TETHER 看门狗让路，避免两边抢锁互相拖慢。
    private(set) var snapshotInProgress = false

    func snapshotProperties(timeout: Double = 0.4,
                            overallLimit: Double = 90) async -> [UInt16: UInt16] {
        guard let info = tetherInfo, !info.deviceProperties.isEmpty else { return [:] }
        snapshotInProgress = true
        defer { snapshotInProgress = false }
        var out: [UInt16: UInt16] = [:]
        let codes = info.deviceProperties
        let started = Date()
        for (i, code) in codes.enumerated() {
            if Date().timeIntervalSince(started) > overallLimit {
                DebugLog.shared.add("姿态诊断：整体限时 \(Int(overallLimit))s 已到，读到 \(out.count)/\(codes.count) 条提前收工")
                break
            }
            if i % 40 == 0 {
                DebugLog.shared.add("姿态诊断：进度 \(i)/\(codes.count) · 成功 \(out.count) 条 · 用时 \(Int(Date().timeIntervalSince(started)))s")
            }
            if let r = try? await sendPTP(PTPTether.Opcode.getDevicePropValue,
                                          params: [UInt32(code)],
                                          timeout: timeout),
               r.response?.isOK ?? false, r.data.count >= 2 {
                out[code] = r.data.leUInt16(0)
            }
        }
        DebugLog.shared.add("姿态诊断：快照完成 \(out.count)/\(codes.count) 条 · 总用时 \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        return out
    }

    /// 富士把实时取景画面挂成固定对象 0x80000001：
    ///   InitiateOpenCapture(0x101C) → 循环 { GetObject → DeleteObject } → TerminateOpenCapture(0x1018)
    /// 取完必须 Delete，否则下一帧不会出现。
    func startLiveView() {
        guard liveViewTask == nil else { return }
        liveViewToken &+= 1
        let token = liveViewToken
        // 每次开流重新问一次姿态：用户可能在这期间转过相机，
        // 也可能上次因为读不到而放弃了轮询。
        rotationPollingEnabled = false
        lastRotationPoll = .distantPast
        lastCameraRotation = nil
        rotationPropCode = nil
        rotationPollFails = 0
        isLiveViewOn = true
        lastLiveViewFailure = nil
        liveViewFrameCount = 0

        // 把「相机自称支持哪条取景通道」先写进日志，出问题时一眼能看出该走哪条
        if let info = tetherInfo {
            DebugLog.shared.add("""
            取景：设备声明 0x101C=\(info.supports(PTPTether.Opcode.initiateOpenCapture)) \
            0x9022=\(info.supports(PTPTether.Opcode.fujiGetCapturePreview)) \
            0xD174=\(info.hasProperty(PTPTether.FujiProp.liveViewSize))
            """)
        }

        let previous = liveViewPreviousTask
        liveViewPreviousTask = nil

        liveViewTask = Task { [weak self] in
            if let previous { _ = await previous.value }
            await self?.runLiveViewLoop(token: token)
        }
    }

    func stopLiveView() {
        guard let task = liveViewTask else { return }
        liveViewTask = nil
        liveViewPreviousTask = task
        isLiveViewOn = false
        task.cancel()
    }

    /// 拍之前让取景让位，并且等它真的退出。
    ///
    /// 取景每帧要发两条 PTP（GetObject + DeleteObject），快门如果和它挤在一起，
    /// 会被拖慢一两帧（~200 ms），而且取景循环还会顺手 DeleteObject 掉刚拍的对象。
    /// 所以拍摄前必须等取景彻底停下，拍完再起回来。
    ///
    /// - Parameter keepCaptureSession: 拍摄用 `true` —— **只停本地的拉帧循环，
    ///   不关相机那边的 OpenCapture**。
    ///
    ///   为什么必须这样：21:38:11 的日志证明 0x1018 一旦真的回 OK，相机紧接着
    ///   就对所有 PTP 命令回空响应（连 0x101C 重开取景都是），只能拔线重插。
    ///   从前它一直回 FujiBusy，等于「关不掉」，会话反而活着。
    ///   所以「关流」在 X-M5 上不是收尾动作，是把这个 PTP 会话终结掉。
    ///
    ///   保留会话还有个副作用是好的：画面不中断，不再有每张 1~2 秒的黑屏。
    func pauseLiveView(keepCaptureSession: Bool = false) async {
        if keepCaptureSession { keepCaptureSessionOpen = true }
        guard let task = liveViewTask else { return }
        liveViewTask = nil
        isLiveViewOn = false
        task.cancel()
        _ = await task.value
        liveViewPreviousTask = nil
    }

    /// 进后台前把取景流**主动关掉**。
    ///
    /// 这是「杀进程后连不上」最重要的一道保险：
    /// 取景是相机那边开着的 OpenCapture 会话，只有主机能关（0x1018）。
    /// App 被系统直接杀掉时我们连一行代码都跑不到，相机会一直停在取景态，
    /// 缓冲区里压着没删的帧 —— 下一次连接 0x101C 只会回 0xA002(BUSY)，
    /// 表现在用户那里就是「连上了但永远黑屏」或者「根本连不上」。
    ///
    /// 所以把「关流」提前到进后台这一刻做，并且等它真的关掉。
    /// - Parameter scene: 只影响日志文案。进后台和主动断开走的是同一套收尾，
    ///   但日志里必须能分开——以前两者都写「后台」，排查时会被误导成 App 被切走了。
    func suspendLiveViewForBackground(scene: String = "后台") async {
        guard isTetherMode else { return }
        // 进后台走的是真正的收尾：拍摄时那种「保留会话」的约定在这里必须作废，
        // 否则 openCaptureTx 会一直挂着，下次开取景会误判成「沿用旧会话」。
        keepCaptureSessionOpen = false
        await pauseLiveView()
        // 取消路径只试 1 发（见 runLiveViewLoop 收尾注释），相机忙的时候会漏。
        // 进后台 / 断开都是最后一班车，多给两次机会。
        if openCaptureTx != nil {
            _ = await terminateOpenCapture(tx: openCaptureTx, attempts: 2)
        }
        DebugLog.shared.add(openCaptureTx == nil
                            ? String(localized: "\(scene)：取景流已关，PTP 会话保留")
                            : String(localized: "\(scene)：取景流没关上（相机仍忙），下次连接会先收尾"))
    }

    private func runLiveViewLoop(token: Int) async {
        // 0. 这一轮要不要沿用上一轮留下的会话？
        //
        //    拍摄时走的是 pauseLiveView(keepCaptureSession: true)：本地拉帧停了，
        //    但相机那边的 OpenCapture 一直开着。这时若还照原流程走
        //    prepareSessionForOpen（它会为了「开新会话」先把旧会话关掉），
        //    等于刚拍完就把会话终结了 —— 正是 21:38 那次「拍一下就彻底失联」。
        //
        //    所以这一轮：不发 0x101C、不关旧会话，直接接着拉帧。
        let resumingHeldSession = keepCaptureSessionOpen && openCaptureTx != nil
        keepCaptureSessionOpen = false

        var openLabel = "—"
        var openOK = false

        if resumingHeldSession {
            openLabel = "沿用拍摄前的会话"
            openOK = true
            // 姿态属性在这台机身上本来就读不到，重开流时不必再花 1 秒去试
            rotationPollingEnabled = false
            DebugLog.shared.add("取景：沿用拍摄前的 OpenCapture 会话 · 不重开 0x101C")
        } else {
        // 0. 上一次会话可能没关干净（例如拍完照那一刻被取消，收尾没跑到）。
        //    相机卡在取景态时，写属性和 0x101C 全都会回 0xA002，预览就永久黑掉。
        //    这里必须重试到真的关掉为止；关不掉就别开新的。
        if !(await prepareSessionForOpen()) {
            DebugLog.shared.add("取景：旧会话一直关不掉（相机仍忙），本轮不开新的")
            liveViewFrameCount = 0
            finishLiveView(token: token,
                           failure: "相机还在忙（多半在写刚拍的文件），稍等两秒再点一次取景。")
            return
        }

        // 1. 刚拍完照相机可能还在写卡，这时候开流同样会「OK 但没画面」，先等它闲。
        await waitUntilIdle(timeout: 2.5)

        // 1.5 相机姿态：开流前先试一次。读得到才在循环里轮询，
        //     读不到就彻底不碰 —— 以前是循环里连试 4 次、每次超时 1 秒，
        //     等于开取景头 4 秒帧率被拖垮，而结果还是一样读不到。
        rotationPollingEnabled = await probeRotationOnce()

        // 2. 取景参数与 PC 态。写不进去不阻断，只是画面可能小一点。
        if !pcModeReady {
            pcModeReady = await writeProp(PTPTether.FujiProp.pcMode, 1)
        }
        let qualityOK = await writeProp(PTPTether.FujiProp.liveViewQuality, 1, timeout: 3)
        let sizeOK = await writeProp(PTPTether.FujiProp.liveViewSize,
                                     UInt16(liveViewSize.rawValue), timeout: 3)
        DebugLog.shared.add("取景：质量\(qualityOK ? "FINE" : "未写入") · 尺寸 \(liveViewSize.logText)\(sizeOK ? "" : "（未写入，相机保持原值）")")

        // 2. InitiateOpenCapture(0x101C)。老代码写的 0x100C 是 SendObjectInfo，
        //    相机收到的是「我要上传一个对象」，根本不会开取景流。
        //    事务号必须留着 —— 关的时候要原样还给它。
        var open = try? await sendPTPTracking(PTPTether.Opcode.initiateOpenCapture,
                                              params: [0, 0], timeout: 8)
        openLabel = open?.response?.label ?? "无响应容器"
        openOK = open?.response?.isOK ?? false
        if let tx = open?.tx, openOK { openCaptureTx = tx }
        DebugLog.shared.add("取景：InitiateOpenCapture(0x101C) → \(openLabel)")

        // 开了失败（典型是 0xA002：缓冲区非空 / 上一轮没退干净）→ 清缓冲 + 硬关，再重开一次。
        // 只重试一次，避免死循环。
        if !openOK {
            DebugLog.shared.add("取景：0x101C 未被接受，先清缓冲、硬关一次再重开")
            await drainPendingTetherObjects(includeBaseline: true)
            await terminateOpenCapture(tx: open?.tx)
            try? await Task.sleep(nanoseconds: 250_000_000)

            open = try? await sendPTPTracking(PTPTether.Opcode.initiateOpenCapture,
                                              params: [0, 0], timeout: 8)
            openLabel = open?.response?.label ?? "无响应容器"
            openOK = open?.response?.isOK ?? false
            if let tx = open?.tx, openOK { openCaptureTx = tx }
            DebugLog.shared.add("取景：重开 0x101C → \(openLabel)")
        }

        if !openOK {
            // 拒了也继续试：有的固件回参不对但流照样开，有的根本不支持 0x101C
            DebugLog.shared.add("取景：0x101C 未被接受，先按标准通道取，取不到再切 0x9022")
        }
        }

        var diag = "0x101C→\(openLabel)"
        var viaPreviewOpcode = false
        var frames = 0
        var misses = 0
        var firstFrameLogged = false
        /// 「一帧都没有」时只做一次自救，避免无限重开
        var recovered = false

        while !Task.isCancelled {
            let started = Date()

            if let jpeg = await fetchLiveViewFrame(viaPreviewOpcode: viaPreviewOpcode) {
                if !firstFrameLogged {
                    DebugLog.shared.add("取景：第一帧 \(jpeg.count)B · 通道 \(viaPreviewOpcode ? "0x9022" : "0x80000001") · 尺寸 \(liveViewSize.logText)")
                    firstFrameLogged = true
                }
                liveViewFrameCount = frames + 1
                onLiveViewFrame?(jpeg)
                frames += 1
                misses = 0

                // 顺手问一句相机姿态。读一条属性约 10–20ms，1.2 秒一次，
                // 折算下来占不到 2% 的帧时间；换来的是竖拍时画面自己转正，
                // 不用每次手动点旋转。
                if rotationPollingEnabled, Date().timeIntervalSince(lastRotationPoll) > 1.2 {
                    lastRotationPoll = Date()
                    await pollCameraRotation()
                }

                // 官方 LiveView 示例（SDK13410 · SAMPLES/Windows/LiveView）的循环里
                // 没有任何等待：取到一帧就立刻取下一帧，帧率完全交给相机。
                // 以前这里按 100ms 补足，等于把「相机能给多少」改成了「我们愿意要多少」，
                // 相机 40ms 就绪也要干等到 100ms，白白丢掉一半以上的帧。
                // 只留一个 60fps 的安全阀，防止个别固件回得极快时把 CPU 空转满。
                let elapsed = Date().timeIntervalSince(started)
                if elapsed < 0.016 {
                    try? await Task.sleep(nanoseconds: UInt64((0.016 - elapsed) * 1_000_000_000))
                }
                continue
            }

            // 拍摄期间相机会自己停掉取景输出（快门曝光那一下），所以取不到帧
            // 是正常的。这时候若照常累加 misses，几秒后就会把一个正在正常拍摄的
            // 取景判死（「连续 40 次拿不到画面，停止」），拍完反而黑屏。
            if !isCapturing {
                misses += 1
            }
            // 一帧都取不到。分两种原因处理，别一律去试 0x9022：
            //   a) 设备声明支持 0x9022 → 那是另一条取帧通道，值得一试；
            //   b) 设备压根不支持 0x9022（X-M5 就是）→ 问题是相机还卡在上一轮
            //      取景态（写属性回 0xA002），硬关一次重开才有用。
            if frames == 0 && misses == 15 && !recovered && token == liveViewToken {
                recovered = true
                misses = 0
                let supportsPreview = tetherInfo?.supports(PTPTether.Opcode.fujiGetCapturePreview) ?? false
                if supportsPreview {
                    viaPreviewOpcode = true
                    diag += " · 0x80000001 无画面，切 0x9022"
                    DebugLog.shared.add("取景：标准通道没画面，切到 GetCapturePreview(0x9022)")
                } else {
                    // 0x101C 回 OK 但一帧不出 = 相机内存缓冲区里还压着没删的照片
                    // （SDK：StartLiveView 在缓冲区非空时回 BUSY）。
                    // 必须先把旧会话关掉、缓冲清空，再重开；否则重开也是白开。
                    DebugLog.shared.add("取景：0x101C 回了 OK 但取不到帧，收尾后重开一次")
                    if openCaptureTx == nil {
                        // 连会话号都没拿到，说明 0x101C 直接被拒了 —— 先清缓冲
                        let n = await drainPendingTetherObjects(includeBaseline: true)
                        if n > 0 { DebugLog.shared.add("取景：清掉 \(n) 个残留对象后再试") }
                    }
                    if await prepareSessionForOpen() {
                        let reopen = try? await sendPTPTracking(PTPTether.Opcode.initiateOpenCapture,
                                                               params: [0, 0], timeout: 8)
                        let relabel = reopen?.response?.label ?? "无响应容器"
                        if let tx = reopen?.tx, reopen?.response?.isOK ?? false { openCaptureTx = tx }
                        diag += String(localized: " · 重开 0x101C→\(relabel)")
                        DebugLog.shared.add("取景：重开 0x101C → \(relabel)")
                    } else {
                        diag += " · 旧会话关不掉（相机忙）"
                        DebugLog.shared.add("取景：旧会话关不掉，不再重开（否则只会一直黑屏）")
                        break
                    }
                }
                continue
            }
            // 自救之后还是一条帧都没有 → 判定这台机身当前状态就是不给画面，别死循环
            if frames == 0 && misses >= 30 {
                DebugLog.shared.add("取景：自救后仍然一帧都没有，停止")
                break
            }
            if !viaPreviewOpcode && frames > 0 && misses >= 40 {
                DebugLog.shared.add("取景：连续 40 次拿不到画面，停止（已收 \(frames) 帧）")
                break
            }
            if viaPreviewOpcode && misses >= 25 {
                DebugLog.shared.add("取景：0x9022 也没画面，停止（已收 \(frames) 帧）")
                break
            }

            try? await Task.sleep(nanoseconds: 80_000_000)
        }

        // 收尾。只有自己还是「当前这一轮」才发关闭 —— 否则会把新一轮的取景关掉。
        // 参数必须带本轮的事务号，见 terminateOpenCapture() 的注释。
        //
        // 任务被取消（pauseLiveView）时 Task.sleep 全部瞬间返回，重试间隔失效，
        // 3 轮 × 3 种参数 = 9 发命令在 100ms 内打完，而这时相机 100% 正忙于写
        // 刚拍的那张 —— 全部 0xA002，纯属浪费。取消的场景只试 1 轮，把钥匙
        // 留给下一次 startLiveView 的 prepareSessionForOpen（那里不受取消影响，
        // 实测相机一闲下来一发就 OK）。
        if keepCaptureSessionOpen {
            // 拍摄期间的暂停：相机那边的流留着，只把我们这边的拉帧停掉。
            // 这里发 0x1018 会把整个 PTP 会话终结掉（见 pauseLiveView 的注释）。
            DebugLog.shared.add("取景：本地暂停，保留相机侧 OpenCapture（不调 0x1018）")
        } else if (openOK || frames > 0) && token == liveViewToken {
            await terminateOpenCapture(tx: openCaptureTx,
                                       attempts: Task.isCancelled ? 1 : 3)
        }
        DebugLog.shared.add("取景：结束，共 \(frames) 帧")

        var failure: String?
        if frames == 0 {
            failure = String(localized: "没取到画面：\(diag)。请确认机身档位不在回放、且没有被别的软件占用。")
        }
        finishLiveView(token: token, failure: failure)
    }

    /// 取一帧。标准通道走对象 0x80000001（取完必须删），
    /// 备用通道走富士私有 0x9022 GetCapturePreview（参数 0 与不带参数各试一次）。
    private func fetchLiveViewFrame(viaPreviewOpcode: Bool) async -> Data? {
        // 拍摄期间相机忙于曝光和写卡，取景命令会排在后面。
        // 这时把超时压短，让 PTP 锁尽快释放给快门用 —— 否则一次 GetObject
        // 卡满 3 秒，快门命令就得在它后面干等 3 秒。
        let timeout: Double = isCapturing ? 0.8 : 3

        if viaPreviewOpcode {
            if let r = try? await sendPTP(PTPTether.Opcode.fujiGetCapturePreview,
                                          params: [0], timeout: timeout),
               let jpeg = PTPTether.trimToJPEG(r.data) {
                return jpeg
            }
            if let r = try? await sendPTP(PTPTether.Opcode.fujiGetCapturePreview,
                                          params: [], timeout: timeout),
               let jpeg = PTPTether.trimToJPEG(r.data) {
                return jpeg
            }
            return nil
        }

        guard let r = try? await sendPTP(PTPTether.Opcode.getObject,
                                         params: [PTPTether.liveViewObjectHandle],
                                         timeout: timeout),
              r.response?.isOK ?? false,
              let jpeg = PTPTether.trimToJPEG(r.data) else { return nil }

        // 取完必须删，否则相机不会挂下一帧
        _ = try? await sendPTP(PTPTether.Opcode.deleteObject,
                               params: [PTPTether.liveViewObjectHandle, 0],
                               timeout: timeout)
        return jpeg
    }

    private func finishLiveView(token: Int, failure: String?) {
        // 老循环的收尾：什么都不改，免得把新一轮的状态清掉
        guard token == liveViewToken else { return }
        isLiveViewOn = false
        liveViewTask = nil
        lastLiveViewFailure = failure
        onLiveViewStateChange?(false, failure)
    }

    // MARK: - TETHER 新对象看门狗

    /// 机身上按快门之后，相机同样不发标准的 ObjectAdded（0x4002），
    /// 富士用的是厂商事件 0xC004，而且 USB 上还经常压根不送。
    /// 所以只能自己比对句柄列表。
    var onTetherObject: (@MainActor (UInt32) -> Void)?
    private var tetherWatchTask: Task<Void, Never>?
    /// 已经知道的对象句柄。联机拍摄成功后会把那张的句柄塞进来，
    /// 免得看门狗把它当成「机身上又拍了一张」再取一遍。
    private var tetherKnown: Set<UInt32> = []

    /// 这一场里「还没从相机里删掉」的句柄。
    ///
    /// SDK 手册 1.5 / 4.1.8 写得很清楚：联机拍摄的照片全部落在**机身易失内存**里
    /// （不是 SD 卡），`XSDK_ReadImage` 的语义是「从缓冲区顶部取出**并删除**」，
    /// 而 `StartLiveView` **在 ReadImage 缓冲区非空时一律返回 BUSY**。
    ///
    /// 我们以前只 GetObject 不 DeleteObject，于是每拍一张缓冲区就多一张，
    /// 拍完第一张之后取景再也起不来 —— 日志里那一串
    /// `0x1018 → 0xA002` / `写 0xD173 → 0xA002` / `0x101C → OK 但 0 帧`
    /// 全是这一个原因。
    private var pendingTether: Set<UInt32> = []

    /// 连上相机时就已在的句柄。联机模式下 SD 卡是不暴露的，所以这些多半是
    /// **上一场没清掉的缓冲区残留** —— 只有取景卡死时才敢动它们。
    private var tetherBaseline: Set<UInt32> = []

    /// 把相机内存里的这张删掉，缓冲区才会空出来给下一张和取景用。
    /// 调用时机：已经成功存进相册**之后**。别提前删 —— 传失败就真的丢了。
    @discardableResult
    func deleteTetherObject(handle: UInt32) async -> Bool {
        guard handle != PTPTether.liveViewObjectHandle else { return false }
        let r = try? await sendPTP(PTPTether.Opcode.deleteObject,
                                   params: [handle, 0],
                                   timeout: 8)
        let ok = r?.response?.isOK ?? false
        if ok {
            pendingTether.remove(handle)
            tetherBaseline.remove(handle)
            tetherKnown.remove(handle)
            DebugLog.shared.add("联机：已从机身删除 0x\(String(format: "%08X", handle))")
        } else {
            DebugLog.shared.add("联机：删除 0x\(String(format: "%08X", handle)) → \(r?.response?.label ?? "无响应容器")")
        }
        return ok
    }

    /// 把这一场拍出来、但还留在机身内存里的对象全删掉。
    ///
    /// 只在「取景开不起来」时兜底用：缓冲区不清空，取景就永远是 0x101C 回 OK 却不出帧。
    /// 删之前先数一遍并写日志，出问题能看出丢的是什么。
    @discardableResult
    func drainPendingTetherObjects(includeBaseline: Bool = false) async -> Int {
        var targets = pendingTether
        if includeBaseline { targets.formUnion(tetherBaseline) }
        targets.remove(PTPTether.liveViewObjectHandle)
        guard !targets.isEmpty else { return 0 }
        DebugLog.shared.add("联机：缓冲区还压着 \(targets.count) 个对象，先清掉才能开取景")
        var removed = 0
        for handle in targets.sorted() {
            if await deleteTetherObject(handle: handle) { removed += 1 }
        }
        DebugLog.shared.add("联机：清缓冲完成，删掉 \(removed)/\(targets.count)")
        return removed
    }

    func startTetherWatch() {
        guard tetherWatchTask == nil, isTetherMode else { return }
        tetherWatchTask = Task { [weak self] in
            guard let self else { return }
            self.tetherKnown = Set(await self.objectHandles())
            self.tetherBaseline = self.tetherKnown
            DebugLog.shared.add("TETHER 看门狗启动 · 基线 \(self.tetherKnown.count) 个对象")
            self.startKeepAlive()
            while !Task.isCancelled {
                // 250 ms 一轮。机身快门按下去到出现新对象实测只要 0.3 秒左右
                // （probe14：5.57s State 0→1 同时句柄 +1），轮询再慢就白等了。
                // 一条 GetObjectHandles 很轻，4 次/秒不会影响取景。
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled else { break }

                // 拍摄 / 录制进行中不扫：这两个流程自己会把文件取走，
                // 而且录制中的 MOV 还没写完，提前取只会拿到半截文件。
                // 属性快照（姿态诊断）期间也让路：280 条逐条读本来就跟
                // 250ms 一轮的看门狗抢同一把锁，两边都慢。
                if self.isCapturing || self.isRecording || self.snapshotInProgress { continue }

                let now = await self.objectHandles()
                for handle in now where !self.tetherKnown.contains(handle) {
                    self.tetherKnown.insert(handle)
                    // 基线之后出现的就是这一场拍的，记进「待删」，取景卡住时靠它清缓冲
                    self.pendingTether.insert(handle)
                    DebugLog.shared.add("TETHER 新对象 0x\(String(format: "%08X", handle))")
                    self.onTetherObject?(handle)
                }
            }
        }
    }

    func stopTetherWatch() {
        tetherWatchTask?.cancel()
        tetherWatchTask = nil
        tetherKnown = []
        pendingTether = []
        tetherBaseline = []
        stopKeepAlive()
    }

    // MARK: - 相机休眠检测

    /// 相机有自己的一套「自动关机」，**而且它不看 USB 上有没有命令** ——
    /// 看门狗每 700ms 发一次 GetObjectHandles 也拦不住它睡。
    /// 实测：放一会儿没碰机身，再连就一个设备都扫不到了。
    ///
    /// 所以这里做两件事：
    ///   1. 定期读一次 CurrentState，能当轻量心跳（部分固件认）
    ///   2. 连续读不到就判定失联，把「相机睡了」直接告诉用户
    ///      —— 否则界面一直显示「已连接」，用户只会以为 App 坏了
    var onCameraUnresponsive: (@MainActor (String) -> Void)?
    private var keepAliveTask: Task<Void, Never>?
    /// 失联只报一次，别每 20 秒弹一遍
    private var reportedUnresponsive = false

    func startKeepAlive() {
        guard keepAliveTask == nil, isTetherMode else { return }
        keepAliveTask = Task { [weak self] in
            var fails = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, !Task.isCancelled else { break }
                // 拍摄/录制时 PTP 通道正忙，读属性会排队，跳过
                if self.isCapturing || self.isRecording { continue }

                if await self.readProp(PTPTether.FujiProp.currentState, timeout: 4) != nil {
                    fails = 0
                    if self.reportedUnresponsive {
                        self.reportedUnresponsive = false
                        DebugLog.shared.add("保活：相机恢复响应")
                    }
                } else {
                    fails += 1
                    DebugLog.shared.add("保活：第 \(fails) 次读不到相机状态")
                    if fails >= 2 && !self.reportedUnresponsive {
                        self.reportedUnresponsive = true
                        self.onCameraUnresponsive?(
                            "相机没有响应，多半是自动关机了。按一下机身快门或电源键唤醒，再点「重连」。"
                        )
                    }
                }
            }
        }
    }

    func stopKeepAlive() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
        reportedUnresponsive = false
    }

    // MARK: - 超时包装

    /// 只让「先到的那一路」生效，后到的结果丢弃，避免 continuation 被 resume 两次。
    private final class ResumeGate<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?

        init(_ continuation: CheckedContinuation<T, Error>) {
            self.continuation = continuation
        }

        func resume(_ result: Result<T, Error>) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()

            guard let pending = pending else { return }
            switch result {
            case .success(let value): pending.resume(returning: value)
            case .failure(let error): pending.resume(throwing: error)
            }
        }
    }

    /// 相机偶尔会把某次请求吞掉，不设上限的话界面会一直转圈。
    private func withTimeout<T>(_ seconds: Double, _ operation: @escaping () async throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            let gate = ResumeGate(cont)

            // 显式回主线程执行：ICCameraFile 的读取请求要在主线程发出
            Task { @MainActor in
                do {
                    gate.resume(.success(try await operation()))
                } catch {
                    gate.resume(.failure(error))
                }
            }

            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                gate.resume(.failure(FujiError.usbTimeout))
            }
        }
    }
}

// MARK: - ICDeviceBrowserDelegate

extension USBCameraSource: ICDeviceBrowserDelegate {

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        let name = device.name ?? "未知"
        Task { @MainActor in
            DebugLog.shared.add("USB 设备出现：\(name)" + (moreComing ? "（还有更多）" : ""))
        }
    }

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        let name = device.name ?? "未知"
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            DebugLog.shared.add("USB 设备移除：\(name)")

            if let cam = device as? ICCameraDevice, cam === self.camera {
                self.camera = nil
                self.catalogReady = false
                self.assets = []
                // 不停浏览器：相机拔插/会话被系统重置后会重新枚举，
                // 浏览器活着才能第一时间收到 didAdd，上层据此自动重连。
                self.setState(.failed("相机已断开"))
            }
        }
    }
}

// MARK: - ICCameraDeviceDelegate（含继承来的 ICDeviceDelegate）
//
// ⚠️ 这两个协议里的 @required 方法必须全部实现，哪怕只写空实现。
//    少一个，Swift 直接报「does not conform to protocol」。

extension USBCameraSource: ICCameraDeviceDelegate {

    nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        let message = error?.localizedDescription
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            if let message = message {
                self.openSessionError = message
                DebugLog.shared.add("USB 会话打开失败：\(message)")
            } else {
                DebugLog.shared.add("USB 会话已打开")
            }
        }
    }

    nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        let message = error?.localizedDescription
        Task { @MainActor in
            if let message = message {
                DebugLog.shared.add("USB 会话关闭异常：\(message)")
            }
        }
    }

    nonisolated func didRemove(_ device: ICDevice) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            DebugLog.shared.add("USB 设备已移除")
            if let cam = device as? ICCameraDevice, cam === self.camera {
                // 必须把所有后台循环一起停掉。以前只清了 camera 和 assets，
                // 保活/看门狗还在空转 —— 日志里拔线之后「读不到相机状态」
                // 一直打到 40 分钟后，既费电又干扰排查。
                self.stopTetherWatch()      // 含保活
                self.stopWatching()         // 卡读卡器轮询
                self.stopLiveView()
                self.isTetherMode = false
                self.tetherInfo = nil
                self.pcModeReady = false
                self.isCapturing = false
                self.camera = nil
                self.catalogReady = false
                self.assets = []
                // 浏览器留着，理由同上：它是唯一能告诉我们「相机回来了」的眼睛。
                self.setState(.failed("相机已断开"))
            }
        }
    }

    nonisolated func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.catalogReady = true
            DebugLog.shared.add("USB 目录枚举完成")
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        Task { @MainActor [weak self] in
            guard let self = self, camera === self.camera else { return }

            let newFiles = items.compactMap { $0 as? ICCameraFile }
            guard !newFiles.isEmpty else { return }
            DebugLog.shared.add("USB 新增 \(newFiles.count) 个文件")

            // 首次枚举阶段的 didAdd 是「把卡里已有的照片报一遍」，不能当成新拍的
            let enumerated = self.catalogReady
            let before = Set(self.assets.map { $0.id })
            let rebuilt = self.rebuildAssets(limit: 200)
            self.onCatalogReady?()

            guard enumerated else {
                DebugLog.shared.add("USB 枚举阶段，跳过自动出图")
                return
            }

            // 只把「之前没有、现在有」的最新一张交给上层自动出图，且同一张不重复
            if let fresh = rebuilt.first(where: { !before.contains($0.id) }),
               fresh.id != self.lastAutoImportedID {
                self.lastAutoImportedID = fresh.id
                DebugLog.shared.add("USB 自动出图：\(fresh.name)")
                self.onNewAsset?(fresh)
            }
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        Task { @MainActor [weak self] in
            guard let self = self, camera === self.camera else { return }
            self.rebuildAssets(limit: 200)
            self.onCatalogReady?()
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {
        Task { @MainActor [weak self] in
            guard let self = self, camera === self.camera else { return }
            self.rebuildAssets(limit: 200)
            self.onCatalogReady?()
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice,
                                  didReceiveMetadata metadata: [AnyHashable: Any]?,
                                  for item: ICCameraItem,
                                  error: Error?) {
        // 列表阶段不依赖元数据，留空即可
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice,
                                  didReceiveThumbnail thumbnail: CGImage?,
                                  for item: ICCameraItem,
                                  error: Error?) {
        // 缩略图我们用 completion 版本单独请求，这里留空即可
    }

    nonisolated func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {
        Task { @MainActor in
            DebugLog.shared.add("USB 相机能力发生变化")
        }
    }

    nonisolated func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        Task { @MainActor in
            DebugLog.shared.add("USB 相机进入访问限制状态")
        }
    }

    nonisolated func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        Task { @MainActor in
            DebugLog.shared.add("USB 相机解除访问限制")
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {
        guard eventData.count >= 2 else { return }
        let code = eventData.leUInt16(0)
        Task { @MainActor in
            DebugLog.shared.add("USB PTP 事件 0x" + String(format: "%04X", code))
        }
    }
}
