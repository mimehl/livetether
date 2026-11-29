//
//  PTPTether.swift
//  FujiLive
//
//  USB 联机（tether）用的 PTP 编解码。
//
//  为什么需要这个文件：
//  ImageCaptureCore 的高层 API（mediaFiles / requestDownloadFile）只覆盖标准 PTP 里
//  「列文件、取文件」那一小块，等于把相机当读卡器。相机切到 USB TETHER 模式后不再
//  暴露存储卡，高层 API 就什么都拿不到。
//
//  唯一的下沉通道是 ICCameraDevice.requestSendPTPCommand(_:outData:)，它要求调用方
//  自己组一个完整的 PTP 容器。ISO 15740 定义的容器头固定 12 字节，USB 传输层为小端：
//
//      offset 0   UInt32  length          整个容器长度，含头与参数
//      offset 4   UInt16  type            1=命令 2=数据 3=响应 4=事件
//      offset 6   UInt16  code            opcode（命令）或 response code（响应）
//      offset 8   UInt32  transactionID   同一次事务内保持一致
//      offset 12  UInt32… 参数，最多 5 个
//
//  少写这 12 字节头、或者把 opcode 放在第 0 位，相机会把整包当成畸形数据丢掉，
//  回调里既没有数据也没有明确报错 —— 这正是之前 0x100E 快门指令「发了但没反应」的原因。
//

import Foundation

enum PTPTether {

    // MARK: - 容器

    enum ContainerType: UInt16 {
        case command = 1
        case data = 2
        case response = 3
        case event = 4
    }

    /// 响应码只列探测时真会遇到的几个，其余打十六进制原值。
    static func name(forResponse code: UInt16) -> String {
        switch code {
        case 0x2001: return "OK"
        case 0x2002: return "GeneralError"
        case 0x2003: return "SessionNotOpen"
        case 0x2004: return "InvalidTransactionID"
        case 0x2005: return "OperationNotSupported"
        case 0x2006: return "ParameterNotSupported"
        case 0x2007: return "IncompleteTransfer"
        case 0x2008: return "InvalidStorageID"
        case 0x2009: return "InvalidObjectHandle"
        case 0x200A: return "DevicePropNotSupported"
        case 0x2019: return "DevicePropNotSupported"
        case 0x201D: return "AccessDenied"
        case 0x201E: return "SessionAlreadyOpen"
        case 0x201F: return "TransactionCancelled"
        // 富士私有错误码。0xA002 只在「取景态没退干净时又去开取景 / 写取景属性」
        // 时出现（实测 X-M5），意思是相机还在忙上一件事，等它退出来就好。
        case 0xA001: return "FujiBusy(0xA001)"
        case 0xA002: return "FujiBusy(0xA002)"
        case 0xA801: return "VendorError(A801)"
        default: return String(format: "0x%04X", code)
        }
    }

    /// 组一个命令容器。参数超过 5 个会被截断（PTP 上限）。
    static func command(_ opcode: UInt16,
                        params: [UInt32] = [],
                        transactionID: UInt32) -> Data {
        let kept = Array(params.prefix(5))
        var out = Data()
        out.appendLE(UInt32(12 + kept.count * 4))
        out.appendLE(ContainerType.command.rawValue)
        out.appendLE(opcode)
        out.appendLE(transactionID)
        for p in kept { out.appendLE(p) }
        return out
    }

    struct Response {
        let type: UInt16
        let code: UInt16
        let transactionID: UInt32

        var isOK: Bool { code == 0x2001 }
        var label: String { PTPTether.name(forResponse: code) }
    }

    /// 解析响应容器。相机回包短于 12 字节时返回 nil。
    static func parseResponse(_ data: Data) -> Response? {
        guard data.count >= 12 else { return nil }
        return Response(type: data.leUInt16(4),
                        code: data.leUInt16(6),
                        transactionID: data.leUInt32(8))
    }

    // MARK: - 常用 opcode

