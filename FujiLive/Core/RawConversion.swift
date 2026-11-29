//
//  RawConversion.swift
//  FujiLive
//
//  「借相机算」：把 RAF 重新交给机身，用相机自己的图像处理器按指定胶片模拟出片。
//
//  原理：机身 USB 模式设为 USB RAW CONV./BACKUP RESTORE 后，会变成一个 RAW 转换器。
//  电脑/手机把 RAF 上传（固定文件名 FUP_FILE.dat），读回一份 629 字节的转换配置，
//  只改其中「胶片模拟」那一格再写回，触发转换，相机就把渲染好的 JPEG 交回来。
//
//  这条路线的保真度 = 机内直出：相机用的就是自己那颗 X-Processor 和私有 LUT，
//  我们一个像素都不算。实测（X-M5）：上传 54MB ≈1.5s，单次转换 ≈0.7s，
//  与原图同模拟重出的结果与机内内嵌 JPEG 平均绝对差 0.32/255。
//
//  本文件只放「纯逻辑」：配置格式、模拟编码、ObjectInfo 数据集、错误文案。
//  真正的 USB 交互在 USBCameraRawConvert.swift，方便单测。
//

import Foundation

// MARK: - 错误

enum RawConversionError: LocalizedError {

    /// 相机没连、或没进 RAW 转换模式
    case notReady
    /// 上传被拒（ObjectInfo / RAF 数据）
    case uploadRejected(UInt16)
    /// 读转换配置被拒。0x2002 通常意味着这张 RAF 不是这台机身拍的
    case profileRejected(UInt16)
    /// 配置长度不是预期格式（暂不支持该机身的配置布局）
    case unsupportedProfile(Int)
    /// 写配置被拒
    case profileWriteRejected(UInt16)
    /// 触发转换被拒
    case triggerRejected(UInt16)
    /// 等不到转换输出
    case noOutput
    /// 下载被拒
    case downloadRejected(UInt16)
    /// 回传数据不是 JPEG
    case notJPEG(Int)
    /// 其它底层错误
    case underlying(String)

    var errorDescription: String? {
        switch self {
        case .notReady:
            return "相机没准备好。请把相机 USB 模式设为「USB RAW CONV./BACKUP RESTORE」，插上数据线后再试。"
        case .uploadRejected(let c):
            return "上传 RAF 被相机拒绝（0x\(String(format: "%04X", c))）。请确认相机处于 USB RAW 转换模式。"
        case .profileRejected(let c):
            if c == 0x2002 {
                return "相机不接受这张 RAF：机身只能转换自己拍的照片。"
            }
            if c == 0x2019 {
                return "相机状态不对（0x2019）。请把数据线拔下再插一次。"
            }
            return "读取转换配置失败（0x\(String(format: "%04X", c))）。"
        case .unsupportedProfile(let n):
            return String(localized: "这台机身的转换配置格式暂不支持（\(n) 字节）。目前只适配 629 字节的机型（X-M5 等）。")
        case .profileWriteRejected(let c):
            return "写回转换配置失败（0x\(String(format: "%04X", c))）。"
        case .triggerRejected(let c):
            return "触发转换失败（0x\(String(format: "%04X", c))）。"
        case .noOutput:
            return "相机没有交出转换结果。可能电量不足或机身卡住，请拔插数据线后再试。"
        case .downloadRejected(let c):
            return "下载转换结果失败（0x\(String(format: "%04X", c))）。"
        case .notJPEG(let n):
            return String(localized: "相机返回的数据不是 JPEG（\(n) 字节）。")
        case .underlying(let msg):
            return msg
        }
    }
}

// MARK: - 胶片模拟 → 机身转换配置编码

extension RawSimID {

    /// 机身 RAW 转换配置（0xD185）里的模拟编码。
    /// 来源：rawji / fujifilm-ptp-reference 实测 + X-M5 验证。
    var cameraProfileCode: UInt8 {
        switch self {
        case .provia:        return 0x01
        case .velvia:        return 0x02
        case .astia:         return 0x03
        case .proNegHigh:    return 0x04
        case .proNegStandard:return 0x05
        case .monochrome:    return 0x06
        case .sepia:         return 0x0A
        case .classicChrome: return 0x0B
        case .acros:         return 0x0C
        case .eterna:        return 0x10
        case .classicNeg:    return 0x11
        case .bleachBypass:  return 0x12
        case .nostalgicNeg:  return 0x13
        case .realaAce:      return 0x14
        }
    }

