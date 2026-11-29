//
//  FujiError.swift
//  FujiLive
//

import Foundation

enum FujiError: LocalizedError {
    case notConnected
    case connectTimeout
    case handshakeStep(String, String)      // 步骤名, 细节
    case registrationRejected
    /// 无线连接没起来。把目标地址、端口和卡在哪一步都带出来 ——
    /// 富士 SDK 手册 p30–33 里，机身模式选错是头号原因。
    case wifiConnectFailed(host: String, port: UInt16, detail: String)
    case frameTooLarge(Int)
    case malformedFrame(String)
    case cameraBusy
    case imageDecodeFailed
    case photoLibraryDenied
    case writeFailed(String)
    case cancelled

    // MARK: - USB-C 通道

    case usbNotFound
    case usbPermissionDenied
    case usbSessionFailed(String)
    case usbEmptyCatalog
    case usbTimeout
    case usbNoThumbnail
    case usbReadIncomplete(Int, Int)

    // MARK: - 视频转 Live 图

    case videoUnsupported(String)
    case videoExportFailed(String)

    // MARK: - 联机拍摄（TETHER）

    case tetherShutterRejected(String)
    case tetherNoNewObject(String)
    case tetherFocusFailed(String)
    /// 软快门命令被相机收下了，但相机不执行曝光。
    /// 与 tetherShutterRejected 的区别很关键：这里不是「写不进去」，
    /// 而是「写进去了也不拍」—— 处理方式完全不同（引导用户按机身快门）。
    case tetherSoftShutterUnusable(String)
    /// 快门命令发出去了，但相机在规定时间内既不回 OK 也不回拒绝 —— 超时。
    /// 和 tetherShutterRejected 是两码事：那是相机说「我不拍」，这是「还在拍，没空理你」。
    /// 镜头盖没开、暗处对焦、慢门都会走到这里；官方 SDK 给的超时就是 35 秒。
    case tetherShutterNoAnswer(String)
    /// 句柄列出来了，但轮到取它时相机说 `InvalidObjectHandle` / 0 字节。
    /// 不是故障：富士联机缓冲会在取走/重排时改编号，同一批里常常多出几个
    /// 已经消失的句柄。看到它只该记一行日志，绝不能弹窗。
    case tetherObjectGone(UInt32)
    /// CARD READER 模式下按电脑快门：相机根本不提供 PTP 通道，或者收了不回。
    /// 以前这里是「静默无反应」—— 调用完 `requestTakePicture` 就返回，界面上什么都不发生，
    /// 用户只能看到按钮闪一下就没了，像是 App 坏了。现在必须说明白。
    case usbShutterUnavailable(String)

    // MARK: - 文件 / SD 卡导入