    /// ⚠️ 这张表必须严格对照 ISO 15740 / CIPA 的 opcode 表。
    ///
    /// 取景一直不出画面，根因就在这张表上：以前把 InitiateOpenCapture 写成 0x100C、
    /// 把 TerminateOpenCapture 写成 0x100D。而 0x100C 是 **SendObjectInfo**、
    /// 0x100D 是 **SendObject**（都是「往相机里上传文件」用的）。
    /// 相机收到「我要上传一个对象」，当然不会开始推取景流 —— 它只会回一个
    /// InvalidStorageID 之类的错误，界面上就是一片黑。
    ///
    ///   0x101B GetPartialObject     0x101C InitiateOpenCapture
    ///   0x1018 TerminateOpenCapture 0x1019 MoveObject / 0x101A CopyObject
    ///
    /// `InitiateCapture` 的 storageID 参数：0xFFFFFFFF = 「随便哪张卡，相机自己挑」。
    ///
    /// 这个值不能省。同一台 X-M5 的实测记录：
    /// ```
    /// InitiateCapture(storage=0xFFFFFFFF, format=0) → OK              ← 出图
    /// InitiateCapture(storage=0,          format=0) → DevicePropNotSupported
    /// InitiateCapture(无参数)                        → ParameterNotSupported
    /// ```
    /// 第一行在 11-13 23:44 连续两次跑通，0.5 秒后出现新对象、GetObject 拿回 4.5MB 原图。
    /// 后面两种写法是「相机拒绝软件快门」那些日志的真正来源 —— 参数错了，不是快门不能用。
    static let storageAll: UInt32 = 0xFFFF_FFFF

    enum Opcode {
        static let getDeviceInfo: UInt16 = 0x1001
        static let openSession: UInt16 = 0x1002
        static let getStorageIDs: UInt16 = 0x1004
        static let getObjectHandles: UInt16 = 0x1007
        static let getObjectInfo: UInt16 = 0x1008
        static let getObject: UInt16 = 0x1009
        static let deleteObject: UInt16 = 0x100B
        static let getPartialObject: UInt16 = 0x101B
        /// 开始「开放拍摄」。之后实时取景画面会以对象 0x80000001 的形式出现
        static let initiateOpenCapture: UInt16 = 0x101C
        static let terminateOpenCapture: UInt16 = 0x1018
        static let initiateCapture: UInt16 = 0x100E
        static let getDevicePropDesc: UInt16 = 0x1014
        static let getDevicePropValue: UInt16 = 0x1015
        static let setDevicePropValue: UInt16 = 0x1016

        // ── 富士厂商私有（libgphoto2 ptp.h 里的 PTP_OC_FUJI_*）──
        //
        // ⚠️ X-M5 的 GetDeviceInfo 只声明了这些操作：
        //    0x1001–0x100B · 0x100E · 0x1014–0x1018 · 0x101C
        //    0x900C · 0x900D · 0x901D · 0x100C · 0x100D · 0x9018
        // 也就是说下面这几个私有 opcode **这台机身全都不支持**。
        //
        // 发一个没被声明的 opcode，ICCameraDevice 会返回**空响应**，
        // 而且整条通道从此只回空响应 —— 之后连 GetObject、0x101C 都废掉，
        // 只能拔线重插。21:49:27 那次「快门第一条命令就无响应容器」就是
        // 之前调了 0x9027 造成的。所以这些常量只留着备查，不参与流程；
        // 唯一例外是取景备用通道，它受 `supports(0x9022)` 保护，X-M5 上不会走到。
        /// 开始录制视频。参数为空；被拒时退回「模拟按一次快门」
        static let fujiInitiateMovieCapture: UInt16 = 0x9020
        /// 停止录制
        static let fujiTerminateMovieCapture: UInt16 = 0x9021
        /// 直接取一帧取景画面（不走对象句柄）。部分机身只认这条
        static let fujiGetCapturePreview: UInt16 = 0x9022
        /// 锁住 S1（等效半按保持）—— X-M5 不支持，不要发
        static let fujiSetFocusLock: UInt16 = 0x9026
        /// 解开 S1 —— X-M5 不支持，不要发
        static let fujiResetFocusLock: UInt16 = 0x9027
        /// 取消一次已发出的拍摄
        static let fujiCancelCapture: UInt16 = 0x9030
        static let fujiGetDeviceInfo: UInt16 = 0x902B
        static let fujiStepShutterSpeed: UInt16 = 0x902C
        static let fujiStepFNumber: UInt16 = 0x902D
        static let fujiStepExposureBias: UInt16 = 0x902E
    }

