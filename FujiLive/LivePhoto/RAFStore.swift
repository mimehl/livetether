//
//  RAFStore.swift
//  FujiLive
//
//  「纯净原片」模式下，相机拍的 RAF 原件在 App 里的落点。
//
//  为什么必须留一份：iOS 18 只认 X-M5 的「未压缩 RAW」，机身一旦开了
//  LOSSLESS / LOSSY 压缩，系统相册会直接拒收 .RAF。用户选纯净原图，
//  要的是拿原文件去电脑上后期 —— 相册收不收，原件都不能丢，
//  而且必须能一键导出（文件 App / 隔空投送 / 存到「文件」）。
//
//  这里的写法是「原样 write」，不做任何解码、改名之外的加工：
//  不抽内嵌 JPEG、不重编码、不封装。文件名保持相机给的 .RAF。
//

import Foundation

struct RAFFile: Identifiable {
    let url: URL
    let name: String
    let bytes: Int64
    let at: Date

    var id: String { name }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

enum RAFStore {

    /// 一张 RAF 40–60 MB。上限从 10 提到 40：现在 RAF 是「后期换模拟」的原料，
    /// 拍一次外拍很容易超过 10 张，自动删掉太可惜。
    /// 仍然自动按时间淘汰最旧的，避免无限膨胀；用户也可以手动删。
    static let keepLimit = 40

    static var directory: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RAW", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 原样写入一份 RAF，返回归档后的 URL —— 相册和导出都从它读。
    ///
    /// 相机连拍时会复用同一个文件名（DSCF0001.RAF），同名不能覆盖，
    /// 自动加 -2 / -3 后缀；但**不做 stem 去重**，免得把连拍误杀。
    static func archive(_ data: Data, name: String) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(uniqueName(for: name))
        try data.write(to: url, options: .atomic)
        prune(keep: keepLimit)
        DebugLog.shared.add("RAF 原件归档 \(url.lastPathComponent) · \(data.count)B · 未转 JPEG")
        return url
    }

    private static func uniqueName(for name: String) -> String {
        let fm = FileManager.default
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        let suffix = ext.isEmpty ? "RAF" : ext
        let base = stem.isEmpty ? "FUJI_\(Int(Date().timeIntervalSince1970))" : stem
        var candidate = "\(base).\(suffix)"
        var n = 2
        while fm.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
            candidate = "\(base)-\(n).\(suffix)"
            n += 1
        }
        return candidate
    }

    /// 最近归档的原件，新的在前。设置页的「RAF 原件」列表用。
    static func recent() -> [RAFFile] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return items
            .filter { RAWPreview.isRawName($0.lastPathComponent) }
            .compactMap { url -> RAFFile? in
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                return RAFFile(url: url,
                               name: url.lastPathComponent,
                               bytes: Int64(values?.fileSize ?? 0),
                               at: values?.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.at > $1.at }
    }

    /// 删掉单张。相册里已经存进去的成片不受影响。
    static func delete(_ file: RAFFile) {
        try? FileManager.default.removeItem(at: file.url)
        DebugLog.shared.add("RAF 归档删除：\(file.name)")
    }

    /// 归档占用的总字节数（设置/图库里显示用）
    static func totalBytes() -> Int64 {
        recent().reduce(0) { $0 + $1.bytes }
    }

    /// 用户主动清空归档。相册里已经存进去的那些不受影响。
    static func clear() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: directory,
                                                       includingPropertiesForKeys: nil,
                                                       options: [.skipsHiddenFiles]) else { return }
        for url in items { try? fm.removeItem(at: url) }
    }

    private static func prune(keep: Int) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        guard items.count > keep else { return }

        let sorted = items.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        for url in sorted.dropFirst(keep) { try? fm.removeItem(at: url) }
    }
}