    /// 从机身配置里的编码反查模拟（用于读「拍摄时用的是哪个」）
    static func fromCameraProfileCode(_ code: UInt8) -> RawSimID? {
        RawSimID.cameraSupported.first { $0.cameraProfileCode == code }
            ?? [RawSimID.monochrome].first { $0.cameraProfileCode == code }
    }

    /// 机身菜单里支持的模拟（按机身菜单顺序，供 UI 横条使用）。
    static let cameraSupported: [RawSimID] = [
        .provia, .velvia, .astia, .proNegHigh, .proNegStandard,
        .classicChrome, .classicNeg, .nostalgicNeg,
        .eterna, .bleachBypass, .acros, .monochrome, .sepia, .realaAce
    ]
}

// MARK: - 机身转换配置（0xD185）

enum RawConversionProfile {

    /// 参数区起点：header(n_props + IOPCode 字符串) 之后
    static let paramsOffset = 0x201
    /// FilmSimulation 是第 7 个参数（0 起）
    static let filmSimIndex = 7
    /// 写回时的固定长度（实测 X-M5 接受 632 字节：629 个有效字节 + 3 个补零）
    static let writeLength = 632
    /// 解析所需的最小长度
    static let minimumLength = paramsOffset + filmSimIndex * 4 + 4

    static var filmSimOffset: Int { paramsOffset + filmSimIndex * 4 }   // 541

    /// 从相机读回的配置里取当前模拟编码。
    static func filmSimCode(in profile: Data) -> UInt8? {
        guard profile.count >= minimumLength else { return nil }
        let o = profile.startIndex + filmSimOffset
        return profile[o]
    }

    /// 只改模拟那一格，其余字节原样保留；补齐到 632 字节（不足补零）。
    ///
    /// 保留其余字节是这条路线最重要的一点：用户拍摄时的 DR / 影调 / WB 偏移 /
    /// 颗粒 / Color Chrome 全部留在里面，换模拟不会顺手把配方也洗掉。
    static func patching(_ profile: Data, to sim: RawSimID) -> Data? {
        guard profile.count >= minimumLength else { return nil }
        var out = Data(profile)
        let o = out.startIndex + filmSimOffset
        let code = sim.cameraProfileCode
        out[o] = code
        out[o + 1] = 0
        out[o + 2] = 0
        out[o + 3] = 0
        if out.count < writeLength {
            out.append(contentsOf: [UInt8](repeating: 0, count: writeLength - out.count))
        }
        return out
    }
}

// MARK: - 上传用的 ObjectInfo 数据集

enum RawConversionUpload {

    static let objectFormatRAF: UInt16 = 0xF802
    static let uploadName = "FUP_FILE.dat"

    /// 机身要求的 ObjectInfo：除了 storageID / 格式 / 大小 / 文件名，其余字段全 0。
    /// 结构与 rawji 的 fuji_send_raf() 一致（实测 X-M5 接受）。
    static func objectInfo(byteCount: Int, name: String = uploadName) -> Data {
        var bytes: [UInt8] = []
        bytes += Data.le32(0)                          // StorageID
        bytes += Data.le16(objectFormatRAF)            // ObjectFormat（RAF）
        bytes += Data.le16(0)                          // ProtectionStatus
        bytes += Data.le32(UInt32(max(0, byteCount)))  // CompressedSize
        bytes += Data.le16(0)                          // ThumbFormat
        bytes += Data.le32(0)                          // ThumbCompressedSize
        bytes += Data.le32(0)                          // ThumbPixWidth
        bytes += Data.le32(0)                          // ThumbPixHeight
        bytes += Data.le32(0)                          // ImagePixWidth
        bytes += Data.le32(0)                          // ImagePixHeight
        bytes += Data.le32(0)                          // ImageBitDepth
        bytes += Data.le32(0)                          // ParentObject
        bytes += Data.le16(0)                          // AssociationType
        bytes += Data.le32(0)                          // AssociationDesc
        bytes += Data.le32(0)                          // SequenceNumber
        bytes += ptpString(name)                       // Filename
        bytes += [0]                                   // CaptureDate（空串）
        bytes += [0]                                   // ModificationDate（空串）
        bytes += [0]                                   // Keywords（空串）
        return Data(bytes)
    }

    /// PTP 字符串：首字节＝字符数（含结尾 0），随后 UTF-16LE。
    static func ptpString(_ s: String) -> [UInt8] {
        let units = Array(s.utf16) + [0]
        var out: [UInt8] = [UInt8(units.count)]
        for u in units {
            out += Data.le16(u)
        }
        return out
    }
}

// MARK: - 小端写入（仅本文件用，避免和 DataLE 的实例方法混淆）

private extension Data {
    static func le16(_ v: UInt16) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]
    }
    static func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }
}