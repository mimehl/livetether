//
//  LivePhotoBuilder.swift
//  FujiLive
//
//  Live Photo 的物理结构其实很简单，就一对文件：
//
//    照片（HEIC/JPEG）里写入 EXIF 的 MakerApple[17] = <UUID>
//    视频（MOV）里写入 metadata  com.apple.quicktime.content.identifier = <同一个 UUID>
//
//  系统相册看到两个文件的 UUID 对得上，就把它当成一张 Live 图。
//  所以这里做三件事：写带标记的静图 → 渲染带标记的 MOV → 一起交给相册。
//

import Foundation
import UIKit
import ImageIO
import UniformTypeIdentifiers

struct LivePhotoArtifact {
    let photoURL: URL
    let videoURL: URL
    let identifier: String
    let pixelSize: CGSize

    var directory: URL { photoURL.deletingLastPathComponent() }

    var diskSize: Int64 {
        var total: Int64 = 0
        for url in [photoURL, videoURL] {
            if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64 {
                total += size
            }
        }
        return total
    }

    var diskSizeText: String {
        ByteCountFormatter.string(fromByteCount: diskSize, countStyle: .file)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }
}

final class LivePhotoBuilder {

    private let renderer = MotionRenderer()

    func build(from imageData: Data,
               options: MotionOptions,
               watermark: WatermarkSettings? = nil,
               progress: ((String) -> Void)? = nil) async throws -> LivePhotoArtifact {

        progress?("解码照片")

        guard let uiImage = UIImage(data: imageData),
              let source = Self.uprightCGImage(from: uiImage) else {
            throw FujiError.imageDecodeFailed
        }

        // 水印要同时落在静帧和视频上，而且必须长得一模一样。
        // 关键在「按比例」：静帧 6240 宽、视频 1440 宽，字号边距都按宽度取百分比，
        // 缩到同一屏幕上看就是同一个水印。
        var stamp: WatermarkStamp?
        if let settings = watermark, settings.enabled, settings.hasAnyContent {
            var effective = settings
            if !effective.style.keepsCanvas {
                // Live 图要求静帧与视频像素尺寸一致，加边框的版式进不来
                effective.style = .bar
                DebugLog.shared.add("水印：\(settings.style.title)会改变画布，Live 图自动降级为信息条")
            }
            stamp = WatermarkRenderer.stamp(settings: effective,
                                            meta: PhotoMeta.read(from: imageData),
                                            sampling: source)
        }

        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FujiLive-\(identifier)", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        progress?(stamp == nil ? "写入静态帧" : "写入静态帧（含水印）")
        // 静帧把水印烘进像素：相册封面就是这张，系统不会帮我们叠任何东西
        let stillImage = stamp.flatMap { WatermarkRenderer.bake(into: source, stamp: $0) } ?? source
        let photoURL = try Self.writeStill(stillImage, identifier: identifier, into: directory)

        progress?("渲染动态片段")
        let videoURL = directory.appendingPathComponent("motion.mov")
        // 视频这边传的是**没打过水印**的源图，水印由渲染器逐帧叠加；
        // 同时把烘焙好的静帧传过去，视频水印区域直接取自静帧（逐像素同源）
        try await renderer.renderVideo(from: source,
                                       options: options,
                                       identifier: identifier,
                                       stamp: stamp,
                                       stampedStill: stamp != nil ? stillImage : nil,
                                       to: videoURL)

        progress?("打包 Live 图")

        return LivePhotoArtifact(photoURL: photoURL,
                                 videoURL: videoURL,
                                 identifier: identifier,
                                 pixelSize: CGSize(width: stillImage.width, height: stillImage.height))
    }

    // MARK: - 静图

    /// 写一张带 Live Photo 配对标记（MakerApple[17]）的静图。
    /// 视频转 Live 图的流程也复用它，保证两条路径产出的标记完全一致。
    static func writeStill(_ cgImage: CGImage,
                           identifier: String,
                           into directory: URL,
                           baseName: String = "still") throws -> URL {

        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.95,
            // Live Photo 的配对标记
            kCGImagePropertyMakerAppleDictionary: ["17": identifier] as CFDictionary
        ]

        // 优先 HEIC（体积小、和 iPhone 原生 Live 图一致）
        let heicURL = directory.appendingPathComponent("\(baseName).heic")
        if let destination = CGImageDestinationCreateWithURL(heicURL as CFURL,
                                                            UTType.heic.identifier as CFString,
                                                            1,
                                                            nil) {
            CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
            if CGImageDestinationFinalize(destination) {
                return heicURL
            }
        }

        // 某些设备（旧模拟器）不支持 HEIC 编码，退回 JPEG
        let jpegURL = directory.appendingPathComponent("\(baseName).jpg")
        guard let destination = CGImageDestinationCreateWithURL(jpegURL as CFURL,
                                                               UTType.jpeg.identifier as CFString,
                                                               1,
                                                               nil) else {
            throw FujiError.writeFailed("无法创建图片写入目标")
        }
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw FujiError.writeFailed("静态帧写入失败")
        }
        return jpegURL
    }

    // MARK: - 方向

    /// UIImage 带着 EXIF 方向，直接拿去渲染会转错。这里按像素重绘成正向。
    static func uprightCGImage(from image: UIImage) -> CGImage? {
        guard let cgImage = image.cgImage else { return nil }

        let orientation = image.imageOrientation
        if orientation == .up { return cgImage }

        let swapsDimensions: Bool
        switch orientation {
        case .left, .leftMirrored, .right, .rightMirrored:
            swapsDimensions = true
        default:
            swapsDimensions = false
        }

        let outputSize = swapsDimensions
            ? CGSize(width: cgImage.height, height: cgImage.width)
            : CGSize(width: cgImage.width, height: cgImage.height)

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: outputSize, format: format)
        let oriented = UIImage(cgImage: cgImage, scale: 1, orientation: orientation)
        let redrawn = renderer.image { _ in
            oriented.draw(in: CGRect(origin: .zero, size: outputSize))
        }
        return redrawn.cgImage
    }
}
