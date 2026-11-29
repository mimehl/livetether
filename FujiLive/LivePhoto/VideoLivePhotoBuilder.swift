//
//  VideoLivePhotoBuilder.swift
//  FujiLive
//
//  把一段视频变成 Live 图。
//
//  和「单张照片 + 运镜」那条路径不同，这里的动态是视频里真实存在的画面，
//  所以要做三件事：
//
//    1. 在用户指定的时间点截一帧 → 写成带 MakerApple[17] 的静图（封面）
//    2. 把用户选的 2–3 秒区间裁出来 → 导出成 MOV，写入同一个 content.identifier
//    3. 交给相册时仍然用 .photo + .pairedVideo 一次性提交
//
//  注意时长必须夹在 2–3 秒：超过 3 秒 iOS 不会把它当 Live 图，长按只会得到一段视频。
//

import Foundation
import AVFoundation
import UIKit

// MARK: - 编辑参数

struct VideoEditOptions {
    /// 封面帧在源视频中的时间（秒，绝对时间）
    var coverTime: Double
    /// 片段起点（秒，绝对时间）
    var segmentStart: Double
    /// 片段时长（秒），会被夹到 2–3
    var segmentDuration: Double

    static let minDuration: Double = 2.0
    static let maxDuration: Double = 3.0

    /// 夹到合法区间，并对齐到源视频范围
    func sanitized(duration total: Double) -> VideoEditOptions {
        var copy = self
        copy.segmentDuration = min(max(segmentDuration, Self.minDuration), Self.maxDuration)
        if total > 0 {
            copy.segmentDuration = min(copy.segmentDuration, total)
            copy.segmentStart = min(max(segmentStart, 0), max(total - copy.segmentDuration, 0))
        } else {
            copy.segmentStart = max(segmentStart, 0)
        }
        copy.coverTime = min(max(coverTime, 0), max(total, 0))
        return copy
    }
}

// MARK: - 拼接素材

/// 拼接 Live 图的一段素材：哪个文件、从几秒开始、截多长。
struct StitchClipSource {
    let url: URL
    let start: Double
    let duration: Double
}

// MARK: - 分屏排版

/// 拼接分屏的排版结果：行列数 + 每行高度（相对画布宽度的比例）。
///
/// 关键点：画布比例由**各段画面自身的比例**算出来，而不是沿用第一段的画幅。
/// 垂直拼接（双拼/三拼）时两段横画面竖着叠，画布就会变成一个接近方形/竖的构图；
/// 两段竖画面叠起来画布就更竖。这样既不会出现「横画布里两条细横条」，
/// 也不会把画面裁得只剩中间一条。
struct StitchLayout: Equatable {

    let rows: Int
    let cols: Int
    /// 每行高度 / 画布宽度
    let rowRatios: [CGFloat]

    /// 画布 宽/高（给 SwiftUI 预览用）
    var canvasAspect: CGFloat {
        1 / max(rowRatios.reduce(0, +), 0.0001)
    }

    /// - Parameter aspects: 各段画面摆正后的 宽/高，顺序 = 显示顺序（从上到下；田字格为左上→右下）
    init(aspects: [CGFloat]) {
        let count = max(aspects.count, 1)
        let rows: Int
        let cols: Int
        switch count {
        case 1: rows = 1; cols = 1   // 防御分支：拼接入口已拦住单段，正常不会走到
        case 2: rows = 2; cols = 1   // 双拼：上下
        case 3: rows = 3; cols = 1   // 三拼：上中下
        default: rows = 2; cols = 2  // 四拼：田字格
        }
        self.rows = rows
        self.cols = cols

        // 一格占画布宽度的比例；行高取该行最高的一格。
        // ⚠️ 初值必须是接近 0 的下限而不是 cellWidth：
        // 行高完全由该行画面的比例决定，横画面的一行就该比画布宽度矮。
        let cellWidth = 1 / CGFloat(cols)
        var ratios: [CGFloat] = []
        for row in 0..<rows {
            var height: CGFloat = 0.05
            for col in 0..<cols {
                let index = row * cols + col
                guard index < aspects.count else { continue }
                let aspect = max(aspects[index], 0.05)
                height = max(height, cellWidth / aspect)
            }
            ratios.append(height)
        }
        self.rowRatios = ratios
    }
}

// MARK: - 取帧

