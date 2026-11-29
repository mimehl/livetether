//
//  MotionRenderer.swift
//  FujiLive
//
//  把一张静态照片渲染成一段两秒左右的 MOV，用缓慢的推拉/横移/手持微动模拟"活起来"的感觉。
//
//  为什么是合成的：富士机身不录 Live Photo，只给一张静图。
//  真 Live Photo 的"前 1.5 秒 + 后 1.5 秒"这头没有素材，
//  所以只能在静图本身做亚像素级运镜——这也是市面上同类 app 的通行做法。
//
//  第 0 帧刻意保持与静图完全一致（无位移、无缩放），
//  这样系统相册里的"封面帧"和长按后的第一帧能无缝对上。
//

import Foundation
import AVFoundation
import CoreImage
import UIKit

enum MotionStyle: String, CaseIterable, Identifiable {
    case handheld
    case push
    case pull
    case panLeft
    case panRight

    var id: String { rawValue }

    var title: String {
        switch self {
        case .handheld: return "手持微动"
        case .push:     return "缓推"
        case .pull:     return "缓拉"
        case .panLeft:  return "左横移"
        case .panRight: return "右横移"
        }
    }

    var subtitle: String {
        switch self {
        case .handheld: return "最像真 Live 图，轻微呼吸感"
        case .push:     return "画面慢慢靠近，适合人像"
        case .pull:     return "画面缓慢退开，适合风景"
        case .panLeft:  return "向右滑动视野"
        case .panRight: return "向左滑动视野"
        }
    }
}

struct MotionOptions: Equatable {
    var style: MotionStyle = .handheld
    var duration: Double = 2.0
    var fps: Int = 30
    var longEdge: CGFloat = 1440
}

final class MotionRenderer {

    /// 工作色彩空间必须是 sRGB（gamma 空间）：静帧水印是 UIKit 在 gamma 空间烘焙的，
    /// Core Image 默认在线性空间做 alpha 合成，同一个 38% 的半透明信息条
    /// 在线性空间里只相当于暗 19%，静帧和视频的水印深浅会明显不一致。
    private let context = CIContext(options: [
        .cacheIntermediates: false,
        .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
    ])

    /// - Parameter stamp: 水印。传进来就在每帧叠同一份透明层 ——
    ///   不是把水印画进源图再缩放：那样水印会跟着运镜变大变小、飘来飘去，
    ///   一看就是假的。叠在最后一层，水印才是稳稳钉在画面上的。
    /// - Parameter stampedStill: 已经烘焙好水印的静帧（与相册封面同一张图）。
    ///   传入后视频里的水印区域直接取自它，与静帧逐像素同源。
    func renderVideo(from image: CGImage,
                     options: MotionOptions,
                     identifier: String,
                     stamp: WatermarkStamp? = nil,
                     stampedStill: CGImage? = nil,
                     to url: URL) async throws {

        let source = CGSize(width: image.width, height: image.height)
        let output = Self.outputSize(for: source, longEdge: options.longEdge)
        let width = Int(output.width)
        let height = Int(output.height)

        let base = Self.normalized(CIImage(cgImage: image), to: output)

        try? FileManager.default.removeItem(at: url)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.metadata = [Self.contentIdentifierItem(identifier)]

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            // 显式声明 BT.709：部分播放器/解码器对没标色彩的视频会猜错范围
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                // 码率给足：水印是高对比文字，压狠了文字边缘会逐帧抖动（看起来水印在动）
                AVVideoAverageBitRateKey: 20_000_000,
                // GOP 拉长到 2 秒：关键帧会整体重编码文字纹理，越少越稳
                AVVideoMaxKeyFrameIntervalKey: options.fps * 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = false

        let bufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
                                                           sourcePixelBufferAttributes: bufferAttributes)

        guard writer.canAdd(input) else {
            throw FujiError.writeFailed("无法添加视频轨道")
        }
        writer.add(input)

        guard writer.startWriting() else {
            throw FujiError.writeFailed(writer.error?.localizedDescription ?? "AVAssetWriter 启动失败")
        }
        writer.startSession(atSourceTime: .zero)

        guard let pool = adaptor.pixelBufferPool else {
            writer.cancelWriting()
            throw FujiError.writeFailed("像素缓冲池不可用")
        }

