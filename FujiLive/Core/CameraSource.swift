//
//  CameraSource.swift
//  FujiLive
//
//  两条通道的共同模型。
//
//  Wi-Fi 通道（FujiCameraClient）是「按序号问图」，USB 通道（USBCameraSource）
//  是「列出文件对象再下载」，两者形态完全不同。这里抽出最小的公共表示，
//  让上层 UI 只面对 CameraAsset，不必知道自己走的是哪条线。
//

import Foundation

// MARK: - 通道

enum Transport: String, CaseIterable, Identifiable {
    case usb
    case wifi

    var id: String { rawValue }

    var title: String {
        switch self {
        case .usb:  return String(localized: "USB-C")
        case .wifi: return String(localized: "Wi-Fi")
        }
    }

    var icon: String {
        switch self {
        case .usb:  return "cable.connector"
        case .wifi: return "wifi"
        }
    }

    /// 连接前的准备动作，直接显示在界面上
    var setupHint: String {
        switch self {
        case .usb:
            return String(localized: "用数据线把相机接到手机。相机菜单 → 连接设置 → USB 模式选「USB CARD READER」，照片和视频都能导。注意 tether（联机拍摄）模式 iOS 看不到相机，那是给电脑端 X Acquire 用的。")
        case .wifi:
            return String(localized: "按 SDK 手册准备机身：① 手机到「系统设置 → 无线局域网」加入相机热点（FUJIFILM-xxxx）；② 机身进入无线通信／遥控，首次连接屏幕弹确认时按 OK；③ 到「设置 → Wi-Fi 连接」点「扫描相机」自动找，扫不到就填机身「信息」里显示的 IP。SDK 电脑端的「无线联机拍摄固定」是另一套 PTP/IP，本 App 暂不支持。")
        }
    }
}

// MARK: - 取景尺寸

/// 联机取景的画面尺寸。
///
/// 取值与富士 SDK 的 `LIVEVIEW_SIZE_*` 对齐（SDK 手册 4.2.16.7）：
/// L ≈ 1024 宽、M ≈ 640 宽、S ≈ 320 宽。
///
/// 这一项直接决定帧率：取景是「一帧一张 JPEG、一问一答」搬回来的，
/// 尺寸越大单帧字节越多、USB 上待的时间越久，同样的线材能跑的帧数就越少。
/// 而取景框在手机上只有 390pt 宽，640 已经够看，1024 是白白多花时间。
enum LiveViewSize: Int, CaseIterable, Identifiable {
    case large = 1
    case medium = 2
    case small = 3

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .large:  return String(localized: "大")
        case .medium: return String(localized: "中")
        case .small:  return String(localized: "小")
        }
    }

    var detail: String {
        switch self {
        case .large:  return String(localized: "约 1024 宽 · 最清晰，帧率最低")
        case .medium: return String(localized: "约 640 宽 · 清晰度和流畅度折中")
        case .small:  return String(localized: "约 320 宽 · 最流畅，放大看会糊")
        }
    }

    /// 给日志用的一行说明
    var logText: String {
        switch self {
        case .large:  return "L(1024)"
        case .medium: return "M(640)"
        case .small:  return "S(320)"
        }
    }
}

// MARK: - 连接状态

enum CameraLinkState: Equatable {
    case idle
    case connecting
    case handshaking(String)
    case ready
    case failed(String)

    var label: String {
        switch self {
        case .idle:               return String(localized: "未连接")
        case .connecting:         return String(localized: "连接中…")
        case .handshaking(let s): return String(localized: "准备：\(s)")
        case .ready:              return String(localized: "已连接")
        case .failed(let s):      return String(localized: "连接失败：\(s)")
        }
    }

    var isBusy: Bool {
        switch self {
        case .connecting, .handshaking: return true
        default: return false
        }
    }

    var isReady: Bool { self == .ready }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

// MARK: - 一张照片

/// 相机存储卡上的一个文件（照片或视频）。`handle` 是通道私有的句柄：
/// USB 通道放 `ICCameraFile`，Wi-Fi 通道为空（用 `index` 定位）。
struct CameraAsset: Identifiable {
    let id: String
    let index: Int
    let name: String
    let isRaw: Bool
    let byteSize: Int64
    let capturedAt: Date?
    let handle: AnyObject?

    /// 视频素材。视频不走「静图 + 运镜」那条合成路径，
    /// 而是进编辑器让用户挑封面帧和片段。
    var isVideo: Bool = false
    /// 视频时长（秒）；照片为 0
    var duration: Double = 0

    var sizeText: String {
        guard byteSize > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file)
    }

    var formatText: String {
        let ext = (name as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "IMG" : ext
    }

    var durationText: String {
        guard duration > 0 else { return "" }
        let total = Int(duration.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