/// 编辑器要反复取帧（拖动滑块、生成胶片条），
/// 所以把 AVAssetImageGenerator 缓存住，避免每帧都重新解析视频。
///
/// 这里刻意分成两个 generator：大预览和胶片条尺寸不同，
/// 共用一个就要在调用时改 maximumSize，两边同时取帧会互相踩配置。
final class VideoFrameExtractor {

    let url: URL
    private let asset: AVURLAsset
    private let previewGenerator: AVAssetImageGenerator
    private let thumbGenerator: AVAssetImageGenerator
    private(set) var duration: Double = 0

    private init(url: URL,
                 asset: AVURLAsset,
                 preview: AVAssetImageGenerator,
                 thumb: AVAssetImageGenerator) {
        self.url = url
        self.asset = asset
        self.previewGenerator = preview
        self.thumbGenerator = thumb
    }

    static func make(url: URL) async throws -> VideoFrameExtractor {
        let asset = AVURLAsset(url: url)
        let seconds: Double
        do {
            seconds = try await asset.load(.duration).seconds
        } catch {
            // 损坏/不支持的文件在 load(.duration) 就会抛 AVFoundation 原始错误，
            // 这里统一映射成用户可读的 videoUnsupported。
            throw FujiError.videoUnsupported("这段视频打不开，文件可能损坏或格式不支持。")
        }
        guard seconds.isFinite, seconds > 0 else {
            throw FujiError.videoUnsupported("读不出这段视频的时长，文件可能损坏。")
        }

        func makeGenerator(maxSize: CGFloat) -> AVAssetImageGenerator {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            // 允许一点点容差，否则解码器要精确 seek 到非关键帧，拖滑块会卡
            generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
            generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
            generator.maximumSize = CGSize(width: maxSize, height: maxSize)
            return generator
        }

        let extractor = VideoFrameExtractor(url: url,
                                            asset: asset,
                                            preview: makeGenerator(maxSize: 1080),
                                            thumb: makeGenerator(maxSize: 240))
        extractor.duration = seconds
        return extractor
    }

    private func image(at seconds: Double, using generator: AVAssetImageGenerator) async throws -> CGImage {
        let time = CMTime(seconds: min(max(seconds, 0), max(duration - 0.02, 0)),
                          preferredTimescale: 600)
        do {
            return try await generator.image(at: time).image
        } catch {
            throw FujiError.videoUnsupported(String(localized: "取帧失败：\(error.localizedDescription)"))
        }
    }

    /// 大图预览用的封面帧
    func previewFrame(at seconds: Double) async throws -> CGImage {
        try await image(at: seconds, using: previewGenerator)
    }

    /// 按区间均匀取 count 帧，用于胶片条预览
    func filmstrip(from start: Double, duration span: Double, count: Int) async -> [CGImage] {
        var frames: [CGImage] = []
        guard span > 0, count > 0 else { return frames }
        for index in 0..<count {
            let ratio = count == 1 ? 0 : Double(index) / Double(count - 1)
            let time = start + span * ratio
            if let image = try? await image(at: time, using: thumbGenerator) {
                frames.append(image)
            }
        }
        return frames
    }
}

// MARK: - 合成

final class VideoLivePhotoBuilder {