    /// PTP 事件码。富士不发标准的 ObjectAdded（0x4002），它用厂商事件 0xC004。
    /// 这两个都要认，否则「拍完自动出图」永远只能等轮询。
    enum Event {
        static let objectAdded: UInt16 = 0x4002
        static let devicePropChanged: UInt16 = 0x4006
        static let fujiPreviewAvailable: UInt16 = 0xC001
        static let fujiObjectAdded: UInt16 = 0xC004
        static let fujiShutterFired: UInt16 = 0xC002
    }

    /// 实时取景的固定对象句柄。富士把每一帧都挂在这个句柄上，
    /// 取完要 DeleteObject 掉，下一帧才会出现新的。
    static let liveViewObjectHandle: UInt32 = 0x8000_0001

    /// 从一段数据里截出 JPEG：找 SOI（FF D8 FF）到 EOI（FF D9）。
    ///
    /// 富士的取景帧本身是裸 JPEG，但个别固件会在前面垫几字节头。交给 UIImage
    /// 之前统一裁一次，避免出现「明明有数据，却解不出图」。
    static func trimToJPEG(_ data: Data) -> Data? {
        let soi = Data([0xFF, 0xD8, 0xFF])
        guard let start = data.firstRange(of: soi)?.lowerBound else { return nil }
        let tail = data[start...]
        if let eoi = tail.range(of: Data([0xFF, 0xD9]), options: .backwards) {
            let end = eoi.upperBound
            guard end > start else { return nil }
            let out = Data(data[start..<end])
            return out.count > 512 ? out : nil
        }
        // 没有 EOI 也可能是完整的（有的固件省略），体积够就照用
        return tail.count > 1024 ? Data(tail) : nil
    }

    /// 富士私有属性码。
    ///
    /// 0xD208 的语义来自 **SDK 二进制反汇编**（XAPI.so · ARM64 · Rev 1.34.1.0），
    /// 不是社区资料，结论比任何传闻都硬：
    ///
    /// ```
    /// XSDK_ReleaseEx(mode)
    ///   → CCameraCommandShootS2(API_CODE_ReleaseEx=0x1116, hCamera, mode)
    ///       → CCameraCommandShootS2::Exec_ShootS2
    ///           → CCameraCommandShoot::SelectCaptureFunction(mode)
    ///               → CParamForSetInt(..., prop=0xD208, type=4).SetParamFunc()
    ///           → CCameraCommandShoot::ShootingExec(35000)
    ///               → CPTPCommand::InitiateCapture(session, 0, 0, NULL, 35000)
    /// ```
    ///
    /// 也就是说：**0xD208 是「本次拍摄要执行哪个动作」的标记寄存器，
    /// 写完还必须再发一条 `InitiateCapture(0x100E)` 才会真的动。**
    ///
    /// 我们过去半年只做了前半步：写 0xD208 回 OK 就以为快门成功了 ——
    /// 相机只是记下标记，没有人去触发它，所以一张都不出。反过来只发 0x100E
    /// 不写标记也不行：相机不知道这一下是半按还是全按。两条缺一不可。
    ///
    /// 附带一条反汇编里看到的分支：`SelectCaptureFunction` 会根据 API 码在
    /// 0xD208 与 0xD039 之间二选一 —— 老的 `XSDK_Release`(0x1112) 走 0xD039，
    /// 新的 `XSDK_ReleaseEx`(0x1116) 走 0xD208。X-M5 用后者。
    enum FujiProp {
        static let control: UInt16 = 0xD208
        static let afStatus: UInt16 = 0xD209
        static let currentState: UInt16 = 0xD212
        static let priorityMode: UInt16 = 0xD207
        static let liveViewSize: UInt16 = 0xD174
        static let liveViewQuality: UInt16 = 0xD173
        static let liveViewCondition: UInt16 = 0xD175
        /// libgphoto2 的富士属性表里注释为「PC Mode」。X Acquire 靠它把机身切进
        /// 电脑拍摄态，标准 PTP 快门才可能被接受。
        static let pcMode: UInt16 = 0xD38C
        /// 驱动/记录模式（RecMode）。只用来打日志：值本身随机身型号变，
        /// 但「拍照档位下按录制会拍成照片」这件事，靠它加上回来的文件类型就能判断。
        static let recMode: UInt16 = 0xD019
        /// 自动旋转（机内菜单「自动旋转显示屏 / 自动旋转回放」的开关）。
        /// 关掉时下面的 detectedRotation 会一直是 0。
        static let autoRotation: UInt16 = 0xD108
        /// 相机当前检测到的机身姿态。这是唯一能从相机侧知道「竖拍了」的信息源：
        /// 取景帧本身是裸 JPEG，不带 EXIF 方向，所以我们只能问这一条。
        static let detectedRotation: UInt16 = 0xD109
        /// 画幅比例（3:2 / 16:9 / 1:1 …）。只用于日志，预览框本身是固定形状。
        static let aspectRatio: UInt16 = 0xD241
        /// 未公开属性，libgphoto2 也没有定义。
        ///
        /// 来历：X-M5 固件 1.20 的 0xD109 直接回 DevicePropNotSupported，
        /// 姿态诊断把 280 条属性全读了一遍做前后快照差集，
        /// 「横拍 → 竖拍」只有这一条变了（5 → 4）。
        /// 所以它极可能就是这台机身真正上报姿态的地方，但值的语义要靠实测标定。
        static let rotationCandidate: UInt16 = 0xD22F
    }

