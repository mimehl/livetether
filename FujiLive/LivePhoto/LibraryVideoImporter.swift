//
//  LibraryVideoImporter.swift
//  FujiLive
//
//  从系统相册取一段视频进来。
//
//  这里有个必须注意的点：相册交给我们的只是一个「临时借出」的文件 URL，
//  它指向别的 app 的容器，系统随时可能回收。所以导入的第一件事就是复制到
//  自己的临时目录，之后剪辑器里怎么 seek、导出都不会受影响。
//
//  复制目标刻意以 FujiLive- 开头，这样「设置 → 清理临时文件」能一并扫掉它。
//

import Foundation
import CoreTransferable
import UniformTypeIdentifiers

/// 相册里选中的一段视频
struct LibraryMovie: Transferable {

    /// 已经复制到本 app 临时目录里的源文件
    let url: URL
    /// 相册里的原始文件名，用来在剪辑器上显示
    let displayName: String

    var sizeText: String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let bytes = (attributes?[.size] as? Int64) ?? 0
        guard bytes > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static var transferRepresentation: some TransferRepresentation {
        // .movie 是所有视频类型的父类型，mov / mp4 / m4v 都走这里
        FileRepresentation(importedContentType: .movie) { received in
            let source = received.file
            let originalName = source.lastPathComponent

            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("FujiLive-Import-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            // 扩展名要保留：AVFoundation 靠它判断容器，丢了会解析失败
            let ext = source.pathExtension.isEmpty ? "mov" : source.pathExtension
            let target = directory.appendingPathComponent("source.\(ext)")

            if FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.removeItem(at: target)
            }
            try FileManager.default.copyItem(at: source, to: target)

            let attributes = try? FileManager.default.attributesOfItem(atPath: target.path)
            let bytes = (attributes?[.size] as? Int64) ?? 0
            guard bytes > 0 else {
                throw FujiError.videoUnsupported("相册给过来的文件是空的，可能还没从 iCloud 下载完。")
            }

            DebugLog.shared.add("相册导入：\(originalName) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")

            return LibraryMovie(url: target,
                                displayName: originalName.isEmpty ? "相册视频" : originalName)
        }
    }
}