    func build(from videoURL: URL,
               options rawOptions: VideoEditOptions,
               progress: ((String) -> Void)? = nil) async throws -> LivePhotoArtifact {

        let asset = AVURLAsset(url: videoURL)
        let totalDuration: Double
        do {
            totalDuration = try await asset.load(.duration).seconds
        } catch {
            throw FujiError.videoUnsupported("这段视频打不开，文件可能损坏或格式不支持。")
        }
        guard totalDuration > 0 else {
            throw FujiError.videoUnsupported("这段视频时长为 0，无法处理。")
        }
        let options = rawOptions.sanitized(duration: totalDuration)

        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FujiLive-\(identifier)", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // 1. 封面帧：直接从源视频截，和视频里那一帧完全一致
        progress?("截取封面帧")
        // 封面落在「最后一帧」时，按 duration 去 seek 会拿不到画面（文件里没有那个时间点），
        // 所以留 0.05 秒余量。25/30fps 下不到两帧，肉眼分不出来。
        let safeCover = min(max(options.coverTime, 0), max(totalDuration - 0.05, 0))
        let coverTime = CMTime(seconds: safeCover, preferredTimescale: 600)
        let coverImage: CGImage
        do {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            // 封面要精确，不给容差
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            coverImage = try await generator.image(at: coverTime).image
        } catch {
            throw FujiError.videoUnsupported(String(localized: "截取封面帧失败：\(error.localizedDescription)"))
        }

        // 2. 裁出所选片段
        progress?("裁切片段")
        // 「从结尾往前截」的终点正好等于时长，浮点误差会让区间比素材长几个纳秒，
        // insertTimeRange 就会抛错。这里按素材实际长度再收一次口。
        let availableSpan = max(totalDuration - options.segmentStart, 0)
        let span = min(options.segmentDuration, availableSpan)
        guard span > 0 else {
            throw FujiError.videoUnsupported("截出来的片段长度是 0，换个位置再试。")
        }
        let composition = try await makeComposition(from: asset,
                                                    start: options.segmentStart,
                                                    duration: span)

        // 2.5 摆正：把 preferredTransform 烘进像素，导出的视频本身就是正的
        //     （竖拍素材的像素是横向存的，只靠轨道旋转标记的话，静帧是竖的、
        //      有些播放器不看这个标记就会把画面横过来 —— 比例看着就不对了）
        progress?("摆正画面")
        let videoComposition = try await uprightComposition(source: asset,
                                                            composition: composition,
                                                            duration: span)
        let renderSize = videoComposition.renderSize
        // 静帧和视频必须逐像素同尺寸，否则相册里长按播放会跳一下
        let finalCover: CGImage
        if CGSize(width: coverImage.width, height: coverImage.height) == renderSize {
            finalCover = coverImage
        } else {
            finalCover = Self.filled(coverImage, into: renderSize)
        }

        progress?("写入封面")
        let photoURL = try LivePhotoBuilder.writeStill(finalCover, identifier: identifier, into: directory)

        // 3. 导出并打上 content identifier
        progress?("导出动态片段")
        let videoOut = directory.appendingPathComponent("motion.mov")
        try await export(composition: composition,
                         identifier: identifier,
                         videoComposition: videoComposition,
                         stillTime: options.coverTime - options.segmentStart,
                         to: videoOut)

        progress?("打包 Live 图")

        return LivePhotoArtifact(photoURL: photoURL,
                                 videoURL: videoOut,
                                 identifier: identifier,
                                 pixelSize: renderSize)
    }

    // MARK: - 多段拼接（分屏合拍）
    //
    //  对标大疆 Pocket / Mimo 的分屏合拍：所有片段**同时播放**，画面按格子叠在同一个画布上 ——
    //    双拼 = 上下两格；三拼 = 上中下三格；四拼 = 田字格。
    //    ⚠️ 至少 2 段：单段就是全屏一格，等于普通「视频转 Live」，由 build(from:options:) 负责，
    //       这里直接拒绝（防呆，避免用户在拼接里只放一段还以为是横竖设置错了）。
    //  画布比例由各段画面自适应（垂直拼接 → 竖画幅），每段按原比例铺满自己的格子。
    //  每段各有自己的起点，时长由编辑器统一同步（同时播放自然共用一个时长）。
    //
    //  实现：每段一条视频轨（都从 0 开始插片段），用 AVMutableVideoComposition 的
    //  layerInstruction 逐段定位（先按 preferredTransform 转正 → 缩放 → 平移进格子），
    //  横竖混排、分辨率不同都能对齐。音频：有音轨的段各占一条音轨同时混音。
    //
    //  封面 = 各段起点那一帧按同样布局用 CoreGraphics 合成，与视频首帧逐像素一致 ——
    //  Live 图的静帧和动图必须同比例，否则相册里长按播放会突然变形。