    /// 写进 `FujiProp.control`（0xD208）的 capture function 位掩码。
    ///
    /// 取值来自 XAPI.h 的 `XSDK_RELEASE_EX_*`，并已由反汇编确认它们就是
    /// `SelectCaptureFunction` 收到的那个 mode。
    enum FujiValue {
        /// 半按：`XSDK_RELEASE_EX_S1_ON`
        static let s1On: UInt32 = 0x0001_0000
        /// 全按并释放：`S1_ON | S2_ON | S2_OFF | S1_OFF` = 0x00030003
        static let releaseExFull: UInt32 = 0x0003_0003
        /// 全按但保持半按：`S2_ON | S2_OFF | S1_OFF`
        static let s2OnRelease: UInt32 = 0x0002_0003
        /// 解除：`S2_OFF | S1_OFF`
        static let releaseOff: UInt32 = 0x0000_0003

        // ── 16 位老接口（XSDK_Release，API 0x1112）用同一批位的低 16 位 ──
        static let s1HalfPress: UInt16 = 0x0200
        static let s2Shoot: UInt16 = 0x0304
        static let cancelS1: UInt16 = 0x0004
        static let onePushAF: UInt16 = 0x0600
    }

    // 富士 PTP 事件码早已定义（见文件上方 `enum Event`），这里补一段说明，
    // 因为它是快门流程的关键一环 —— 那份定义写好了却从来没人用过：
    //
    //   0x100E InitiateCapture
    //     → 0xC001 PreviewAvailable（预览已就绪，带预览字节数）
    //         → 必须立刻 GetCapturePreview(0x9022) 把预览取走
    //             → 相机才发 CaptureComplete
    //                 → 照片对象才可被 GetObject 取回
    //
    // 不调 0x9022 的后果：预览缓冲一直占着，相机永远不发 CaptureComplete，
    // 也就永远不产生可下载对象 —— 表现就是「快门回了 OK，但 5 秒内没有新照片」。
    // 这是快门功能一直失效的直接原因。

    /// 0xD209 AFStatus 的取值。
    ///
    /// 快门「慢」的老问题是：以前不管相机在对焦还是在 MF 档，都统一睡 200 ms × 25 轮
    /// （5 秒）再按 S2。真实机身半按到合焦通常只有 200–600 ms，硬等 5 秒纯属白等。
    /// 现在按这个值走：谁在跑 AF 就等它出结果，没跑 AF 就直接拍。
    enum AFStatus {
        /// 没在跑 AF（MF 档，或已经静止）
        static let idle: UInt16 = 0
        /// 正在对焦
        static let inProgress: UInt16 = 1
        /// 合焦成功
        static let focused: UInt16 = 2
        /// 没合焦
        static let failed: UInt16 = 3
        /// 就绪（部分机身在对焦完成后报这个）
        static let ready: UInt16 = 4
    }

