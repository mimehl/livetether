//
//  Watermark.swift
//  FujiLive
//
//  水印。分两条路径，但只共用一套绘制代码：
//
//    直出（单张 JPEG）   影调处理完 → 烘焙水印 → 一次编码
//    Live 图（静帧+视频） 静帧烘焙水印，视频每帧叠同一份「透明水印层」
//
//  两条路径要看起来一模一样，唯一的办法是**所有尺寸都按画布宽度取比例**：
//  静帧可能是 6240 宽，视频只有 1440 宽，但字号/边距/位置都按比例算，
//  缩放之后在视觉上就完全对齐 —— 长按播放时水印不会跳。
//
//  另一个硬约束：Live 图要求静帧与视频的像素尺寸严格一致，
//  所以「拍立得白边」「胶片齿孔」这种会改变画布的版式不能进 Live 路径，
//  接进去时会自动降级成「底部信息条」。
//

import Foundation
import UIKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - 版式

enum WatermarkStyle: String, CaseIterable, Identifiable, Codable {
    case minimal
    case bar
    case brand
    case polaroid
    case card
    case gallery
    case film
    case date

    var id: String { rawValue }

    var title: String {
        switch self {
        case .minimal:  return String(localized: "极简单行")
        case .bar:      return String(localized: "信息条")
        case .brand:    return String(localized: "富士字标")
        case .polaroid: return String(localized: "拍立得")
        case .card:     return String(localized: "EXIF 卡片")
        case .gallery:  return String(localized: "画廊白框")
        case .film:     return String(localized: "胶片齿孔")
        case .date:     return String(localized: "日期戳")
        }
    }

    var subtitle: String {
        switch self {
        case .minimal:  return String(localized: "角上一行小字，最不打扰")
        case .bar:      return String(localized: "半透明黑条 + 等宽白字，两行")
        case .brand:    return String(localized: "白底居中品牌标 + Shot on，官方发布味")
        case .polaroid: return String(localized: "下方留白边，签名居中")
        case .card:     return String(localized: "照片下独立信息卡，作品标签")
        case .gallery:  return String(localized: "四周留白，最克制")
        case .film:     return String(localized: "上下黑边加齿孔，强氛围")
        case .date:     return String(localized: "橙色数码日期，复古卡片机")
        }
    }

    /// 是否会改变画布尺寸。
    /// Live 图的静帧与视频必须同尺寸，改画布的版式进不去，会被降级成 `.bar`。
    var keepsCanvas: Bool {
        switch self {
        case .minimal, .bar, .date:
            return true
        case .brand, .polaroid, .card, .gallery, .film:
            return false
        }
    }
}

enum WatermarkFont: String, CaseIterable, Identifiable, Codable {
    case mono
    case sans
    case serif
    case kai
    case rounded
    case script

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mono:    return String(localized: "等宽")
        case .sans:    return String(localized: "黑体")
        case .serif:   return String(localized: "宋体")
        case .kai:     return String(localized: "楷体")
        case .rounded: return String(localized: "圆体")
        case .script:  return String(localized: "手写")
        }
    }
}

enum WatermarkInk: String, CaseIterable, Identifiable, Codable {
    case auto
    case white
    case black

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto:  return String(localized: "自动")
        case .white: return String(localized: "白")
        case .black: return String(localized: "黑")
        }
    }
}

enum WatermarkCorner: String, CaseIterable, Identifiable, Codable {
    case bottomRight
    case bottomLeft
    case topRight
    case topLeft

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bottomRight: return String(localized: "右下")
        case .bottomLeft:  return String(localized: "左下")
        case .topRight:    return String(localized: "右上")
        case .topLeft:     return String(localized: "左上")
        }
    }
}

// MARK: - 设置

/// 默认全关。水印是「我拍的」的表达，不是默认广告 —— 用户不主动开就绝不加。
struct WatermarkSettings: Codable, Equatable {
    var enabled = false
    var style: WatermarkStyle = .minimal
    var ink: WatermarkInk = .auto
    var font: WatermarkFont = .mono
    var corner: WatermarkCorner = .bottomRight
    var showCamera = true
    var showExposure = true
    var showDate = false
    var showFilmSim = true
    /// 拍摄地点。要调手机定位，所以默认关 —— 不给用户添一个莫名其妙的授权弹窗。
    var showPlace = false
    var signature = ""

    static let storageKey = "fujilive.watermark"

    private enum CodingKeys: String, CodingKey {
        case enabled, style, ink, font, corner, signature
        case showCamera, showExposure, showDate, showFilmSim, showPlace
    }

    /// 手写解码：老版本存档里没有新字段，逐项 decodeIfPresent，
    /// 绝不能因为缺一个键就把用户调好的整份设置打回默认。
    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self()
        enabled      = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        style        = try c.decodeIfPresent(WatermarkStyle.self, forKey: .style) ?? d.style
        ink          = try c.decodeIfPresent(WatermarkInk.self, forKey: .ink) ?? d.ink
        font         = try c.decodeIfPresent(WatermarkFont.self, forKey: .font) ?? d.font
        corner       = try c.decodeIfPresent(WatermarkCorner.self, forKey: .corner) ?? d.corner
        showCamera   = try c.decodeIfPresent(Bool.self, forKey: .showCamera) ?? d.showCamera
        showExposure = try c.decodeIfPresent(Bool.self, forKey: .showExposure) ?? d.showExposure
        showDate     = try c.decodeIfPresent(Bool.self, forKey: .showDate) ?? d.showDate
        showFilmSim  = try c.decodeIfPresent(Bool.self, forKey: .showFilmSim) ?? d.showFilmSim
        showPlace    = try c.decodeIfPresent(Bool.self, forKey: .showPlace) ?? d.showPlace
        signature    = try c.decodeIfPresent(String.self, forKey: .signature) ?? d.signature
    }

    static func load() -> WatermarkSettings {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(WatermarkSettings.self, from: data)
        else { return WatermarkSettings() }
        return decoded
    }

    func persist() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }

    /// 打开水印但没勾任何一项时，至少把机型画上，否则等于没开。
    /// 日期戳版式例外：它的全部内容就是日期，不看开关。
    /// 富士字标同理：logo 本身就是内容。
    var hasAnyContent: Bool {
        if style == .date || style == .brand { return true }
        return showCamera || showExposure || showDate || showFilmSim || showPlace || !signature.isEmpty
    }
}

// MARK: - 照片信息

/// 水印上的字全部来自这里 —— 不手填，因为手填一定会填错日期。
struct PhotoMeta: Equatable {
    var camera = ""
    var lens = ""
    var focal = ""
    var aperture = ""
    var shutter = ""
    var iso = ""
    var date = ""
    var filmSim = ""
    /// 拍摄地点（「杭州 · 西湖区」）。EXIF 里没有这个 —— 来自手机定位，
    /// 见 PlaceService。空串表示没定位到或用户没开，画的时候直接跳过。
    var place = ""

    init() {}