    func buildStitched(clips: [StitchClipSource],
                       coverClipIndex: Int,
                       progress: ((String) -> Void)? = nil) async throws -> LivePhotoArtifact {

        // 防呆：拼接至少 2 段。只有 1 段时画面就是全屏单格，
        // 和普通「视频转 Live」没区别，走那边（build(from:options:)）才对。
        guard clips.count >= 2 else {
            throw FujiError.videoUnsupported("拼接至少要 2 段视频。单个视频请用「视频转 Live」。")
        }
        guard clips.count <= 4 else {
            throw FujiError.videoUnsupported(String(localized: "拼接最多 4 段视频，当前 \(clips.count) 段。"))
        }
        // 分屏是同时播放，成片时长 = 最长那段；UI 已把各段时长同步成一致
        let playSpan = clips.map(\.duration).max() ?? 0
        guard playSpan >= VideoEditOptions.minDuration - 0.05,
              playSpan <= VideoEditOptions.maxDuration + 0.05 else {
            throw FujiError.videoUnsupported(String(format: "拼接时长 %.1f 秒必须在 2–3 秒内。", playSpan))
        }

        // 1. 逐段解析
        progress?(String(localized: "解析 \(clips.count) 段视频"))
        struct Source {
            let asset: AVURLAsset
            let videoTrack: AVAssetTrack
            let audioTrack: AVAssetTrack?
            let naturalSize: CGSize
            let transform: CGAffineTransform
            let start: Double
            let duration: Double
        }
        var sources: [Source] = []

        for (index, clip) in clips.enumerated() {
            let asset = AVURLAsset(url: clip.url)
            let duration: Double
            do {
                duration = try await asset.load(.duration).seconds
            } catch {
                throw FujiError.videoUnsupported(String(localized: "第 \(index + 1) 段视频打不开，文件可能损坏或格式不支持。"))
            }
            guard duration > 0 else {
                throw FujiError.videoUnsupported(String(localized: "第 \(index + 1) 段视频时长为 0，文件可能损坏。"))
            }
            guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
                throw FujiError.videoUnsupported(String(localized: "第 \(index + 1) 段视频里没有画面轨。"))
            }

            let start = min(max(clip.start, 0), max(duration - clip.duration, 0))
            let span = min(clip.duration, max(duration - start, 0))
            guard span > 0.3 else {
                throw FujiError.videoUnsupported(String(localized: "第 \(index + 1) 段能截的画面太短，换个起点或换一段。"))
            }

            sources.append(Source(asset: asset,
                                  videoTrack: videoTrack,
                                  audioTrack: try await asset.loadTracks(withMediaType: .audio).first,
                                  naturalSize: try await videoTrack.load(.naturalSize),
                                  transform: try await videoTrack.load(.preferredTransform),
                                  start: start,
                                  duration: span))
        }

        // 2. 自适应画布：比例由各段画面自己算（见 StitchLayout），
        //    垂直拼接不再沿用第一段的横画幅 —— 两段横画面竖叠 → 画布变方/竖。
        //    每段在自己那一格里按原比例铺满宽度，只有同一行里比例不一致时才居中裁切。
        progress?("规划分屏画布")
        let displays = sources.map { Self.displaySize($0.naturalSize, $0.transform) }
        let aspects = displays.map { max($0.width, 1) / max($0.height, 1) }
        let layout = StitchLayout(aspects: aspects)
        let baseWidth = max(displays.map(\.width).max() ?? 1080, 16)

        let totalRatio = max(layout.rowRatios.reduce(0, +), 0.0001)
        // 画布 = 宽度 × 各行高度之和；长边封顶 3840
        var canvasW = Self.even(baseWidth)
        var canvasH = Self.even(baseWidth * totalRatio)
        let downscale = min(CGFloat(1),
                            CGFloat(3840) / canvasW,
                            CGFloat(3840) / canvasH)
        canvasW = max(Self.even(canvasW * downscale), 16)
        canvasH = max(Self.even(canvasH * downscale), 16)
        let renderSize = CGSize(width: canvasW, height: canvasH)
        let cellW = canvasW / CGFloat(layout.cols)

        // 每行的 y 与高度（顶部为 0，和 SwiftUI 预览一致；给视频层用时再翻成左下原点）
        var rowHs: [CGFloat] = []
        var rowYs: [CGFloat] = []
        var cursor: CGFloat = 0
        for ratio in layout.rowRatios {
            rowYs.append(cursor)
            let h = canvasH * ratio / totalRatio
            rowHs.append(h)
            cursor += h
        }

        // 一格画面在画布里的矩形（顶部原点坐标）：等比铺满、居中
        func cellRect(_ index: Int) -> CGRect {
            let row = min(index / layout.cols, layout.rows - 1)
            let display = displays[index]
            let scale = max(cellW / max(display.width, 1),
                            rowHs[row] / max(display.height, 1))
            let drawW = display.width * scale
            let drawH = display.height * scale
            let x = CGFloat(index % layout.cols) * cellW + (cellW - drawW) / 2
            let y = rowYs[row] + (rowHs[row] - drawH) / 2
            return CGRect(x: x, y: y, width: drawW, height: drawH)
        }

        // 3. 组时间线：每段一条视频轨，同时从 0 开始播
        progress?("拼接分屏时间线")
        let composition = AVMutableComposition()