    static func afStatusLabel(_ value: UInt16?) -> String {
        guard let value else { return "读不到（这台机身没提供 0xD209）" }
        switch value {
        case AFStatus.idle: return "0 未在跑 AF / MF 档"
        case AFStatus.inProgress: return "1 对焦中"
        case AFStatus.focused: return "2 已合焦"
        case AFStatus.failed: return "3 未合焦"
        case AFStatus.ready: return "4 就绪"
        default: return String(localized: "\(value) 未知")
        }
    }

    /// 探测时会读的几个富士私有属性
    struct Property {
        let code: UInt16
        let name: String
    }

    static let probeProperties: [Property] = [
        Property(code: FujiProp.afStatus, name: "AFStatus"),
        Property(code: FujiProp.currentState, name: "CurrentState"),
        Property(code: FujiProp.priorityMode, name: "PriorityMode"),
        Property(code: FujiProp.liveViewSize, name: "LiveViewImageSize"),
        Property(code: FujiProp.liveViewQuality, name: "LiveViewImageQuality"),
        Property(code: FujiProp.autoRotation, name: "AutoImageRotation"),
        Property(code: FujiProp.detectedRotation, name: "DetectImageRotation"),
        Property(code: FujiProp.aspectRatio, name: "ImageAspectRatio"),
        Property(code: FujiProp.rotationCandidate, name: "RotationCandidate(0xD22F)"),
    ]
}

// MARK: - ObjectInfo

/// GetObjectInfo（0x1008）返回的对象描述。这里只取判断「这是照片还是视频」用得到的字段：
/// 文件名、格式码、大小。其余（缩略图、像素尺寸、保护状态）用不上。
struct PTPObjectInfo {
    let storageID: UInt32
    let format: UInt16
    let compressedSize: UInt32
    let filename: String

    /// 0x300D = MOV，0x300C = MP4 系列。扩展名做兜底。
    var isMovie: Bool {
        if format == 0x300D || format == 0x300C { return true }
        let ext = (filename as NSString).pathExtension.lowercased()
        return ext == "mov" || ext == "mp4"
    }

    var isRaw: Bool {
        format == 0xB103 || (filename as NSString).pathExtension.lowercased() == "raf"
    }
}

extension PTPTether {

    /// ISO 15740 ObjectInfo 数据集。前 52 字节是定长字段，之后是四个 PTP 字符串。
    static func parseObjectInfo(_ data: Data) -> PTPObjectInfo? {
        guard data.count >= 54 else { return nil }
        let storage = data.leUInt32(0)
        let format = data.leUInt16(4)
        let size = data.leUInt32(8)

        var pos = 52
        func readString() -> String {
            guard pos < data.count else { return "" }
            let count = Int(data.byte(pos) ?? 0)
            pos += 1
            guard count > 1 else { return "" }
            let byteCount = count * 2
            guard pos + byteCount <= data.count else { return "" }
            var units: [UInt16] = []
            units.reserveCapacity(count - 1)
            for i in 0..<(count - 1) {
                units.append(data.leUInt16(pos + i * 2))
            }
            pos += byteCount
            return String(decoding: units, as: UTF16.self)
        }

        let name = readString()
        return PTPObjectInfo(storageID: storage,
                             format: format,
                             compressedSize: size,
                             filename: name.isEmpty ? "OBJECT.JPG" : name)
    }
}

// MARK: - DeviceInfo

/// GetDeviceInfo 返回的设备描述数据集。字段顺序按 ISO 15740 第 10 章。
struct PTPDeviceInfo {
    var standardVersion: UInt16 = 0
    var vendorExtensionID: UInt32 = 0
    var vendorExtensionVersion: UInt16 = 0
    var vendorExtensionDesc: String = ""
    var functionalMode: UInt16 = 0
    var operations: [UInt16] = []
    var events: [UInt16] = []
    var deviceProperties: [UInt16] = []
    var captureFormats: [UInt16] = []
    var imageFormats: [UInt16] = []
    var manufacturer: String = ""
    var model: String = ""
    var deviceVersion: String = ""
    var serialNumber: String = ""

    /// 解析过程中提前断掉的位置。非 nil 说明数据不完整，后面的字段不可信。
    var truncatedAt: String?

    /// 这份数据是按哪种语义解析成功的，只用于日志。
    var lengthSemantics: String = "字节数"