        let frameCount = max(2, Int(options.duration * Double(options.fps)))
        let timeScale = CMTimeScale(options.fps)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let renderBounds = CGRect(x: 0, y: 0, width: width, height: height)

        // 水印层只画一次，之后每帧只是合成一张图 —— 比起每帧重新排版文字，
        // 这样 60 帧的耗时几乎可以忽略。
        //
        // 关键 1：先按**静帧的全分辨率**排版水印，再用 Lanczos 缩到视频尺寸。
        // 静帧上的水印就是这套字形（6240 宽烘焙），相册展示时缩放显示；
        // 如果直接在 1440 宽上重新排字，字形/字距/抗锯齿都对不上，
        // 长按播放开始和结束的瞬间水印会明显「闪一下」，看起来像水印自己在动。
        //
        // 关键 2：水印是半透明的（信息条 38% 黑/30% 白、文字 78%），
        // 底下的画面每帧都在运镜，透过水印能看到内容在动 —— 这才是
        // 「水印有 live 效果」的真正根源，码率再高也压不住。
        // 所以把「水印 + 它底下那一块画面」冻结成不透明小块，每帧盖回同一位置：
        // 水印区域全程逐像素静止，画面其余部分照常动。
        //
        // 关键 3：冻结块的像素**直接取自烘焙好的静帧**（stampedStill，即相册封面）。
        // 不要用「缩放后的透明层 + 缩放后的背景」现场合成——Lanczos 有振铃，
        // 先合成再缩放与先缩放再合成在高对比文字边缘结果不同，静帧和视频
        // 对不上。直接裁静帧再缩一次，两条路径逐像素同源。
        let overlay: CIImage? = {
            guard let stamp,
                  let full = WatermarkRenderer.layer(canvas: source, stamp: stamp)
            else { return nil }
            var layerCI = CIImage(cgImage: full)
            // output 与 source 同比例，横纵缩放系数一致
            let scale = output.width / max(source.width, 1)
            layerCI = layerCI.applyingFilter("CILanczosScaleTransform",
                                             parameters: [kCIInputScaleKey: scale])
            layerCI = layerCI.cropped(to: renderBounds)

            // 水印在视频画面里的外接矩形（透明层扫描而来）
            guard let box = Self.opaqueBounds(of: layerCI, context: context) else {
                return layerCI        // 拿不到外接矩形，退回普通透明层合成
            }

            // 冻结块 = 烘焙静帧（无运镜取景）裁到水印外接矩形，缩到视频尺寸
            let still = stampedStill ?? WatermarkRenderer.bake(into: image, stamp: stamp)
            guard let still else { return layerCI }
            let fit = max(output.width / max(CGFloat(still.width), 1),
                          output.height / max(CGFloat(still.height), 1))
            var ci = CIImage(cgImage: still)
            ci = ci.applyingFilter("CILanczosScaleTransform",
                                   parameters: [kCIInputScaleKey: fit])
            ci = ci.cropped(to: renderBounds).cropped(to: box)
            return ci
        }()

