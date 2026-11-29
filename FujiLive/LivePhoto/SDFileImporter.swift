//
//  SDFileImporter.swift
//  FujiLive
//
//  从「文件」App 导入素材。插读卡器时 SD 卡就出现在「文件 → 位置」里，
//  U 盘、iCloud Drive、外接硬盘走的是同一个入口。
//
//  和 PhotosPicker 那条路的三个区别，每个都得单独处理：
//
//    1. 文件 URL 是 security-scoped。不调 startAccessingSecurityScopedResource()
//       就直接读，拿到的会是「无权访问」，而 UI 上看起来只是文件不存在。
//    2. 一次可以选多个。SD 卡导入的典型场景是「这半天的照片全要」，
//       所以逐张处理、单张失败不能中断整批。
//    3. 卡里一定有 RAW。RAW 现在也能用——不解马赛克，取文件里内嵌的
//       全分辨率 JPEG（见 RAWPreview.swift）。所以要单独分出来，
//       走「解析内嵌预览」而不是「直接解码整份文件」。
//

import Foundation
import UniformTypeIdentifiers

// MARK: - 已落地的单个文件

struct StagedFile {

    enum Kind {
        case photo
        case video
        case raw
        case unsupported

        var label: String {
            switch self {
            case .photo:       return "照片"
            case .video:       return "视频"
            case .raw:         return "RAW"
            case .unsupported: return "不支持"
            }
        }
    }

    /// 已经复制到本 app 临时目录的路径
    let url: URL
    /// 原始文件名，用来在提示和剪辑器里显示
    let name: String
    let kind: Kind
    let byteSize: Int64

    /// 每个文件独占一个目录，删的时候不会误伤同批次的其他文件
    var directory: URL { url.deletingLastPathComponent() }

    var sizeText: String {
        guard byteSize > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }
}

// MARK: - 导入器

enum SDFileImporter {

    /// 给 fileImporter 用的可选类型。
    /// 没有放 .data —— 那等于放开所有文件，用户会在里面翻半天。
    static let allowedTypes: [UTType] = [.movie, .image, .rawImage]

    private static let videoExtensions: Set<String> = ["mov", "mp4", "m4v", "qt"]
    private static let rawExtensions: Set<String> = [
        "raf", "dng", "arw", "cr2", "cr3", "nef", "orf", "rw2", "pef", "srw", "x3f"
    ]

    /// 把选中的文件逐个复制到临时目录。只要有一个读不了就整体失败，
    /// 因为半批数据没有使用价值，还会让用户以为「部分成功」。
    static func stage(_ urls: [URL]) throws -> [StagedFile] {
        var result: [StagedFile] = []

        for url in urls {
            // SD 卡上的文件位于别的容器，必须显式申请访问权限
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            let name = url.lastPathComponent.isEmpty ? "未命名文件" : url.lastPathComponent
            let kind = classify(url)

            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("FujiLive-File-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let target = directory.appendingPathComponent(name)

            do {
                try coordinatedCopy(from: url, to: target)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw FujiError.fileImportFailed("\(name)（\(error.localizedDescription)）")
            }

            let attributes = try? FileManager.default.attributesOfItem(atPath: target.path)
            let bytes = (attributes?[.size] as? Int64) ?? 0

            let file = StagedFile(url: target, name: name, kind: kind, byteSize: bytes)
            DebugLog.shared.add("文件导入：\(name) · \(kind.label) · \(file.sizeText)")
            result.append(file)
        }

        return result
    }

    // MARK: - 复制

    /// 走 NSFileCoordinator 而不是直接 copyItem：
    /// iCloud Drive / 文件 App 里的条目可能还没真正下载到本机，
    /// 直接复制会拿到「文件不存在」，而协调读取会先把内容取下来。
    private static func coordinatedCopy(from source: URL, to target: URL) throws {
        var coordinatorError: NSError?
        var copyError: Error?

        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinatorError) { readable in
            do {
                if FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.removeItem(at: target)
                }
                try FileManager.default.copyItem(at: readable, to: target)
            } catch {
                copyError = error
            }
        }

        if let coordinatorError = coordinatorError { throw coordinatorError }
        if let copyError = copyError { throw copyError }
    }

    // MARK: - 类型判定

    /// 先按扩展名判 RAW，再看 UTI。
    /// 顺序不能反：RAF 在系统里可能被归到 image 下，
    /// 先问 UTI 的话会把 RAW 当成普通照片送进解码器。
    private static func classify(_ url: URL) -> StagedFile.Kind {
        let ext = url.pathExtension.lowercased()

        if rawExtensions.contains(ext) { return .raw }
        if videoExtensions.contains(ext) { return .video }

        guard let type = UTType(filenameExtension: ext) else { return .unsupported }
        if type.conforms(to: .movie) { return .video }
        if type.conforms(to: .image) { return .photo }
        return .unsupported
    }
}