    /// X-M5 这类新机身把 VendorExtensionID 报成 0x00000006（ISO 里那是 Microsoft），
    /// 但 VendorExtensionDesc 仍然是 "fujifilm.co.jp: 1.0; "。
    /// libgphoto2 也是靠「描述字符串 + USB VID」把它改判成富士的，这里照做。
    var isFujiVendor: Bool {
        if vendorExtensionID == 0x0000000E { return true }
        return vendorExtensionDesc.lowercased().contains("fujifilm")
    }

    func supports(_ opcode: UInt16) -> Bool { operations.contains(opcode) }
    func hasProperty(_ code: UInt16) -> Bool { deviceProperties.contains(code) }

    /// 探测报告用的摘要。
    ///
    /// 厂商/机型这几个字符串必须过 `displaySafe`：解析错位时 UTF-16 会把二进制
    /// 解成一堆卡纳达文、蒙古文、私用区字符，直接拼进报告就是满屏乱码。
    var summary: [String] {
        var out: [String] = []
        out.append(String(localized: "标准版本 \(standardVersion)"))
        out.append(String(format: "VendorExtensionID 0x%08X%@",
                          vendorExtensionID,
                          isFujiVendor ? "（判定为富士）" : ""))
        out.append(String(localized: "VendorExtension 版本 \(vendorExtensionVersion)"))
        out.append(String(localized: "VendorExtension 描述「\(PTPTether.displaySafe(vendorExtensionDesc, limit: 40))」"))
        out.append("FunctionalMode \(functionalMode)")
        out.append("支持操作 \(operations.count) 个\(operations.isEmpty ? "" : "：" + operations.map { String(format: "0x%04X", $0) }.joined(separator: " "))")
        out.append(String(localized: "支持属性 \(deviceProperties.count) 个"))
        out.append(String(localized: "事件 \(events.count) 个"))

        let maker = PTPTether.displaySafe(manufacturer)
        let modelName = PTPTether.displaySafe(model)
        let fw = PTPTether.displaySafe(deviceVersion)
        let sn = PTPTether.displaySafe(serialNumber)
        if !maker.isEmpty || !modelName.isEmpty || !fw.isEmpty || !sn.isEmpty {
            out.append(String(localized: "厂商「\(maker)」机型「\(modelName)」固件「\(fw)」序列号「\(sn)」"))
        } else {
            out.append(String(localized: "厂商/机型字段：解不出可读内容（数组长度语义为\(lengthSemantics)，已跳过）"))
        }
        if lengthSemantics != "字节数" {
            out.append(String(localized: "提示：AUINT16 的长度字段按「\(lengthSemantics)」解释才对齐 —— 该机身不符合 ISO 15740 的字面规定"))
        }
        if let t = truncatedAt { out.append(String(localized: "⚠️ 数据在这里断掉：\(t)")) }
        return out
    }
}

extension PTPTether {

