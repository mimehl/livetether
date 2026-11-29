//
//  AppDataManager.swift
//  FujiLive
//
//  「清空数据 / 恢复默认」的集中入口。
//
//  分成两级，界面必须讲清楚差别：
//
//    恢复默认设置  —— 只清 UserDefaults（预设、水印、视频参数、开关），
//                    不动任何文件，也不动相册。
//
//    清除本地数据  —— 在上一级基础上，再删 App 沙盒里的所有素材：
//                    RAF 归档、直出留底的原始 JPEG、分享缓存、日志、临时文件。
//
//  ⚠️ 两者都**不删系统相册里的照片**。相册是用户的东西，
//  删它需要额外的相册写权限和逐张确认，App 没理由碰。
//

import Foundation

enum AppDataManager {

    /// App 自己用的 UserDefaults 前缀。删之前按前缀扫，未来新增的键也覆盖得到。
    private static let keyPrefix = "fujilive."

    // MARK: - 恢复默认设置

    /// 清掉所有偏好设置。调用方负责把内存里的 @Published 状态同步回默认值。
    static func resetSettings() {
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(keyPrefix) {
            defaults.removeObject(forKey: key)
        }
        defaults.synchronize()
        DebugLog.shared.add("已恢复默认设置（清空 \(keyPrefix)* 偏好）")
    }

    // MARK: - 本地文件

    /// App 沙盒里可清理的几个目录，附带给人看的名字。
    static var storageBreakdown: [(name: String, url: URL, bytes: Int64)] {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]

        var out: [(String, URL, Int64)] = []
        let rafDir = docs.appendingPathComponent("RAW", isDirectory: true)
        out.append(("RAW 归档", rafDir, size(of: rafDir)))

        let developDir = docs.appendingPathComponent("Develop", isDirectory: true)
        out.append(("直出记录", developDir, size(of: developDir)))

        let originalsDir = docs.appendingPathComponent("Originals", isDirectory: true)
        out.append(("留底原图", originalsDir, size(of: originalsDir)))

        let shareDir = caches.appendingPathComponent("FujiLiveShare", isDirectory: true)
        out.append(("分享缓存", shareDir, size(of: shareDir)))

        let logURL = docs.appendingPathComponent("fujilive.log")
        out.append(("调试日志", logURL, size(of: logURL)))

        return out
    }

    static var totalBytes: Int64 {
        storageBreakdown.reduce(0) { $0 + $1.bytes }
    }

    static var totalText: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }

    /// 删掉上面列出的所有本地素材（不含相册）。
    /// - Returns: 释放的字节数
    @discardableResult
    static func clearLocalFiles() -> Int64 {
        let fm = FileManager.default
        let released = totalBytes

        for item in storageBreakdown {
            guard fm.fileExists(atPath: item.url.path) else { continue }
            try? fm.removeItem(at: item.url)
        }

        // 临时目录里以 FujiLive- 开头的中间产物（导入/打包时的目录）
        let tmp = fm.temporaryDirectory
        if let items = try? fm.contentsOfDirectory(at: tmp,
                                                   includingPropertiesForKeys: nil,
                                                   options: [.skipsHiddenFiles]) {
            for url in items where url.lastPathComponent.hasPrefix("FujiLive-") {
                try? fm.removeItem(at: url)
            }
        }

        DebugLog.shared.add("已清除本地数据，释放 \(ByteCountFormatter.string(fromByteCount: released, countStyle: .file))")
        return released
    }

    // MARK: - 目录大小

    private static func size(of url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }

        // 单文件
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let type = attrs[.type] as? FileAttributeType,
           type == .typeRegular {
            return (attrs[.size] as? Int64) ?? 0
        }

        // 目录：递归累加
        guard let e = fm.enumerator(at: url,
                                    includingPropertiesForKeys: [.fileSizeKey],
                                    options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in e {
            if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
               let bytes = values.fileSize {
                total += Int64(bytes)
            }
        }
        return total
    }
}