        for index in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 2_000_000)
            }

            let t = Double(index) / Double(frameCount - 1)
            let moved = frameImage(base: base,
                                   output: output,
                                   progress: t,
                                   style: options.style)
            let frame = overlay.map { $0.composited(over: moved) } ?? moved

            var pixelBuffer: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
            guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
                writer.cancelWriting()
                throw FujiError.writeFailed(String(localized: "取不到像素缓冲（\(status)）"))
            }

            context.render(frame, to: buffer, bounds: renderBounds, colorSpace: colorSpace)

            let time = CMTime(value: CMTimeValue(index), timescale: timeScale)
            if !adaptor.append(buffer, withPresentationTime: time) {
                writer.cancelWriting()
                throw FujiError.writeFailed(writer.error?.localizedDescription ?? "写入帧失败")
            }
        }

        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frameCount), timescale: timeScale))

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }

        if writer.status != .completed {
            throw FujiError.writeFailed(writer.error?.localizedDescription ?? "视频导出未完成")
        }
    }

    // MARK: - 单帧

    private func frameImage(base: CIImage,
                            output: CGSize,
                            progress t: Double,
                            style: MotionStyle) -> CIImage {

        let w = output.width
        let h = output.height
        let ease = t * t * (3 - 2 * t)          // smoothstep，起落更柔和
        let pi = Double.pi

        var scale: CGFloat
        var offset = CGPoint.zero

        switch style {
        case .push:
            scale = 1.06 + 0.07 * CGFloat(ease)
        case .pull:
            scale = 1.13 - 0.07 * CGFloat(ease)
        case .panLeft:
            scale = 1.10
            offset.x = 0.016 * w * CGFloat(ease)
        case .panRight:
            scale = 1.10
            offset.x = -0.016 * w * CGFloat(ease)
        case .handheld:
            // 两组不同频率的正弦叠加，避免看出规律
            scale = 1.06 + 0.005 * CGFloat(sin(2 * pi * t * 1.6))
            offset.x = 0.008 * w * CGFloat(sin(2 * pi * t * 0.9))
            offset.y = 0.006 * h * CGFloat(sin(2 * pi * t * 1.3 + 1.1))
        }

        let cropWidth = w / scale
        let cropHeight = h / scale

        var rect = CGRect(x: (w - cropWidth) / 2 + offset.x,
                          y: (h - cropHeight) / 2 + offset.y,
                          width: cropWidth,
                          height: cropHeight)
        rect.origin.x = min(max(rect.origin.x, 0), w - cropWidth)
        rect.origin.y = min(max(rect.origin.y, 0), h - cropHeight)

        let transform = CGAffineTransform(translationX: -rect.origin.x, y: -rect.origin.y)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))

        return base.cropped(to: rect).transformed(by: transform)
    }

    // MARK: - 工具

    /// 透明层里非透明像素的外接矩形（视频坐标系，原点左下）。
    /// 水印图是「大面积全透明背景 + 局部笔画」，逐像素扫 alpha 就够快（视频分辨率）。
    /// 拿不到位图或格式不符时返回 nil，调用方退回纯透明层合成。
    private static func opaqueBounds(of image: CIImage, context: CIContext) -> CGRect? {
        guard let cg = context.createCGImage(image, from: image.extent),
              cg.bitsPerPixel == 32,
              let data = cg.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return nil }

        let w = cg.width
        let h = cg.height
        let bpr = cg.bytesPerRow
        let bpp = cg.bitsPerPixel / 8
        // RGBA / BGRA 都是小端 4 字节/像素，alpha 固定在第 4 字节
        let alphaOffset = 3

        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            let row = bytes + y * bpr
            for x in 0..<w {
                if row[x * bpp + alphaOffset] > 4 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX else { return nil }

        // 外扩 2px，把抗锯齿边缘也盖进冻结块里
        let pad: CGFloat = 2
        let rect = CGRect(x: CGFloat(minX) - pad,
                          y: CGFloat(h - 1 - maxY) - pad,
                          width: CGFloat(maxX - minX + 1) + pad * 2,
                          height: CGFloat(maxY - minY + 1) + pad * 2)
        return rect.intersection(image.extent)
    }

    static func outputSize(for source: CGSize, longEdge: CGFloat) -> CGSize {
        let ratio = min(1, longEdge / max(source.width, source.height))
        var w = (source.width * ratio).rounded()
        var h = (source.height * ratio).rounded()
        if Int(w) % 2 != 0 { w -= 1 }           // H.264 要求偶数尺寸
        if Int(h) % 2 != 0 { h -= 1 }
        return CGSize(width: max(w, 16), height: max(h, 16))
    }

    static func normalized(_ image: CIImage, to size: CGSize) -> CIImage {
        let extent = image.extent
        let moved = image.transformed(by: CGAffineTransform(translationX: -extent.origin.x,
                                                            y: -extent.origin.y))
        let sx = size.width / moved.extent.width
        let sy = size.height / moved.extent.height
        return moved.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
    }

    /// Live Photo 的配对关键：视频里必须写入 com.apple.quicktime.content.identifier
    private static func contentIdentifierItem(_ identifier: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.keySpace = AVMetadataKeySpace.quickTimeMetadata
        item.key = "com.apple.quicktime.content.identifier" as NSString
        item.value = identifier as NSString
        item.dataType = "com.apple.metadata.datatype.UTF-8"
        return item
    }
}