    /// 过滤掉 UTF-16 解出来的乱码。只保留 ASCII 可打印、中日韩、全角标点；
    /// 丢掉的比例过高就说明整串不可信，返回空串让界面不要显示它。
    static func displaySafe(_ raw: String, limit: Int = 24) -> String {
        guard !raw.isEmpty else { return "" }
        var kept = ""
        var dropped = 0
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            let readable = (v >= 0x20 && v < 0x7F)
                || (0x4E00...0x9FFF).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
                || (0xFF00...0xFFEF).contains(v)
            if readable {
                kept.unicodeScalars.append(scalar)
            } else {
                dropped += 1
            }
            if kept.count >= limit { break }
        }
        if dropped > max(2, raw.count / 2) { return "" }
        return kept.trimmingCharacters(in: .whitespaces)
    }

    /// 解析 GetDeviceInfo 的数据阶段。
    ///
    /// 两种长度语义都要试：ISO 15740 规定 AUINT16 的 UInt32 前缀是「字节数」，
    /// 但富士 X-M5 实际填的是「元素个数」—— 按字节数读会让游标整整落后一半，
    /// 后面所有字段全部错位，最后把 JPEG 字节当字符串解出来，界面上就是一片乱码。
    /// 这里先用规范语义解一遍，不完整再按元素个数解一遍，选能一路走到底的那个。
    static func parseDeviceInfo(_ data: Data) -> PTPDeviceInfo {
        let strict = parseDeviceInfo(data, countIsElements: false)
        if strict.truncatedAt == nil { return strict }

        var loose = parseDeviceInfo(data, countIsElements: true)
        if loose.truncatedAt == nil {
            loose.lengthSemantics = "元素个数"
            return loose
        }
        return strict
    }

    private static func parseDeviceInfo(_ data: Data, countIsElements: Bool) -> PTPDeviceInfo {
        var info = PTPDeviceInfo()
        var cursor = Cursor(data: data, countIsElements: countIsElements)

        info.standardVersion = cursor.u16()
        info.vendorExtensionID = cursor.u32()
        info.vendorExtensionVersion = cursor.u16()
        info.vendorExtensionDesc = cursor.string()
        info.functionalMode = cursor.u16()
        if let ops = cursor.array16() {
            info.operations = ops.operations
        }
        if let events = cursor.array16() {
            info.events = events.operations
        }
        if let props = cursor.array16() {
            info.deviceProperties = props.operations
        }
        _ = cursor.array16()                     // captureFormats，探测用不上
        _ = cursor.array16()                     // imageFormats，探测用不上
        info.manufacturer = cursor.string()
        info.model = cursor.string()
        info.deviceVersion = cursor.string()
        info.serialNumber = cursor.string()
        info.truncatedAt = cursor.failure
        return info
    }

    /// 小端游标。越界后所有读取返回 0 / 空串，并记住第一次出错的位置。
    private struct Cursor {
        let data: Data
        /// AUINT16 的 UInt32 前缀当成「元素个数」而不是「字节数」。
        /// 富士 X-M5 就是这么填的，见 parseDeviceInfo 的说明。
        let countIsElements: Bool
        var pos = 0
        var failure: String?

        private mutating func need(_ n: Int, _ what: String) -> Bool {
            guard pos + n <= data.count else {
                if failure == nil { failure = String(localized: "\(what)（偏移 \(pos)，剩余 \(Swift.max(0, data.count - pos)) 字节）") }
                return false
            }
            return true
        }

        mutating func u8() -> UInt8 {
            guard need(1, "u8") else { return 0 }
            defer { pos += 1 }
            return data.byte(pos) ?? 0
        }

        mutating func u16() -> UInt16 {
            guard need(2, "u16") else { return 0 }
            defer { pos += 2 }
            return data.leUInt16(pos)
        }

        mutating func u32() -> UInt32 {
            guard need(4, "u32") else { return 0 }
            defer { pos += 4 }
            return data.leUInt32(pos)
        }

        /// PTP 字符串：首字节是字符数（含结尾 0x0000），随后是 UTF-16LE。
        ///
        /// count == 1 是「只有终止符」的合法情况，占 2 字节 —— 早期的实现
        /// 在这里直接 return，游标没前进，后面所有字段跟着错位两格。
        mutating func string() -> String {
            let count = Int(u8())
            guard count >= 1 else { return "" }
            let byteCount = count * 2
            guard need(byteCount, "string") else { return "" }
            defer { pos += byteCount }
            guard count > 1 else { return "" }
            var units: [UInt16] = []
            units.reserveCapacity(count)
            for i in 0..<(count - 1) {           // 最后一个 unit 是终止符
                units.append(data.leUInt16(pos + i * 2))
            }
            return String(decoding: units, as: UTF16.self)
        }

        /// AUINT16：UInt32 前缀 + 若干个 UInt16。
        /// 前缀的语义由 `countIsElements` 决定（规范是字节数，富士是元素个数）。
        mutating func array16() -> (operations: [UInt16], byteCount: Int)? {
            let raw = Int(u32())
            guard raw >= 0 else {
                if failure == nil { failure = String(localized: "array16 长度非法（\(raw)）") }
                return nil
            }
            let byteCount = countIsElements ? raw * 2 : raw
            guard byteCount % 2 == 0 else {
                if failure == nil { failure = String(localized: "array16 长度非法（\(raw)）") }
                return nil
            }
            guard need(byteCount, "array16") else { return nil }
            defer { pos += byteCount }
            var items: [UInt16] = []
            items.reserveCapacity(byteCount / 2)
            for i in 0..<(byteCount / 2) {
                items.append(data.leUInt16(pos + i * 2))
            }
            return (items, byteCount)
        }
    }
}