    static func read(from data: Data) -> PhotoMeta {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return PhotoMeta() }
        var meta = PhotoMeta(props: props)
        // 胶片模拟藏在 MakerNote 里，ImageIO 不给，只能扫原始字节
        meta.filmSim = FujiFilmSim.read(from: data) ?? ""
        return meta
    }

    /// `place` 传 nil 时取 PlaceCache 里的当前地点 —— 同步、加锁、绝不阻塞，
    /// 因为调用方（AutoDeveloper / MotionRenderer）跑在后台线程上，没法 await 定位。
    init(props: [CFString: Any], place: String? = nil) {
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]

        if let model = tiff[kCGImagePropertyTIFFModel] as? String {
            camera = model.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // 富士的镜头名很长（XF35mmF1.4 R），水印上放不下，只留型号那截
        if let raw = exif[kCGImagePropertyExifLensModel] as? String {
            lens = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let f = exif[kCGImagePropertyExifFocalLength] as? NSNumber, f.doubleValue > 0 {
            focal = "\(Int(f.doubleValue.rounded()))mm"
        }
        if let f = exif[kCGImagePropertyExifFNumber] as? NSNumber, f.doubleValue > 0 {
            let v = f.doubleValue
            aperture = abs(v - v.rounded()) < 0.05 ? "f/\(Int(v))" : String(format: "f/%.1f", v)
        }
        if let e = exif[kCGImagePropertyExifExposureTime] as? NSNumber, e.doubleValue > 0 {
            let v = e.doubleValue
            if v >= 1 {
                shutter = abs(v - v.rounded()) < 0.05 ? "\(Int(v))s" : String(format: "%.1fs", v)
            } else {
                shutter = "1/\(Int((1 / v).rounded()))"
            }
        }
        if let list = exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber],
           let first = list.first, first.intValue > 0 {
            iso = "ISO\(first.intValue)"
        }
        if let raw = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            date = Self.prettyDate(raw)
        }
        self.place = (place ?? PlaceCache.shared.text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "2026:10:31 22:10:00" → "2026.10.31"
    static func prettyDate(_ raw: String) -> String {
        guard let head = raw.split(separator: " ").first else { return raw }
        return head.replacingOccurrences(of: ":", with: ".")
    }

    /// "35mm  f/2  1/250  ISO400"
    var exposureLine: String {
        [focal, aperture, shutter, iso]
            .filter { !$0.isEmpty }
            .joined(separator: "  ")
    }

    var isEmpty: Bool {
        camera.isEmpty && exposureLine.isEmpty && date.isEmpty
    }

    /// 设置页预览用。故意的假参数 —— 用户可以立刻看出字号、边距、版式对不对，
    /// 真拍出来的照片会用它自己的 EXIF。
    static var sample: PhotoMeta {
        var meta = PhotoMeta()
        meta.camera = "X-M5"
        meta.lens = "XF23mmF2.8 R WR"
        meta.focal = "35mm"
        meta.aperture = "f/2"
        meta.shutter = "1/250"
        meta.iso = "ISO400"
        meta.filmSim = "CLASSIC CHROME"
        meta.place = "杭州 · 西湖区"
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy.MM.dd"
        meta.date = formatter.string(from: Date())
        return meta
    }
}

// MARK: - 品牌 LOGO

/// 品牌标版式：用户可在 App 沙盒放 BrandLogo.png 自备图像，
/// 黑色字标 + 「i」上的红色平行四边形，透明背景。
/// 静帧 6240 宽上放大后仍然锐利，视频帧 1440 宽缩下去也不糊。
/// 「品牌标」版式里那张 logo 图。
///
/// 刻意**不内置任何厂商商标图形**：商标属于厂商，App 不带。
/// 想用自己的品牌标，把 PNG 放到 App 沙盒的 `Documents/BrandLogo.png` 即可
/// （文件名大小写敏感；宽高比建议接近 6:1）。
/// 没有图时退回文字标 —— 功能永远可用。
enum BrandLogo {

    /// 默认按 6:1 排版图标；用户自备图会按真实比例绘制
    static let aspect: CGFloat = 6.0

    private static var cached: UIImage?

    /// 取图顺序：沙盒内 BrandLogo.png → Bundle 里的同名资源（自己编译时可选放）→ 环境变量（测试台用）
    static func load() -> UIImage? {
        if let cached { return cached }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("BrandLogo.png")
        let image = docs.flatMap { try? Data(contentsOf: $0) }.flatMap(UIImage.init(data:))
            ?? UIImage(named: "BrandLogo")
            ?? ProcessInfo.processInfo.environment["BRAND_LOGO"]
                .flatMap { UIImage(contentsOfFile: $0) }
        cached = image
        return image
    }

    /// 按图片真实比例算绘制高度，避免用户放了张别的比例的图被拉变形
    static func height(forWidth width: CGFloat) -> CGFloat {
        guard let image = load(), image.size.width > 0 else { return width / aspect }
        return width * image.size.height / image.size.width
    }
}

// MARK: - 水印戳

/// 一份「已经定死墨色」的水印参数。
///
/// 为什么要把墨色提前定死：`auto` 是按画面亮度算的。静帧和视频帧是两个不同的
/// 画布，如果各算一次，同一张照片的水印可能是黑字、视频里却是白字。
/// 所以在源图上算一次，两边共用。
struct WatermarkStamp {
    let settings: WatermarkSettings
    let meta: PhotoMeta
    let useWhiteInk: Bool
}

// MARK: - 渲染

enum WatermarkRenderer {

    // MARK: 预处理

    static func stamp(settings: WatermarkSettings,
                      meta: PhotoMeta,
                      sampling image: CGImage?) -> WatermarkStamp {
        let white: Bool
        switch settings.ink {
        case .white:
            white = true
        case .black:
            white = false
        case .auto:
            // 「自动」的关键：看水印**落在哪里**，不是整张图亮不亮。
            // 整图平均亮度会被骗 —— 画面整体偏暗、但水印恰好压在窗户/灯光上，
            // 白字就糊了。所以 minimal 采样水印所在的那块角落；
            // 其余版式的底色是固定的（黑条/白边/黑边），墨色跟着底色走。
            switch settings.style {
            case .bar:
                white = true          // 黑条底
            case .polaroid, .card, .gallery, .brand:
                white = false         // 白底
            case .film:
                white = true          // 黑边
            case .date:
                white = false         // 日期戳固定橙色，黑白无关，占个位
            case .minimal:
                if let image {
                    let region = Self.samplingRegion(for: settings.corner,
                                                     size: CGSize(width: image.width, height: image.height))
                    let crop = image.cropping(to: region) ?? image
                    white = meanLuma(crop) < 0.52
                } else {
                    white = true
                }
            }
        }
        return WatermarkStamp(settings: settings, meta: meta, useWhiteInk: white)
    }

    /// 水印会落在的那块区域（图像坐标，原点左上）。取角落 40%×28% 的范围，
    /// 比水印本身大一圈 —— 阴影和亮斑都在这圈里，判断更稳。
    static func samplingRegion(for corner: WatermarkCorner, size: CGSize) -> CGRect {
        let w = size.width * 0.40
        let h = size.height * 0.28
        let x = (corner == .bottomLeft || corner == .topLeft) ? 0 : size.width - w
        let y = (corner == .topLeft || corner == .topRight) ? 0 : size.height - h
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// 32×32 降采样算平均亮度。大约 0.5 毫秒 —— 比 Vision 显著性检测便宜四个数量级，
    /// 而且这里只需要「整体亮不亮」，不需要知道主体在哪。
    static func meanLuma(_ image: CGImage) -> Double {
        let size = 32
        var buffer = [UInt8](repeating: 0, count: size * size * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &buffer,
                                  width: size, height: size,
                                  bitsPerComponent: 8, bytesPerRow: size * 4,
                                  space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return 0.5 }

        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))