    case fileImportFailed(String)
    case fileNothingUsable
    case rawUnsupported(Int)
    case rawNoPreview(String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return String(localized: "还没连上相机。USB-C 请检查数据线；Wi-Fi 请先让手机与相机处于同一网络，再到设置页扫描或填写相机 IP。")
        case .connectTimeout:
            return String(localized: "连接超时（无线遥控默认端口 55740）。请确认手机与相机在同一 Wi-Fi、机身处于无线通信模式；机身指示灯橙色闪烁表示它正在等软件连接。")
        case .handshakeStep(let step, let detail):
            return String(localized: "握手失败于「\(step)」：\(detail)")
        case .registrationRejected:
            return String(localized: "相机拒绝注册。请查看机身屏幕，如果有提示请按 OK 允许连接；也可能需要在机身菜单里清除已注册设备后重试。")
        case .wifiConnectFailed(let host, let port, let detail):
            return """
            连不上 \(host):\(port)。

            \(detail)

            富士 SDK 手册（p30–33）里有两种无线模式，别选错：

            · 本 App 现在走「相机热点遥控」（端口 55740）：
              手机加入相机热点 → 机身进入无线通信／遥控 →
              首次连接机身屏幕按 OK。地址一般 192.168.0.1。
            · SDK 电脑端走「无线联机拍摄固定」（另一套 PTP/IP）：
              相机与电脑接同一 AP → PC 连接模式选无线联机拍摄固定 →
              在机身「连接设置 → 信息」里查相机实际 IP。

            如果机身停在后者，本 App 的握手会失败：请切回无线通信／遥控模式，
            或改用 USB-C。联机拍摄模式下机身指示灯：红灯闪找 AP、
            橙灯闪等软件连接、绿灯闪可以联机。
            """
        case .frameTooLarge(let size):
            return String(localized: "收到异常报文长度 \(size) 字节，协议可能不匹配。")
        case .malformedFrame(let detail):
            return String(localized: "报文解析失败：\(detail)")
        case .cameraBusy:
            return String(localized: "相机忙，请稍后重试。")
        case .imageDecodeFailed:
            return String(localized: "图片解码失败。可处理 JPEG / HEIF；直出类预设会把 RAF 换成内嵌全尺寸 JPEG，「纯净原片」则保持 .RAF 原件（iOS 18 只认未压缩 RAW，压缩 RAW 本体解不开）。如果仍失败，请在机身「图像质量」里改成 FINE 或 RAW+JPEG 再试。")
        case .photoLibraryDenied:
            return String(localized: "没有相册写入权限。请到「设置 → FujiLive → 照片」里允许添加照片。")
        case .writeFailed(let detail):
            return String(localized: "写入失败：\(detail)")
        case .cancelled:
            return String(localized: "操作已取消。")

        case .usbNotFound:
            return "没发现 USB 相机。请确认 ① 用数据线而不是充电线；② 相机已开机；③ 相机菜单 → 连接设置 → USB 模式已选「USB CARD READER」或「USB TETHER SHOOTING AUTO」。\n\n如果刚插着线切过模式，先拔掉再插一次——相机切模式时会重新枚举 USB 设备。"
        case .usbPermissionDenied:
            return String(localized: "没有获得访问外部相机的权限。请到「设置 → FujiLive → 相机」里打开开关，然后重新连接。")
        case .usbSessionFailed(let detail):
            return String(localized: "打开相机会话失败：\(detail)")
        case .usbEmptyCatalog:
            return String(localized: "连上了相机，但一张照片都没读到。常见原因：存储卡是空的、相机刚切到 USB 模式还在初始化，或者首次连接的系统授权弹窗还没点「允许」。稍等几秒重新连接一次通常就好了。")
        case .usbTimeout:
            return String(localized: "相机长时间没有响应，已中止本次操作。拔插一次数据线再试。")
        case .usbNoThumbnail:
            return String(localized: "这张照片没有缩略图。直接点开它仍然可以生成 Live 图。")
        case .usbReadIncomplete(let got, let expect):
            return String(localized: "照片没下完：只收到 \(got) / \(expect) 字节。多半是线材接触不良，换一根数据线试试。")
        case .videoUnsupported(let detail):
            return String(localized: "这段视频处理不了：\(detail)")
        case .videoExportFailed(let detail):
            return String(localized: "导出失败：\(detail)")
        case .fileImportFailed(let detail):
            return String(localized: "读取文件失败：\(detail)\n\n如果文件在 iCloud Drive 上还没下载到本机，先在「文件」App 里点一下它，等下载完再试。")
        case .fileNothingUsable:
            return String(localized: "选中的文件里没有能处理的内容。支持 JPEG / HEIC 照片、RAF / DNG 等 RAW，以及 MOV / MP4 视频。")
        case .rawUnsupported(let count):
            return String(localized: "这 \(count) 个 RAW 没能取出内嵌预览。\n\n系统相册只认「未压缩 RAW」，所以本 app 读的是 RAW 里那张全分辨率 JPEG（画质等同机身直出）。取不到通常是文件不完整，或者机型用了少见的封装。可以试试：重新从卡里拷一份、在机身把「RAW 录制类型」改成「无压缩」，或直接拍 FINE 质量的 JPEG。")
        case .rawNoPreview(let detail):
            return String(localized: "取不到这张 RAW 的内嵌预览：\(detail)\n\niOS 18 只能解未压缩 RAF；如果机身用的是无损/有损压缩 RAW，本 app 会改读文件里那张全尺寸 JPEG。")
        case .tetherShutterRejected(let detail):
            return """
            相机没有接受软件快门。

            \(detail)

            正常情况下这一步是标准 PTP 的 InitiateCapture，参数 storage=0xFFFFFFFF。
            如果三行都是 DevicePropNotSupported / DeviceBusy，多半是机身档位在视频或回放，
            拨到拍照档再试一次。

            实在不行也可以直接在机身上按快门 —— app 的看门狗会在 0.3 秒内发现新照片，
            自动回传并出 Live 图。
            """
        case .tetherSoftShutterUnusable(let detail):
            return """
            快门命令被接受了，但等不到新照片。

            app 已经切到「等你按快门」状态：机身拍完 0.3 秒内就会自动回传并生成 Live 图，不用再点任何按钮。

            技术说明：\(detail)

            这种情况通常是相机把这次拍摄推迟了（例如正在写上一张、或处在回放），
            而不是快门不能用 —— 正常路径在 0.5 秒左右就会出图。
            """
        case .tetherObjectGone:
            return String(localized: "一个缓冲对象已经不存在了（相机侧已移除），已跳过。")
        case .tetherShutterNoAnswer(let detail):
            return """
            相机没有回应快门命令。

            \(detail)

            这不是「相机不认软件快门」：命令已经发进相机了，只是它还在干活。
            镜头盖没打开、暗处对不上焦、或者快门速度被拖到几秒以上时，
            机身会一直占着这条命令不回话 —— 相机自己拍的这张通常还是会出图，
            只是 app 等不到确认。

            App 已经多等了 90 秒；如果机身屏幕上确实看到拍了，但照片没回来，
            到相册里翻一下卡上的新照片，或者拔插一次数据线重新连接。
            """
        case .tetherNoNewObject(let detail):
            return """
            快门指令被接受了，但一直没看到新照片：\(detail)

            可能原因：相机把照片只写在卡上、没有通过 PTP 暴露新对象；或者曝光时间较长还在写。
            如果相机机身屏幕上确实响了一下快门，说明只是「取不回来」，那就改用 CARD READER 模式导。
            """
        case .tetherFocusFailed(let detail):
            return """
            相机没合焦，所以拒绝拍摄：\(detail)

            这就是「不对焦按不下快门」的原因——富士要求 S1 对焦成功才允许 S2 释放。
            可以：① 让取景框对着有反差的地方再试一次；② 机身上用 MF 手动对焦；
            ③ 镜头盖/太近/太暗都会导致对焦失败。
            """
        case .usbShutterUnavailable(let detail):
            return """
            相机没有执行电脑快门。

            \(detail)

            现在相机是「U 盘」模式（USB CARD READER）——这个模式只能读卡，
            相机既不会给你实时画面，也不接受电脑端的快门。

            要恢复取景 + 电脑快门：
            ① 相机菜单 → 连接设置 → USB 模式 → 选「USB TETHER SHOOTING AUTO」
            ② 拔掉线再插一次（切模式时相机会重新枚举 USB 设备）
            ③ 回到 App 点「重新检测」

            懒得改菜单也行：直接用机身在卡上拍，App 每 1.5 秒扫一次卡，
            新照片照样会自动回传。只是没有实时取景。
            """
        }
    }
}