        var layerInstructions: [AVMutableVideoCompositionLayerInstruction] = []
        for (index, source) in sources.enumerated() {
            guard let track = composition.addMutableTrack(withMediaType: .video,
                                                          preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw FujiError.videoUnsupported("无法创建视频轨。")
            }
            let range = CMTimeRange(start: CMTime(seconds: source.start, preferredTimescale: 600),
                                    duration: CMTime(seconds: source.duration, preferredTimescale: 600))
            try track.insertTimeRange(range, of: source.videoTrack, at: .zero)

            // 画面塞进自己的格子：转正 → 归一化到正象限 → 等比缩放 → 平移到格子中心
            // （旋转标记自带的 tx/ty 是按原始像素尺寸补偿的，画布是显示尺寸，必须归一化）
            let srcRect = CGRect(origin: .zero, size: source.naturalSize).applying(source.transform)
            let upright = source.transform.concatenating(
                CGAffineTransform(translationX: -srcRect.minX, y: -srcRect.minY))
            let rect = cellRect(index)
            let display = displays[index]
            let scale = rect.width / max(display.width, 1)
            // ⚠️ 视频合成空间的 y 轴与 UIKit 一样是顶部原点（已实测验证），
            // cellRect 也是顶部原点，直接用，不要再翻 y。
            // Apple 语义：t1.concatenating(t2) 是先 t1 后 t2 —— 先转正，再缩放，再平移
            let transform = upright
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY))

            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            layerInstruction.setTransform(transform, at: .zero)
            layerInstructions.append(layerInstruction)
        }

        // 音频：有音轨的段各占一条音轨，同时混音
        for source in sources {
            guard let sourceAudio = source.audioTrack,
                  let audioTrack = composition.addMutableTrack(withMediaType: .audio,
                                                               preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            let range = CMTimeRange(start: CMTime(seconds: source.start, preferredTimescale: 600),
                                    duration: CMTime(seconds: source.duration, preferredTimescale: 600))
            try? audioTrack.insertTimeRange(range, of: sourceAudio, at: .zero)
        }

        // 4. 分屏 videoComposition：一条 instruction 管全程，每段一条 layerInstruction
        let comp = AVMutableVideoComposition()
        comp.frameDuration = CMTime(value: 1, timescale: 30)
        comp.renderSize = renderSize
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero,
                                            duration: CMTime(seconds: playSpan, preferredTimescale: 600))
        instruction.layerInstructions = layerInstructions
        comp.instructions = [instruction]
        DebugLog.shared.add("拼接：\(sources.count) 段分屏（\(layout.rows)×\(layout.cols)），渲染 \(Int(renderSize.width))×\(Int(renderSize.height))")

        // 5. 封面：各段取自己起点那一帧，按分屏布局合成 —— 静帧和视频逐像素同比例，
        //    相册里看到的封面就是分屏画面本身（Mimo 的封面也是这样的）
        progress?("生成封面")
        struct CoverFrame { let image: CGImage? }
        var frames: [CoverFrame] = []
        for source in sources {
            var frame: CGImage?
            do {
                let generator = AVAssetImageGenerator(asset: source.asset)
                generator.appliesPreferredTrackTransform = true
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                frame = try await generator.image(at: CMTime(seconds: source.start,
                                                             preferredTimescale: 600)).image
            } catch {
                // 单段取帧失败不致命：那一格画黑，其余照常
                DebugLog.shared.add("拼接封面：某段取帧失败 \(error.localizedDescription)")
            }
            frames.append(CoverFrame(image: frame))
        }

        let coverFormat = UIGraphicsImageRendererFormat()
        coverFormat.scale = 1
        coverFormat.opaque = true
        let coverImage = UIGraphicsImageRenderer(size: renderSize, format: coverFormat).image { context in
            let ctx = context.cgContext
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: renderSize))
            for (index, frame) in frames.enumerated() {
                guard let image = frame.image else { continue }
                // 和 videoComposition 用同一份几何（cellRect 是顶部原点，UIKit 也是顶部原点）
                let ui = UIImage(cgImage: image)
                ui.draw(in: cellRect(index))
            }
        }.cgImage!

        // 6. 写封面 + 导出拼接结果
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FujiLive-\(identifier)", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        progress?("写入封面")
        let photoURL = try LivePhotoBuilder.writeStill(coverImage, identifier: identifier, into: directory)

        progress?("导出拼接片段")
        let videoOut = directory.appendingPathComponent("motion.mov")
        try await export(composition: composition,
                         identifier: identifier,
                         videoComposition: comp,
                         stillTime: 0,      // 拼接的封面就是各段起点，即第 0 帧
                         to: videoOut)

        progress?("打包 Live 图")
        return LivePhotoArtifact(photoURL: photoURL,
                                 videoURL: videoOut,
                                 identifier: identifier,
                                 pixelSize: renderSize)
    }

    /// 显示尺寸 = 自然尺寸经过 preferredTransform 摆正之后的大小
    private static func displaySize(_ natural: CGSize, _ transform: CGAffineTransform) -> CGSize {
        let rect = CGRect(origin: .zero, size: natural).applying(transform)
        return CGSize(width: abs(rect.width), height: abs(rect.height))
    }

    private static func even(_ value: CGFloat) -> CGFloat {
        (value / 2).rounded(.down) * 2
    }

    /// 向上取偶：H.264 4:2:0 要求宽高是偶数，宁可多 1px 也不裁掉像素
    private static func evenUp(_ value: CGFloat) -> CGFloat {
        max((value / 2).rounded(.up) * 2, 2)
    }

    /// 把图按「铺满」画进指定尺寸（最多裁 1px，用于把静帧对齐到渲染尺寸）
    private static func filled(_ image: CGImage, into size: CGSize) -> CGImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let out = renderer.image { _ in
            let w = CGFloat(image.width), h = CGFloat(image.height)
            let scale = max(size.width / max(w, 1), size.height / max(h, 1))
            let drawW = w * scale, drawH = h * scale
            UIImage(cgImage: image).draw(in: CGRect(x: (size.width - drawW) / 2,
                                                    y: (size.height - drawH) / 2,
                                                    width: drawW,
                                                    height: drawH))
        }
        return out.cgImage ?? image
    }

    /// 单段视频的「摆正」合成：把 preferredTransform 烘进像素，
    /// 导出的 MOV 里像素本身就是正的、轨道 transform 归零。
    /// 这样静帧（本来就是正的）和视频逐像素同尺寸，任何播放器都不会把画面转错方向。
    private func uprightComposition(source: AVURLAsset,
                                    composition: AVMutableComposition,
                                    duration: Double) async throws -> AVVideoComposition {
        guard let sourceTrack = try await source.loadTracks(withMediaType: .video).first,
              let track = composition.tracks(withMediaType: .video).first else {
            throw FujiError.videoUnsupported("这个文件里没有视频轨。")
        }
        let natural = try await sourceTrack.load(.naturalSize)
        let transform = try await sourceTrack.load(.preferredTransform)
        let display = Self.displaySize(natural, transform)
        let renderSize = CGSize(width: Self.evenUp(display.width),
                                height: Self.evenUp(display.height))

        // 像素已经正了，旋转标记必须清掉，否则导出时会被再转一次
        track.preferredTransform = .identity

        let rate = (try? await sourceTrack.load(.nominalFrameRate)) ?? 30
        let comp = AVMutableVideoComposition()
        comp.renderSize = renderSize
        comp.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(rate.rounded(), 24)))
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero,
                                            duration: CMTime(seconds: duration, preferredTimescale: 600))
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        // 旋转标记自带的位移补偿是按「原始像素宽度」算的（如 tx=1280），
        // 而画布是显示尺寸（如 720 宽），直接用会把内容推出画布外。
        // 先转正，再归一化到正象限（把变换后包围盒的负偏移拉回原点）。
        let rawRect = CGRect(origin: .zero, size: natural).applying(transform)
        let upright = transform.concatenating(CGAffineTransform(translationX: -rawRect.minX,
                                                                y: -rawRect.minY))
        // 再按渲染尺寸轻微铺满（偶数化最多差 1px），不留黑边
        let scale = max(renderSize.width / max(display.width, 1),
                        renderSize.height / max(display.height, 1))
        layer.setTransform(upright.concatenating(CGAffineTransform(scaleX: scale, y: scale)), at: .zero)
        instruction.layerInstructions = [layer]
        comp.instructions = [instruction]
        return comp
    }

    // MARK: - 组装时间线

    private func makeComposition(from asset: AVURLAsset,
                                 start: Double,
                                 duration: Double) async throws -> AVMutableComposition {

        let composition = AVMutableComposition()
        let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                duration: CMTime(seconds: duration, preferredTimescale: 600))

        // 视频轨
        guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else {
            throw FujiError.videoUnsupported("这个文件里没有视频轨。")
        }
        guard let videoTrack = composition.addMutableTrack(withMediaType: .video,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw FujiError.videoUnsupported("无法创建视频轨。")
        }
        try videoTrack.insertTimeRange(range, of: sourceVideo, at: .zero)

        // 机身上竖拍的视频靠 preferredTransform 摆正，这里必须带上，
        // 否则导出的 MOV 会横着，而封面帧已经被摆正了，长按播放会突然转 90 度。
        videoTrack.preferredTransform = try await sourceVideo.load(.preferredTransform)

        // 音轨（有就带上，Live 图可以带声音）
        if let sourceAudio = try await asset.loadTracks(withMediaType: .audio).first,
           let audioTrack = composition.addMutableTrack(withMediaType: .audio,
                                                        preferredTrackID: kCMPersistentTrackID_Invalid) {
            try? audioTrack.insertTimeRange(range, of: sourceAudio, at: .zero)
        }

        return composition
    }

    // MARK: - 导出

    private func export(composition: AVMutableComposition,
                        identifier: String,
                        videoComposition: AVVideoComposition? = nil,
                        stillTime: Double,
                        to url: URL) async throws {

        try? FileManager.default.removeItem(at: url)

        guard let session = AVAssetExportSession(asset: composition,
                                                 presetName: AVAssetExportPresetHighestQuality) else {
            throw FujiError.videoExportFailed("无法创建导出会话。")
        }
        // 有 videoComposition 时必须显式挂上，否则导出的就是未归一化的原始几何
        session.videoComposition = videoComposition

        // 配对标记：和静图里的 MakerApple[17] 是同一个 UUID
        let item = AVMutableMetadataItem()
        item.identifier = .quickTimeMetadataContentIdentifier
        item.keySpace = .quickTimeMetadata
        item.key = AVMetadataKey.quickTimeMetadataKeyContentIdentifier as NSString
        item.value = identifier as NSString
        session.metadata = [item]
        session.outputFileType = .mov
        session.shouldOptimizeForNetworkUse = false

        if #available(iOS 18.0, *) {
            try await session.export(to: url, as: .mov)
        } else {
            session.outputURL = url
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { cont.resume() }
            }
            guard session.status == .completed else {
                throw FujiError.videoExportFailed(session.error?.localizedDescription ?? "导出被中断。")
            }
        }

        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? Int64) ?? 0
        guard size > 0 else {
            throw FujiError.videoExportFailed("导出的文件是空的。")
        }
        let sizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        DebugLog.shared.add("视频转 Live 图：片段已导出 \(sizeText)")

        // 原生 Live 图还有一条「静图对应视频哪一刻」的元数据轨（still-image-time）。
        // 没有它，封面选在片段中间时，长按播放会从片段起点开始 —— 看到的动态与封面不是同一帧。
        // 这一步失败不影响成片，只是退回旧行为，所以只记日志不抛错。
        do {
            try await injectStillImageTime(into: url,
                                           identifier: identifier,
                                           stillTime: max(0, stillTime))
        } catch {
            DebugLog.shared.add("still-image-time 元数据写入失败：\(error.localizedDescription)")
        }
    }

    // MARK: - still-image-time 元数据

    /// 给导出的 MOV 补一条 `mdta/com.apple.quicktime.still-image-time` 元数据轨。
    ///
    /// AVAssetExportSession 只能挂 movie-level metadata，而相册读的是**定时元数据轨**，
    /// 所以这里用 AVAssetReader/Writer 把导出的文件原样重封装一遍，顺手插入这条轨。
    /// 视频/音频都是 passthrough，不重编码。
    private func injectStillImageTime(into url: URL,
                                      identifier: String,
                                      stillTime: Double) async throws {
        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let videoTrack = videoTracks.first else {
            throw FujiError.videoExportFailed("导出的视频没有视频轨。")
        }

        // 元数据格式：mdta/com.apple.quicktime.still-image-time，数据类型 SInt8
        let spec: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:
                "mdta/com.apple.quicktime.still-image-time",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:
                kCMMetadataBaseDataType_SInt8 as String,
        ]
        var specDesc: CMFormatDescription?
        let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray,
            formatDescriptionOut: &specDesc)
        guard status == noErr, let formatHint = specDesc else {
            throw FujiError.videoExportFailed("无法创建 still-image-time 元数据格式。")
        }

        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent("still-\(UUID().uuidString).mov")
        try? FileManager.default.removeItem(at: tempURL)

        // ── Reader：全部 passthrough ──
        let reader = try AVAssetReader(asset: asset)
        let videoOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)

        var audioOut: AVAssetReaderTrackOutput?
        var audioTrack: AVAssetTrack?
        if let track = audioTracks.first {
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            out.alwaysCopiesSampleData = false
            reader.add(out)
            audioOut = out
            audioTrack = track
        }

        // ── Writer ──
        let writer = try AVAssetWriter(outputURL: tempURL, fileType: .mov)
        // 配对 UUID 必须跟着重封装一起保留
        let idItem = AVMutableMetadataItem()
        idItem.identifier = .quickTimeMetadataContentIdentifier
        idItem.keySpace = .quickTimeMetadata
        idItem.key = AVMetadataKey.quickTimeMetadataKeyContentIdentifier as NSString
        idItem.value = identifier as NSString
        writer.metadata = [idItem]

        let videoFormat = try await videoTrack.load(.formatDescriptions)
        let videoIn = AVAssetWriterInput(mediaType: .video,
                                         outputSettings: nil,
                                         sourceFormatHint: videoFormat.first)
        videoIn.expectsMediaDataInRealTime = false
        videoIn.transform = try await videoTrack.load(.preferredTransform)
        writer.add(videoIn)

        var audioIn: AVAssetWriterInput?
        if let audioTrack, let audioOut {
            let formats = try await audioTrack.load(.formatDescriptions)
            let input = AVAssetWriterInput(mediaType: .audio,
                                           outputSettings: nil,
                                           sourceFormatHint: formats.first)
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            audioIn = input
            _ = audioOut
        }

        let metaIn = AVAssetWriterInput(mediaType: .metadata,
                                        outputSettings: nil,
                                        sourceFormatHint: formatHint)
        metaIn.expectsMediaDataInRealTime = false
        writer.add(metaIn)
        let adaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: metaIn)

        guard writer.startWriting() else {
            throw FujiError.videoExportFailed(writer.error?.localizedDescription ?? "重封装写入失败。")
        }
        writer.startSession(atSourceTime: .zero)
        reader.startReading()

        // 先插入元数据：值固定 0，时间范围从「封面在该片段中的位置」开始
        let stillItem = AVMutableMetadataItem()
        stillItem.key = "com.apple.quicktime.still-image-time" as NSString
        stillItem.keySpace = .quickTimeMetadata
        stillItem.value = 0 as NSNumber
        stillItem.dataType = kCMMetadataBaseDataType_SInt8 as String
        let range = CMTimeRange(start: CMTime(seconds: stillTime, preferredTimescale: 600),
                                duration: CMTime(seconds: 0.1, preferredTimescale: 600))
        let group = AVMutableTimedMetadataGroup(items: [stillItem], timeRange: range)
        adaptor.append(group)

        // 泵数据（passthrough，纯拷贝）
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var remaining = 1 + (audioIn != nil ? 1 : 0)
            var failed: Error?

            func done() {
                lock.lock(); remaining -= 1
                let finished = remaining == 0
                lock.unlock()
                if finished {
                    if let failed { cont.resume(throwing: failed) } else { cont.resume() }
                }
            }

            func pump(_ input: AVAssetWriterInput, _ output: AVAssetReaderTrackOutput) {
                while let sample = output.copyNextSampleBuffer() {
                    while !input.isReadyForMoreMediaData {
                        if writer.status == .failed { break }
                        usleep(2_000)
                    }
                    if writer.status == .failed { break }
                    input.append(sample)
                }
                input.markAsFinished()
                done()
            }

            DispatchQueue.global(qos: .userInitiated).async {
                pump(videoIn, videoOut)
            }
            if let audioIn, let audioOut {
                DispatchQueue.global(qos: .userInitiated).async {
                    pump(audioIn, audioOut)
                }
            }
        }

        writer.endSession(atSourceTime: asset.duration)
        await writer.finishWriting()

        guard reader.status == .completed, writer.status == .completed else {
            try? FileManager.default.removeItem(at: tempURL)
            throw FujiError.videoExportFailed(
                reader.error?.localizedDescription ?? writer.error?.localizedDescription ?? "重封装失败。")
        }

        // 用带元数据的新文件替换原文件
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: tempURL, to: url)
        DebugLog.shared.add(String(format: "still-image-time 写入完成 · 封面位于片段 %.2fs 处", stillTime))
    }
}