        var sum = 0.0
        for i in stride(from: 0, to: buffer.count, by: 4) {
            sum += 0.2126 * Double(buffer[i])
                + 0.7152 * Double(buffer[i + 1])
                + 0.0722 * Double(buffer[i + 2])
        }
        return sum / Double(size * size) / 255.0
    }

    // MARK: 画布

    /// 拍立得和画廊会往画面外多出边，这里算出最终画布尺寸。
    static func canvasSize(for imageSize: CGSize, style: WatermarkStyle) -> CGSize {
        switch style {
        case .minimal, .bar, .date:
            return imageSize
        case .brand:
            // fujistyle 的官方发布卡：照片 + 下方白带，居中字标。
            // 带高约 17% 宽，与参考图比例一致；极端长图按高度收住。
            let band = min(imageSize.width * 0.17, imageSize.height * 0.6)
            return CGSize(width: imageSize.width, height: imageSize.height + band)
        case .polaroid:
            // 下方留白 = 宽度的 15%，但不超过高度的 26%（横图也不至于变成一块砖）
            let bottom = min(imageSize.width * 0.15, imageSize.height * 0.26)
            return CGSize(width: imageSize.width, height: imageSize.height + bottom)
        case .card:
            // 下方独立信息卡
            return CGSize(width: imageSize.width, height: imageSize.height + imageSize.width * 0.17)
        case .gallery:
            let pad = galleryPadding(for: imageSize)
            return CGSize(width: imageSize.width + pad.side * 2,
                          height: imageSize.height + pad.side + pad.bottom)
        case .film:
            let band = imageSize.width * 0.062
            return CGSize(width: imageSize.width, height: imageSize.height + band * 2)
        }
    }

    /// 画廊白框的留白：左右上等宽，下方略宽（眼睛需要一个「落脚点」）。
    static func galleryPadding(for imageSize: CGSize) -> (side: CGFloat, bottom: CGFloat) {
        (imageSize.width * 0.045, imageSize.width * 0.105)
    }

    /// 画面在画布里的位置
    static func photoRect(in canvas: CGSize, imageSize: CGSize, style: WatermarkStyle) -> CGRect {
        switch style {
        case .minimal, .bar, .date, .card, .brand:
            return CGRect(origin: .zero, size: imageSize)
        case .polaroid:
            return CGRect(x: 0, y: 0, width: imageSize.width, height: imageSize.height)
        case .gallery:
            let pad = galleryPadding(for: imageSize)
            return CGRect(x: pad.side, y: pad.side, width: imageSize.width, height: imageSize.height)
        case .film:
            let band = canvas.width * 0.062
            return CGRect(x: 0, y: band, width: imageSize.width, height: imageSize.height)
        }
    }

    // MARK: 烘焙（静帧 / 单张）

    /// 把水印画进像素，返回新图。画布可能比原图大（拍立得 / 胶片）。
    static func bake(into image: CGImage, stamp: WatermarkStamp) -> CGImage? {
        let imageSize = CGSize(width: image.width, height: image.height)
        let style = stamp.settings.style
        let canvas = canvasSize(for: imageSize, style: style)
        guard canvas.width > 8, canvas.height > 8 else { return nil }

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1              // 像素尺寸 = 点尺寸，不要偷偷 ×2
        format.opaque = true
        format.preferredRange = .standard

        let renderer = UIGraphicsImageRenderer(size: canvas, format: format)
        let output = renderer.image { context in
            let ctx = context.cgContext

            switch style {
            case .polaroid, .card, .gallery, .brand:
                UIColor.white.setFill()
                ctx.fill(CGRect(origin: .zero, size: canvas))
            case .film:
                UIColor.black.setFill()
                ctx.fill(CGRect(origin: .zero, size: canvas))
            default:
                break
            }

            let rect = photoRect(in: canvas, imageSize: imageSize, style: style)
            ctx.interpolationQuality = .high
            // 用 UIImage.draw 而不是 ctx.draw：后者在 UIKit 翻转过的坐标系里会上下颠倒
            UIImage(cgImage: image).draw(in: rect)

            draw(stamp: stamp, photoRect: rect, canvas: canvas, in: ctx)
        }
        return output.cgImage
    }

    // MARK: 透明层（Live 视频每帧叠加）

    /// 只画水印，其余全透明。合成到每一帧上，位置和大小与静帧严格一致。
    static func layer(canvas: CGSize, stamp: WatermarkStamp) -> CGImage? {
        guard stamp.settings.style.keepsCanvas else { return nil }

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false

        let renderer = UIGraphicsImageRenderer(size: canvas, format: format)
        let output = renderer.image { context in
            draw(stamp: stamp,
                 photoRect: CGRect(origin: .zero, size: canvas),
                 canvas: canvas,
                 in: context.cgContext)
        }
        return output.cgImage
    }

    // MARK: 单个 JPEG

    /// 给一整张 JPEG 加水印。用于「影调判定不需要动，但用户开了水印」。
    /// 返回 nil 表示失败 —— 调用方必须原样保留输入，绝不能因为水印失败丢照片。
    static func apply(jpeg data: Data, stamp: WatermarkStamp?) -> Data? {
        guard let stamp else { return data }

        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let raw = CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }

        let orientation = (props[kCGImagePropertyOrientation] as? UInt32) ?? 1
        let upright = orientation == 1 ? raw : Self.upright(raw, orientation: orientation)
        guard let baked = bake(into: upright, stamp: stamp) else { return nil }

        var meta = preservedMetadata(from: props)
        meta[kCGImagePropertyOrientation] = 1
        if var tiff = meta[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            meta[kCGImagePropertyTIFFDictionary] = tiff
        }
        if var exif = meta[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = baked.width
            exif[kCGImagePropertyExifPixelYDimension] = baked.height
            meta[kCGImagePropertyExifDictionary] = exif
        }
        meta[kCGImageDestinationLossyCompressionQuality] = 0.95

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(dest, baked, meta as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// 缩略图预览用：先烘焙再缩到指定宽度。
    static func preview(image: CGImage, stamp: WatermarkStamp, maxWidth: CGFloat) -> UIImage? {
        guard let baked = bake(into: image, stamp: stamp) else { return nil }
        let full = UIImage(cgImage: baked)
        let ratio = min(1, maxWidth / full.size.width)
        let size = CGSize(width: (full.size.width * ratio).rounded(),
                          height: (full.size.height * ratio).rounded())

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 2          // 预览是给屏幕看的，2 倍足够锐利；像素宽度由 maxWidth 决定
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            full.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    // MARK: 绘制

    private static func draw(stamp: WatermarkStamp,
                             photoRect: CGRect,
                             canvas: CGSize,
                             in ctx: CGContext) {
        let settings = stamp.settings
        guard settings.hasAnyContent else { return }

        switch settings.style {
        case .minimal:
            drawMinimal(stamp, photoRect: photoRect, canvas: canvas, in: ctx)
        case .bar:
            drawBar(stamp, photoRect: photoRect, canvas: canvas, in: ctx)
        case .brand:
            drawBrand(stamp, photoRect: photoRect, canvas: canvas, in: ctx)
        case .polaroid:
            drawPolaroid(stamp, photoRect: photoRect, canvas: canvas, in: ctx)
        case .card:
            drawCard(stamp, photoRect: photoRect, canvas: canvas, in: ctx)
        case .gallery:
            drawGallery(stamp, photoRect: photoRect, canvas: canvas, in: ctx)
        case .film:
            drawFilm(stamp, photoRect: photoRect, canvas: canvas, in: ctx)
        case .date:
            drawDate(stamp, photoRect: photoRect, canvas: canvas, in: ctx)
        }
    }

    // MARK: 单行文字适配

    /// 一行字的通用收缩：先按 6% 步进缩小字号（下限 minScale），
    /// 返回最终字号、属性、实测宽度，以及「是否已经放得下」。
    /// 放不下时调用方必须改用 `drawOneLine`，绝不能原样画出去 —— 那会直接画出画布被裁掉。
    private static func shrinkToFit(
        text: String,
        from size: CGFloat,
        minScale: CGFloat,
        maxWidth: CGFloat,
        attrsFor: (CGFloat) -> [NSAttributedString.Key: Any]
    ) -> (size: CGFloat, attrs: [NSAttributedString.Key: Any], width: CGFloat, fits: Bool) {
        var s = size
        var a = attrsFor(s)
        var w = text.size(withAttributes: a).width
        while s > size * minScale, w > maxWidth {
            s *= 0.94
            a = attrsFor(s)
            w = text.size(withAttributes: a).width
        }
        return (s, a, w, w <= maxWidth)
    }

    /// 仍然放不下时画「单行 + 尾部省略号」：宽度严格锁在 rect 内，不换行、不越界。
    private static func drawOneLine(_ text: String,
                                    in rect: CGRect,
                                    alignment: NSTextAlignment,
                                    attrs: [NSAttributedString.Key: Any]) {
        guard rect.width > 1 else { return }
        var a = attrs
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        p.alignment = alignment
        a[.paragraphStyle] = p
        let h = text.size(withAttributes: attrs).height
        (text as NSString).draw(in: CGRect(x: rect.minX, y: rect.minY,
                                           width: rect.width, height: h + 1),
                                withAttributes: a)
    }

    /// 极简单行：角上一行，无底色，靠细阴影保证可读
    private static func drawMinimal(_ stamp: WatermarkStamp,
                                    photoRect: CGRect,
                                    canvas: CGSize,
                                    in ctx: CGContext) {
        let s = stamp.settings
        let m = stamp.meta
        let width = canvas.width
        let pad = width * 0.033

        var parts: [String] = []
        if s.showCamera, !m.camera.isEmpty { parts.append(m.camera) }
        if s.showFilmSim, !m.filmSim.isEmpty { parts.append(m.filmSim) }
        if s.showExposure, !m.exposureLine.isEmpty { parts.append(m.exposureLine) }
        if s.showPlace, !m.place.isEmpty { parts.append(m.place) }
        if s.showDate, !m.date.isEmpty { parts.append(m.date) }
        if !s.signature.isEmpty { parts.append(s.signature) }
        guard !parts.isEmpty else { return }

        let ink = stamp.useWhiteInk ? UIColor.white : UIColor.black
        // 无底色版式的可读性组合拳：阴影管柔和过渡，描边管极端反差
        let strokeColor = stamp.useWhiteInk
            ? UIColor.black.withAlphaComponent(0.38)
            : UIColor.white.withAlphaComponent(0.30)

        // 内容全开时一行能拉到画面一半以上。宁可把字缩小，也别把内容删掉 ——
        // 用户勾了就是要看。下限 65%：再小就真的看不清了。
        func attrsFor(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
            attributes(font: font(size: size, s.font),
                       color: ink.withAlphaComponent(stamp.useWhiteInk ? 0.90 : 0.78),
                       kern: size * 0.02,
                       shadow: stamp.useWhiteInk
                           ? UIColor.black.withAlphaComponent(0.42)
                           : UIColor.white.withAlphaComponent(0.42),
                       shadowBlur: size * 0.28,
                       stroke: strokeColor)
        }

        var fontSize = width * 0.0225
        var attrs = attrsFor(fontSize)
        let maxWidth = width - pad * 2
        let fullText = parts.joined(separator: "  ·  ")
        while fontSize > width * 0.0225 * 0.65,
              fullText.size(withAttributes: attrs).width > maxWidth {
            fontSize *= 0.94
            attrs = attrsFor(fontSize)
        }

        // 实在放不下才从右往左删（先牺牲签名，最后只剩机型和参数）
        var chosen = parts
        var text = fullText
        while chosen.count > 1, text.size(withAttributes: attrs).width > maxWidth {
            chosen.removeLast()
            text = chosen.joined(separator: "  ·  ")
        }

        let size = text.size(withAttributes: attrs)
        let isRightSide = (s.corner == .bottomRight || s.corner == .topRight)
        let y: CGFloat
        switch s.corner {
        case .bottomRight, .bottomLeft:
            y = photoRect.maxY - pad - size.height
        case .topRight, .topLeft:
            y = photoRect.minY + pad
        }

        // 只剩一段内容自己就超宽（比如只填了超长签名）时也不能画出去 —— 改成单行省略号
        if size.width > maxWidth {
            let x = isRightSide ? photoRect.maxX - pad - maxWidth : photoRect.minX + pad
            drawOneLine(text, in: CGRect(x: x, y: y, width: maxWidth, height: size.height + 1),
                        alignment: .left, attrs: attrs)
        } else {
            let x = isRightSide ? photoRect.maxX - pad - size.width : photoRect.minX + pad
            text.draw(at: CGPoint(x: x, y: y), withAttributes: attrs)
        }
    }

    /// 信息条：底部半透明黑条 + 两行白字
    private static func drawBar(_ stamp: WatermarkStamp,
                                photoRect: CGRect,
                                canvas: CGSize,
                                in ctx: CGContext) {
        let s = stamp.settings
        let m = stamp.meta
        let width = canvas.width
        // 信息条高度按**宽度**取比例 —— 字号也是按宽度的，这样横拍竖拍视觉完全一致。
        // 之前用 max(width·8.2%, height·8.5%)：这个 max 只在竖拍时生效，
        // 结果竖拍出现一条又厚又空的黑条，字挤在上面三分之一，非常难看。
        // 只在竖拍画幅特别局促时兜底收一下，避免条带吃掉画面。
        let barHeight = min(width * 0.082, photoRect.height * 0.6)
        let rect = CGRect(x: photoRect.minX,
                          y: photoRect.maxY - barHeight,
                          width: photoRect.width,
                          height: barHeight)

        ctx.setFillColor(UIColor.black.withAlphaComponent(0.44).cgColor)
        ctx.fill(rect)
        // 顶部一条极细高光，让边缘不显得脏
        ctx.setFillColor(UIColor.white.withAlphaComponent(0.10).cgColor)
        ctx.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: max(1, width * 0.0007)))

        let pad = width * 0.028
        let baseMain = width * 0.0235
        let baseSub = width * 0.0185

        var head: [String] = []
        if s.showCamera, !m.camera.isEmpty { head.append(m.camera) }
        if !s.signature.isEmpty { head.append(s.signature) }

        var tail: [String] = []
        if s.showFilmSim, !m.filmSim.isEmpty { tail.append(m.filmSim) }
        if s.showExposure, !m.exposureLine.isEmpty { tail.append(m.exposureLine) }
        if s.showPlace, !m.place.isEmpty { tail.append(m.place) }
        if s.showDate, !m.date.isEmpty { tail.append(m.date) }

        func mainAttrsFor(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
            attributes(font: font(size: size, s.font),
                       color: UIColor.white.withAlphaComponent(0.95),
                       kern: size * 0.03, shadow: nil, shadowBlur: 0)
        }
        func subAttrsFor(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
            attributes(font: font(size: size, .mono),
                       color: UIColor.white.withAlphaComponent(0.70),
                       kern: size * 0.05, shadow: nil, shadowBlur: 0)
        }

        let mainText = head.joined(separator: "  ·  ")
        let subText = tail.joined(separator: "   ")
        let maxTextWidth = max(rect.width - pad * 2, 1)

        // 极端长宽比（比如 15:1 的横幅）会让条带相对字号变得很矮，
        // 两行字会顶出条带压到画面上。先按可用高度整体收一档。
        let probeHeight = (mainText.isEmpty ? 0 : mainText.size(withAttributes: mainAttrsFor(baseMain)).height)
            + (subText.isEmpty ? 0 : subText.size(withAttributes: subAttrsFor(baseSub)).height)
            + width * 0.006
        let heightScale = probeHeight > barHeight * 0.88
            ? max(0.45, barHeight * 0.88 / probeHeight)
            : 1

        let mainFit = shrinkToFit(text: mainText, from: baseMain * heightScale,
                                  minScale: 0.82, maxWidth: maxTextWidth, attrsFor: mainAttrsFor)
        let subFit = shrinkToFit(text: subText, from: baseSub * heightScale,
                                 minScale: 0.82, maxWidth: maxTextWidth, attrsFor: subAttrsFor)

        let mainHeight = mainText.isEmpty ? 0 : mainText.size(withAttributes: mainFit.attrs).height
        let subHeight = subText.isEmpty ? 0 : subText.size(withAttributes: subFit.attrs).height
        let gap = (mainHeight > 0 && subHeight > 0) ? width * 0.006 : 0
        let block = mainHeight + gap + subHeight
        var y = rect.midY - block / 2

        let textX = rect.minX + pad
        if !mainText.isEmpty {
            if mainFit.fits {
                mainText.draw(at: CGPoint(x: textX, y: y), withAttributes: mainFit.attrs)
            } else {
                drawOneLine(mainText, in: CGRect(x: textX, y: y, width: maxTextWidth, height: mainHeight + 1),
                            alignment: .left, attrs: mainFit.attrs)
            }
            y += mainHeight + gap
        }
        if !subText.isEmpty {
            if subFit.fits {
                subText.draw(at: CGPoint(x: textX, y: y), withAttributes: subFit.attrs)
            } else {
                drawOneLine(subText, in: CGRect(x: textX, y: y, width: maxTextWidth, height: subHeight + 1),
                            alignment: .left, attrs: subFit.attrs)
            }
        }
    }

    /// 拍立得：画面在上，下方白边分三档 —— 上排「左机型 / 右日期」，
    /// 中间签名，最下排补一行拍摄参数。
    ///
    /// 之前的版本只画机型、日期、签名，勾了「拍摄参数」也不显示，白边空着 ——
    /// 这就是用户反馈的「信息没显示全」。现在签名与参数各占一行，互不挤占；
    /// 没签名时参数自动升到中间，白边不会显得空荡。
    private static func drawPolaroid(_ stamp: WatermarkStamp,
                                     photoRect: CGRect,
                                     canvas: CGSize,
                                     in ctx: CGContext) {
        let s = stamp.settings
        let m = stamp.meta
        let width = canvas.width
        let band = canvas.height - photoRect.maxY
        guard band > 8 else { return }

        let edge = width * 0.038
        let smallSize = width * 0.0175
        func smallAttrsFor(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
            attributes(font: font(size: size, .mono),
                       color: UIColor.black.withAlphaComponent(0.52),
                       kern: size * 0.04, shadow: nil, shadowBlur: 0)
        }
        let smallAttrs = smallAttrsFor(smallSize)

        let hasSignature = !s.signature.isEmpty
        let paramsParts: [String] = [
            s.showFilmSim ? m.filmSim : "",
            s.showExposure ? m.exposureLine : "",
            s.showPlace ? m.place : "",
        ].filter { !$0.isEmpty }
        let paramsLine = paramsParts.joined(separator: "  ·  ")
        let hasParams = !paramsLine.isEmpty
        let bandTop = photoRect.maxY
        let contentWidth = max(canvas.width - edge * 2, 1)

        // 上排：左机型 / 右日期。机型必须先把日期和间距让出来，
        // 否则长机型名会直接压到日期上并顶出画布。
        let topY = bandTop + band * 0.10
        let hasDate = s.showDate && !m.date.isEmpty
        let dateBox = hasDate ? m.date.size(withAttributes: smallAttrs) : .zero

        if s.showCamera, !m.camera.isEmpty {
            let maxW = max(contentWidth - dateBox.width - width * 0.02, 1)
            let fit = shrinkToFit(text: m.camera, from: smallSize, minScale: 0.80,
                                  maxWidth: maxW, attrsFor: smallAttrsFor)
            let h = m.camera.size(withAttributes: fit.attrs).height
            if fit.fits {
                m.camera.draw(at: CGPoint(x: edge, y: topY), withAttributes: fit.attrs)
            } else {
                drawOneLine(m.camera, in: CGRect(x: edge, y: topY, width: maxW, height: h + 1),
                            alignment: .left, attrs: fit.attrs)
            }
        }
        if hasDate {
            let fit = shrinkToFit(text: m.date, from: smallSize, minScale: 0.80,
                                  maxWidth: contentWidth, attrsFor: smallAttrsFor)
            let box = m.date.size(withAttributes: fit.attrs)
            if fit.fits {
                m.date.draw(at: CGPoint(x: canvas.width - edge - box.width, y: topY),
                            withAttributes: fit.attrs)
            } else {
                drawOneLine(m.date, in: CGRect(x: edge, y: topY, width: contentWidth, height: box.height + 1),
                            alignment: .right, attrs: fit.attrs)
            }
        }

        let expoSize = width * 0.0165
        func expoAttrsFor(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
            attributes(font: font(size: size, .mono),
                       color: UIColor.black.withAlphaComponent(0.45),
                       kern: size * 0.05, shadow: nil, shadowBlur: 0)
        }

        // 中部：签名
        if hasSignature {
            let scriptSize = width * 0.040
            func scriptAttrsFor(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
                attributes(font: font(size: size, s.font == .mono ? .script : s.font),
                           color: UIColor.black.withAlphaComponent(0.84),
                           kern: 0, shadow: nil, shadowBlur: 0)
            }
            let fit = shrinkToFit(text: s.signature, from: scriptSize, minScale: 0.55,
                                  maxWidth: contentWidth, attrsFor: scriptAttrsFor)
            let box = s.signature.size(withAttributes: fit.attrs)
            let y = bandTop + band * 0.30 + (band * 0.38 - box.height) / 2
            if fit.fits {
                s.signature.draw(at: CGPoint(x: (canvas.width - box.width) / 2, y: y),
                                 withAttributes: fit.attrs)
            } else {
                drawOneLine(s.signature, in: CGRect(x: edge, y: y, width: contentWidth, height: box.height + 1),
                            alignment: .center, attrs: fit.attrs)
            }
        }

        // 底部：拍摄参数。有签名时压在最下面，没签名时升到中间当主角。
        if hasParams {
            let fit = shrinkToFit(text: paramsLine, from: expoSize, minScale: 0.75,
                                  maxWidth: contentWidth, attrsFor: expoAttrsFor)
            let box = paramsLine.size(withAttributes: fit.attrs)
            let y = bandTop + band * (hasSignature ? 0.80 : 0.50)
            if fit.fits {
                paramsLine.draw(at: CGPoint(x: (canvas.width - box.width) / 2, y: y),
                                withAttributes: fit.attrs)
            } else {
                drawOneLine(paramsLine, in: CGRect(x: edge, y: y, width: contentWidth, height: box.height + 1),
                            alignment: .center, attrs: fit.attrs)
            }
        }
    }

    /// 富士字标（官方发布卡版式，照着 fujistyle 类 App 的成品排的）：
    /// 照片下方一条白带，居中依次是品牌标、「Shot on 机型」、镜头+胶片模拟、
    /// （可选）参数·日期·签名小字行。
    ///
    /// 字标按品牌标准画的：特粗无衬线 + 小写 i 的短竖笔，笔头一粒**红色平行四边形**
    /// 当点 —— 这是富士 logo 的识别核心，普通字体打不出来。
    private static func drawBrand(_ stamp: WatermarkStamp,
                                  photoRect: CGRect,
                                  canvas: CGSize,
                                  in ctx: CGContext) {
        let s = stamp.settings
        let m = stamp.meta
        let width = canvas.width
        let bandTop = photoRect.maxY
        let band = canvas.height - bandTop
        guard band > 8 else { return }

        // 先把各行量出来，整体垂直居中 —— 有的行被关掉时不会头重脚轻
        struct Line {
            let height: CGFloat
            let draw: (CGFloat) -> Void    // 传入行顶 y
        }

        // 左右各留 7% 安全边：这个版式的字是居中的，长内容不缩就会两侧同时被画布裁掉。
        let maxLineWidth = width * 0.86
        let logoHasImage = BrandLogo.load() != nil

        /// 居中一行字：先缩字号（下限 82%），仍放不下就走单行省略号
        func centeredLine(_ text: String,
                          size: CGFloat,
                          family: WatermarkFont,
                          color: UIColor,
                          kern: CGFloat) -> Line {
            func attrsFor(_ sz: CGFloat) -> [NSAttributedString.Key: Any] {
                attributes(font: font(size: sz, family), color: color,
                           kern: sz * kern, shadow: nil, shadowBlur: 0)
            }
            let fit = shrinkToFit(text: text, from: size, minScale: 0.82,
                                  maxWidth: maxLineWidth, attrsFor: attrsFor)
            let h = text.size(withAttributes: fit.attrs).height
            return Line(height: h) { y in
                if fit.fits {
                    let box = text.size(withAttributes: fit.attrs)
                    text.draw(at: CGPoint(x: (canvas.width - box.width) / 2, y: y),
                              withAttributes: fit.attrs)
                } else {
                    // 省略号兜底也必须锁在安全边内，不能铺满整个画布
                    let safeX = (canvas.width - maxLineWidth) / 2
                    drawOneLine(text, in: CGRect(x: safeX, y: y, width: maxLineWidth, height: h + 1),
                                alignment: .center, attrs: fit.attrs)
                }
            }
        }

        // 内容比白带高（窄画幅 + 全开）时整体缩一档字号，避免顶到照片上或出画布
        func buildLines(_ scale: CGFloat) -> (lines: [Line], gap: CGFloat) {
            var lines: [Line] = []

            // 第 1 行：品牌标。尺寸按画布宽度取比例，横竖拍视觉一致。
            // 用户没放图（默认情况）时退回文字标。
            let logoWidth = width * 0.215 * scale
            let logoHeight = BrandLogo.height(forWidth: logoWidth)
            let logoRowHeight = logoHasImage
                ? max(logoHeight, width * 0.016 * scale)
                : width * 0.036 * scale
            lines.append(Line(height: logoRowHeight) { y in
                if let logo = BrandLogo.load() {
                    logo.draw(in: CGRect(x: (canvas.width - logoWidth) / 2,
                                         y: y + (logoRowHeight - logoHeight) / 2,
                                         width: logoWidth,
                                         height: logoHeight))
                } else {
                    drawFallbackWordmark(topY: y, cap: logoRowHeight,
                                     centerX: canvas.width / 2,
                                     ink: UIColor.black.withAlphaComponent(0.92),
                                     in: ctx)
                }
            })

            // 第 2 行：Shot on 机型
            if s.showCamera, !m.camera.isEmpty {
                lines.append(centeredLine("Shot on  \(m.camera)",
                                          size: width * 0.0205 * scale,
                                          family: .sans,
                                          color: UIColor.black.withAlphaComponent(0.78),
                                          kern: 0.03))
            }

            // 第 3 行：镜头 · 胶片模拟
            var line3: [String] = []
            if !m.lens.isEmpty { line3.append(m.lens) }
            if s.showFilmSim, !m.filmSim.isEmpty { line3.append(m.filmSim) }
            if !line3.isEmpty {
                lines.append(centeredLine(line3.joined(separator: "  ·  "),
                                          size: width * 0.0165 * scale,
                                          family: .mono,
                                          color: UIColor.black.withAlphaComponent(0.52),
                                          kern: 0.04))
            }

            // 第 4 行（可选小字）：参数 · 地点 · 日期 · 签名
            var line4: [String] = []
            if s.showExposure, !m.exposureLine.isEmpty { line4.append(m.exposureLine) }
            if s.showPlace, !m.place.isEmpty { line4.append(m.place) }
            if s.showDate, !m.date.isEmpty { line4.append(m.date) }
            if !s.signature.isEmpty { line4.append(s.signature) }
            if !line4.isEmpty {
                lines.append(centeredLine(line4.joined(separator: "  ·  "),
                                          size: width * 0.0145 * scale,
                                          family: .mono,
                                          color: UIColor.black.withAlphaComponent(0.40),
                                          kern: 0.04))
            }
            return (lines, width * 0.016 * scale)
        }

        // 字标本身就是内容 —— 全部开关都关也至少画 logo
        let available = max(band - width * 0.012, 1)
        var built = buildLines(1)
        var block = built.lines.reduce(0) { $0 + $1.height }
            + built.gap * CGFloat(max(built.lines.count - 1, 0))
        if block > available {
            let scale = max(0.45, available / block * 0.96)
            built = buildLines(scale)
            block = built.lines.reduce(0) { $0 + $1.height }
                + built.gap * CGFloat(max(built.lines.count - 1, 0))
        }

        var y = bandTop + max((band - block) / 2, 0)
        for (index, line) in built.lines.enumerated() {
            line.draw(y)
            y += line.height
            if index < built.lines.count - 1 { y += built.gap }
        }
    }

    /// 没有品牌图时的手绘字标（中性的占位样式，不代表任何厂商商标）。
    /// 全部尺寸按 cap 高度取比例，放大缩小不变形。
    private static func drawFallbackWordmark(topY: CGFloat, cap: CGFloat,
                                         centerX: CGFloat,
                                         ink: UIColor,
                                         in ctx: CGContext) {
        // 特粗系统字体最接近 logo 的字重。先估 pointSize，再按真实 capHeight 校准一轮。
        var size = cap / 0.70
        var f = UIFont.systemFont(ofSize: size, weight: .black)
        size *= cap / f.capHeight
        f = UIFont.systemFont(ofSize: size, weight: .black)

        let attrs: [NSAttributedString.Key: Any] = [
            .font: f,
            .foregroundColor: ink,
            .kern: -cap * 0.015,     // logo 的字距比正常排版略紧
        ]
        let left = ("FUJ" as NSString).size(withAttributes: attrs).width
        let right = ("FILM" as NSString).size(withAttributes: attrs).width

        let stemW = cap * 0.215
        let stemGap = cap * 0.032
        let total = left + stemGap + stemW + stemGap + right

        // 文字 .draw(at:) 的 y 是 ascender 顶部；基线 = topY + ascender
        let baseline = topY + f.ascender
        let x0 = centerX - total / 2

        ink.setFill()

        // FUJ
        ("FUJ" as NSString).draw(at: CGPoint(x: x0, y: topY), withAttributes: attrs)

        // i 的短竖笔（约为大写字高的一半多，落基线上）
        var x = x0 + left + stemGap
        let stemH = cap * 0.62
        ctx.fill(CGRect(x: x, y: baseline - stemH, width: stemW, height: stemH))

        // 红点：右上斜的平行四边形，悬在竖笔上方。这是整个 logo 唯一的彩色。
        let fujiRed = UIColor(red: 0.86, green: 0.03, blue: 0.14, alpha: 1.0)
        let dotH = cap * 0.26
        let dotBottom = baseline - stemH - cap * 0.04
        let slant = cap * 0.15
        let dx = x
        let path = UIBezierPath()
        path.move(to: CGPoint(x: dx + slant, y: dotBottom))
        path.addLine(to: CGPoint(x: dx + stemW + slant, y: dotBottom))
        path.addLine(to: CGPoint(x: dx + stemW, y: dotBottom - dotH))
        path.addLine(to: CGPoint(x: dx, y: dotBottom - dotH))
        path.close()
        fujiRed.setFill()
        path.fill()

        // FILM
        x += stemW + stemGap
        ink.setFill()
        ("FILM" as NSString).draw(at: CGPoint(x: x, y: topY), withAttributes: attrs)
    }

    /// EXIF 卡片：照片下方一块独立白卡，像画廊作品标签。
    /// 左机型（大）、右签名（斜体）、下一行参数（等宽灰）、右下日期。
    private static func drawCard(_ stamp: WatermarkStamp,
                                 photoRect: CGRect,
                                 canvas: CGSize,
                                 in ctx: CGContext) {
        let s = stamp.settings
        let m = stamp.meta
        let width = canvas.width
        let cardTop = photoRect.maxY
        let cardHeight = canvas.height - cardTop
        guard cardHeight > 8 else { return }

        // 卡片与画面之间一条极细分割线
        ctx.setFillColor(UIColor.black.withAlphaComponent(0.10).cgColor)
        ctx.fill(CGRect(x: 0, y: cardTop, width: canvas.width, height: max(1, width * 0.0008)))

        let edge = width * 0.048
        let contentWidth = max(canvas.width - edge * 2, 1)

        // 第一行：机型（必须给右侧签名留位，否则长机型会顶出画布）
        let titleSize = width * 0.030
        func titleAttrsFor(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
            attributes(font: font(size: size, s.font),
                       color: UIColor.black.withAlphaComponent(0.84),
                       kern: size * 0.02, shadow: nil, shadowBlur: 0)
        }
        let signSize = width * 0.026
        func signAttrsFor(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
            attributes(font: font(size: size, s.font == .mono ? .script : s.font),
                       color: UIColor.black.withAlphaComponent(0.55),
                       kern: 0, shadow: nil, shadowBlur: 0)
        }

        // 先量签名：最多占可用宽度的 45%，超了就缩/省略
        let signFit: (size: CGFloat, attrs: [NSAttributedString.Key: Any], width: CGFloat, fits: Bool)? =
            s.signature.isEmpty ? nil
            : shrinkToFit(text: s.signature, from: signSize, minScale: 0.65,
                          maxWidth: contentWidth * 0.45, attrsFor: signAttrsFor)
        let signWidth = signFit.map { s.signature.size(withAttributes: $0.attrs).width } ?? 0

        if s.showCamera, !m.camera.isEmpty {
            let maxW = max(contentWidth - signWidth - width * 0.03, 1)
            let fit = shrinkToFit(text: m.camera, from: titleSize, minScale: 0.78,
                                  maxWidth: maxW, attrsFor: titleAttrsFor)
            let box = m.camera.size(withAttributes: fit.attrs)
            let y = cardTop + cardHeight * 0.20
            if fit.fits {
                m.camera.draw(at: CGPoint(x: edge, y: y), withAttributes: fit.attrs)
            } else {
                drawOneLine(m.camera, in: CGRect(x: edge, y: y, width: maxW, height: box.height + 1),
                            alignment: .left, attrs: fit.attrs)
            }
        }

        // 第一行右侧：签名（浅色，右对齐）
        if let fit = signFit, !s.signature.isEmpty {
            let box = s.signature.size(withAttributes: fit.attrs)
            let y = cardTop + cardHeight * 0.20 + (titleSize - fit.size) * 0.5
            if fit.fits {
                s.signature.draw(at: CGPoint(x: canvas.width - edge - box.width, y: y),
                                 withAttributes: fit.attrs)
            } else {
                drawOneLine(s.signature, in: CGRect(x: edge, y: y, width: contentWidth, height: box.height + 1),
                            alignment: .right, attrs: fit.attrs)
            }
        }

        // 第二行：参数（等宽灰）。胶片模拟排在最前 —— 它比曝光参数更有「身份感」
        //
        // 这一行和右侧的日期共用一条基线，可用宽度必须先把日期让出来。
        // 加了「地点」之后内容会变长（拍摄参数 + 地名很容易超过半幅），
        // 所以按「先缩字号（下限 78%）→ 再从后往前删」的顺序收，
        // 最后再拿矩形裁一刀兜底：宁可少显示，绝不能压到日期上或者画出画面。
        let subSize = width * 0.0185
        func subAttrsFor(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
            attributes(font: font(size: size, .mono),
                       color: UIColor.black.withAlphaComponent(0.48),
                       kern: size * 0.05, shadow: nil, shadowBlur: 0)
        }

        var subParts: [String] = []
        if s.showFilmSim, !m.filmSim.isEmpty { subParts.append(m.filmSim) }
        if s.showExposure, !m.exposureLine.isEmpty { subParts.append(m.exposureLine) }
        if s.showPlace, !m.place.isEmpty { subParts.append(m.place) }

        let hasDate = s.showDate && !m.date.isEmpty
        var subAttrs = subAttrsFor(subSize)
        let dateWidth = hasDate
            ? m.date.size(withAttributes: subAttrs).width + width * 0.035
            : 0
        let maxSubWidth = max(canvas.width - edge * 2 - dateWidth, 1)

        var subFont = subSize
        var subText = subParts.joined(separator: "  ·  ")
        var subBox = subText.size(withAttributes: subAttrs)
        while subFont > subSize * 0.78, subBox.width > maxSubWidth {
            subFont *= 0.94
            subAttrs = subAttrsFor(subFont)
            subBox = subText.size(withAttributes: subAttrs)
        }
        while subParts.count > 1, subBox.width > maxSubWidth {
            subParts.removeLast()
            subText = subParts.joined(separator: "  ·  ")
            subBox = subText.size(withAttributes: subAttrs)
        }

        if !subText.isEmpty {
            let textY = cardTop + cardHeight * 0.58
            ctx.saveGState()
            ctx.clip(to: CGRect(x: edge, y: textY,
                                width: maxSubWidth, height: subBox.height + 2))
            subText.draw(at: CGPoint(x: edge, y: textY), withAttributes: subAttrs)
            ctx.restoreGState()
        }

        // 第二行右侧：日期
        if hasDate {
            let dateAttrs = subAttrsFor(subSize)
            let box = m.date.size(withAttributes: dateAttrs)
            m.date.draw(at: CGPoint(x: canvas.width - edge - box.width,
                                    y: cardTop + cardHeight * 0.58),
                        withAttributes: dateAttrs)
        }
    }

    /// 画廊白框：四周留白，底部一行小字。最克制的作品级排版。
    private static func drawGallery(_ stamp: WatermarkStamp,
                                    photoRect: CGRect,
                                    canvas: CGSize,
                                    in ctx: CGContext) {
        let s = stamp.settings
        let m = stamp.meta
        let width = canvas.width
        let belowTop = photoRect.maxY
        let belowHeight = canvas.height - belowTop
        guard belowHeight > 8 else { return }

        var parts: [String] = []
        if s.showCamera, !m.camera.isEmpty { parts.append(m.camera) }
        if s.showFilmSim, !m.filmSim.isEmpty { parts.append(m.filmSim) }
        if s.showExposure, !m.exposureLine.isEmpty { parts.append(m.exposureLine) }
        if s.showPlace, !m.place.isEmpty { parts.append(m.place) }
        if s.showDate, !m.date.isEmpty { parts.append(m.date) }
        if !s.signature.isEmpty { parts.append(s.signature) }
        guard !parts.isEmpty else { return }

        let fontSize = width * 0.016
        let attrs = attributes(font: font(size: fontSize, s.font),
                               color: UIColor.black.withAlphaComponent(0.45),
                               kern: fontSize * 0.10, shadow: nil, shadowBlur: 0)
        let text = parts.joined(separator: "   ·   ")
        let size = text.size(withAttributes: attrs)

        let maxWidth = canvas.width - width * 0.09 * 2
        if size.width > maxWidth {
            // 先把字缩小一号再试（下限 78%），缩到放不下才只留机型 + 参数
            var smallSize = fontSize * 0.94
            var smallAttrs = attributes(font: font(size: smallSize, s.font),
                                        color: UIColor.black.withAlphaComponent(0.45),
                                        kern: smallSize * 0.10, shadow: nil, shadowBlur: 0)
            var smallBox = text.size(withAttributes: smallAttrs)
            while smallSize > fontSize * 0.78, smallBox.width > maxWidth {
                smallSize *= 0.94
                smallAttrs = attributes(font: font(size: smallSize, s.font),
                                        color: UIColor.black.withAlphaComponent(0.45),
                                        kern: smallSize * 0.10, shadow: nil, shadowBlur: 0)
                smallBox = text.size(withAttributes: smallAttrs)
            }
            if smallBox.width <= maxWidth {
                text.draw(at: CGPoint(x: (canvas.width - smallBox.width) / 2,
                                      y: belowTop + belowHeight * 0.5 - smallBox.height / 2),
                          withAttributes: smallAttrs)
                return
            }

            // 白框版式的字已经很小了，实在放不下就只留机型 + 参数
            var trimmed: [String] = []
            if s.showCamera, !m.camera.isEmpty { trimmed.append(m.camera) }
            if s.showExposure, !m.exposureLine.isEmpty { trimmed.append(m.exposureLine) }
            guard !trimmed.isEmpty else { return }
            let shorter = trimmed.joined(separator: "   ·   ")
            func attrsFor(_ sz: CGFloat) -> [NSAttributedString.Key: Any] {
                attributes(font: font(size: sz, s.font),
                           color: UIColor.black.withAlphaComponent(0.45),
                           kern: sz * 0.10, shadow: nil, shadowBlur: 0)
            }
            let fit = shrinkToFit(text: shorter, from: fontSize, minScale: 0.60,
                                  maxWidth: maxWidth, attrsFor: attrsFor)
            let shorterSize = shorter.size(withAttributes: fit.attrs)
            let y = belowTop + belowHeight * 0.5 - shorterSize.height / 2
            if fit.fits {
                shorter.draw(at: CGPoint(x: (canvas.width - shorterSize.width) / 2, y: y),
                             withAttributes: fit.attrs)
            } else {
                drawOneLine(shorter, in: CGRect(x: (canvas.width - maxWidth) / 2, y: y,
                                                width: maxWidth, height: shorterSize.height + 1),
                            alignment: .center, attrs: fit.attrs)
            }
            return
        }

        text.draw(at: CGPoint(x: (canvas.width - size.width) / 2,
                              y: belowTop + belowHeight * 0.5 - size.height / 2),
                  withAttributes: attrs)
        _ = size
    }

    /// 日期戳：右下角橙色数码日期，像卡片机打在底片上的那种。
    ///
    /// 这个版式的全部意义就是日期，所以不看「日期」开关 —— 关了它这个版式就没内容了。
    private static func drawDate(_ stamp: WatermarkStamp,
                                 photoRect: CGRect,
                                 canvas: CGSize,
                                 in ctx: CGContext) {
        let m = stamp.meta
        guard !m.date.isEmpty else { return }
        let width = canvas.width
        let fontSize = width * 0.033
        let pad = width * 0.040

        // 复古日期戳的橙：偏红一点，避免看着像警告色
        let orange = UIColor(red: 1.0, green: 0.45, blue: 0.08, alpha: 0.92)
        func attrsFor(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
            let f = UIFont(name: "DINAlternate-Bold", size: size)
                ?? UIFont.monospacedSystemFont(ofSize: size, weight: .bold)
            let sh = NSShadow()
            sh.shadowColor = UIColor(red: 0.95, green: 0.35, blue: 0.05, alpha: 0.55)
            sh.shadowBlurRadius = size * 0.35
            sh.shadowOffset = .zero
            return [.font: f, .foregroundColor: orange, .kern: size * 0.10, .shadow: sh]
        }

        // 相机日期戳是空格分隔的三段。日期本身也可能很长（带时分秒），出界就缩/省略。
        let text = m.date.replacingOccurrences(of: ".", with: " ")
        let maxWidth = max(photoRect.width - pad * 2, 1)
        let fit = shrinkToFit(text: text, from: fontSize, minScale: 0.70,
                              maxWidth: maxWidth, attrsFor: attrsFor)
        let size = text.size(withAttributes: fit.attrs)
        let y = photoRect.maxY - pad - size.height
        if fit.fits {
            text.draw(at: CGPoint(x: photoRect.maxX - pad - size.width, y: y),
                      withAttributes: fit.attrs)
        } else {
            drawOneLine(text, in: CGRect(x: photoRect.minX + pad, y: y,
                                         width: maxWidth, height: size.height + 1),
                        alignment: .right, attrs: fit.attrs)
        }
    }

    /// 胶片齿孔：上下黑边 + 一排齿孔 + 底部参数行
    private static func drawFilm(_ stamp: WatermarkStamp,
                                 photoRect: CGRect,
                                 canvas: CGSize,
                                 in ctx: CGContext) {
        let s = stamp.settings
        let m = stamp.meta
        let width = canvas.width
        let band = canvas.width * 0.062
        guard band > 4 else { return }

        // 齿孔：横长方形的圆角矩形（135 胶卷的真实比例约 3:2），等距排列，避开左右留白
        let holeWidth = width * 0.030
        let holeHeight = band * 0.32
        let spacing = holeWidth * 1.55
        let margin = width * 0.045
        let usable = width - margin * 2
        let count = max(2, Int(usable / spacing))
        let startX = margin + (usable - CGFloat(count) * spacing) / 2 + (spacing - holeWidth) / 2

        ctx.setFillColor(UIColor.white.withAlphaComponent(0.62).cgColor)
        for i in 0..<count {
            let x = startX + CGFloat(i) * spacing
            let radius = holeHeight * 0.28
            for y in [band * 0.30 - holeHeight / 2, canvas.height - band * 0.70 - holeHeight / 2] {
                let path = UIBezierPath(roundedRect: CGRect(x: x, y: y, width: holeWidth, height: holeHeight),
                                        cornerRadius: radius)
                ctx.addPath(path.cgPath)
                ctx.fillPath()
            }
        }

        // 底部参数行。竖拍画幅窄，全开时一行放不下 —— 先缩字号（下限 72%），
        // 还放不下才从右往左删（先牺牲签名，最后只剩机型+参数）。绝不画出边界。
        var parts: [String] = []
        if s.showCamera, !m.camera.isEmpty { parts.append(m.camera) }
        if s.showFilmSim, !m.filmSim.isEmpty { parts.append(m.filmSim) }
        if s.showExposure, !m.exposureLine.isEmpty { parts.append(m.exposureLine) }
        if s.showPlace, !m.place.isEmpty { parts.append(m.place) }
        if s.showDate, !m.date.isEmpty { parts.append(m.date) }
        if !s.signature.isEmpty { parts.append(s.signature) }
        guard !parts.isEmpty else { return }

        let maxWidth = width - margin * 2
        func attrsFor(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
            attributes(font: font(size: size, s.font),
                       color: UIColor.white.withAlphaComponent(0.78),
                       kern: size * 0.08, shadow: nil, shadowBlur: 0)
        }

        var fontSize = width * 0.0175
        var attrs = attrsFor(fontSize)
        var text = parts.joined(separator: "   ·   ")
        var size = text.size(withAttributes: attrs)
        while fontSize > width * 0.0175 * 0.72, size.width > maxWidth {
            fontSize *= 0.94
            attrs = attrsFor(fontSize)
            size = text.size(withAttributes: attrs)
        }
        while parts.count > 1, size.width > maxWidth {
            parts.removeLast()
            text = parts.joined(separator: "   ·   ")
            size = text.size(withAttributes: attrs)
        }

        // 放在下黑边的下半部分，齿孔下面。剩下最后一段仍然超宽时用省略号兜底。
        let textY = canvas.height - band * 0.30 - size.height / 2
        if size.width > maxWidth {
            drawOneLine(text, in: CGRect(x: margin, y: textY, width: maxWidth, height: size.height + 1),
                        alignment: .left, attrs: attrs)
        } else {
            text.draw(at: CGPoint(x: (canvas.width - size.width) / 2, y: textY),
                      withAttributes: attrs)
        }
    }

    // MARK: 字体与样式

    static func font(size: CGFloat, _ style: WatermarkFont) -> UIFont {
        switch style {
        case .mono:
            return UIFont.monospacedSystemFont(ofSize: size, weight: .medium)
        case .sans:
            // 苹方：最干净的中文黑体，参数不抢戏
            return UIFont.systemFont(ofSize: size, weight: .regular)
        case .serif:
            // 中文宋体，英文回退到 Times 系
            return UIFont(name: "SongtiSC-Regular", size: size)
                ?? UIFont(name: "Songti SC", size: size)
                ?? UIFont(name: "STSongti-SC-Regular", size: size)
                ?? UIFont(name: "TimesNewRomanPSMT", size: size)
                ?? UIFont.systemFont(ofSize: size, weight: .regular)
        case .kai:
            // 楷体：最「文青」的一款，适合签名和画廊白框
            return UIFont(name: "KaitiSC-Regular", size: size)
                ?? UIFont(name: "Kaiti SC", size: size)
                ?? UIFont(name: "STKaiti", size: size)
                ?? UIFont(name: "SongtiSC-Regular", size: size)
                ?? UIFont.systemFont(ofSize: size, weight: .regular)
        case .rounded:
            let base = UIFont.systemFont(ofSize: size, weight: .medium)
            if let rounded = base.fontDescriptor.withDesign(.rounded) {
                return UIFont(descriptor: rounded, size: size)
            }
            return UIFont(name: "Yuanti SC", size: size) ?? base
        case .script:
            // iOS 没有内置中文手写体，中文会 fallback 到系统字体
            return UIFont(name: "SnellRoundhand-Bold", size: size)
                ?? UIFont(name: "SnellRoundhand", size: size)
                ?? UIFont.italicSystemFont(ofSize: size)
        }
    }

    private static func attributes(font: UIFont,
                                   color: UIColor,
                                   kern: CGFloat,
                                   shadow: UIColor?,
                                   shadowBlur: CGFloat,
                                   stroke: UIColor? = nil) -> [NSAttributedString.Key: Any] {
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .kern: kern,
        ]
        if let shadow {
            let s = NSShadow()
            s.shadowColor = shadow
            s.shadowBlurRadius = shadowBlur
            s.shadowOffset = .zero
            attrs[.shadow] = s
        }
        // 细描边：白字配暗边、黑字配亮边。阴影解决不了「水印一半压在暗处一半压在
        // 亮处」的情况（整块区域的平均亮度只决定黑白，管不了局部反差），
        // 描边是把两种背景都照顾到的兜底。负值 strokeWidth = 描边画在字形外圈，
        // 不会吃掉笔画本身。有底色的版式（信息条/拍立得/齿孔）不需要。
        if let stroke {
            attrs[.strokeColor] = stroke
            attrs[.strokeWidth] = -font.pointSize * 0.055
        }
        return attrs
    }

    // MARK: 工具

    static func upright(_ image: CGImage, orientation: UInt32) -> CGImage {
        guard orientation != 1 else { return image }
        let swaps = (2...8).contains(Int(orientation)) && [5, 6, 7, 8].contains(Int(orientation))
        let size = swaps
            ? CGSize(width: image.height, height: image.width)
            : CGSize(width: image.width, height: image.height)

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let output = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIImage(cgImage: image, scale: 1, orientation: UIImage.Orientation(rawValue: Int(orientation)) ?? .up)
                .draw(in: CGRect(origin: .zero, size: size))
        }
        return output.cgImage ?? image
    }

    /// 只带「出处」那一半：拍摄时间、镜头、机身、GPS 都留着，
    /// 像素尺寸交给编码器自己写，免得和实际尺寸对不上。
    static func preservedMetadata(from props: [CFString: Any]) -> [CFString: Any] {
        var meta: [CFString: Any] = [:]
        if var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = nil
            exif[kCGImagePropertyExifPixelYDimension] = nil
            meta[kCGImagePropertyExifDictionary] = exif
        }
        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            meta[kCGImagePropertyTIFFDictionary] = tiff
        }
        if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] {
            meta[kCGImagePropertyGPSDictionary] = gps
        }
        if let iptc = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
            meta[kCGImagePropertyIPTCDictionary] = iptc
        }
        return meta
    }
}
