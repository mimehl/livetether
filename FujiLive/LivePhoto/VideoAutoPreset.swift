//
//  VideoAutoPreset.swift
//  FujiLive
//
//  「拍一段视频 → 自动截成 Live 图」的参数。
//
//  和手动剪辑器的区别只有一个：这里把人的三次拖动换成了三个固定档位——
//
//    · 截多长      duration（2–3 秒，iOS 对 Live 图的上限）
//    · 从哪截      segmentAnchor：结尾 / 开头 / 正中
//    · 封面取哪帧  coverAnchor：片段起点 / 中点 / 结尾 / 结束前 N 秒
//
//  相机拍完视频、从相册导入、从 SD 卡导入，都走同一份预设，
//  这样「我以为它会截结尾 2.5 秒」不会因为入口不同而变成别的东西。
//

import Foundation

// MARK: - 截取位置

enum VideoSegmentAnchor: String, CaseIterable, Codable, Identifiable {
    case tail
    case head
    case middle

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tail:   return String(localized: "结尾")
        case .head:   return String(localized: "开头")
        case .middle: return String(localized: "中间")
        }
    }

    var detail: String {
        switch self {
        case .tail:   return String(localized: "从视频结尾往前数，适合记录「动作的收尾」")
        case .head:   return String(localized: "从视频开头往后数，适合记录「起手第一下」")
        case .middle: return String(localized: "取正中一段，适合整段里最稳的那几秒")
        }
    }
}

// MARK: - 封面帧位置

enum VideoCoverAnchor: String, CaseIterable, Codable, Identifiable {
    case start
    case middle
    case end
    case beforeEnd

    var id: String { rawValue }

    var title: String {
        switch self {
        case .start:     return String(localized: "起点")
        case .middle:    return String(localized: "中点")
        case .end:       return String(localized: "结尾")
        case .beforeEnd: return String(localized: "结束前")
        }
    }

    var detail: String {
        switch self {
        case .start:     return String(localized: "相册里显示片段第一帧，长按接着往后播")
        case .middle:    return String(localized: "和 iPhone 原生 Live 图最像，前后都有动态")
        case .end:       return String(localized: "相册里显示最后一帧，也是最常用来「定格收尾画面」的选择")
        case .beforeEnd: return String(localized: "相册里显示离结束还差一点点的那一帧")
        }
    }
}

// MARK: - 预设本体

struct VideoAutoPreset: Codable, Equatable {

    /// 拿到的视频直接出图，不弹剪辑器
    var autoGenerate: Bool = true

    /// 片段时长（秒）
    var duration: Double = 2.5

    /// 从哪截
    var segmentAnchor: VideoSegmentAnchor = .tail

    /// 封面取哪一帧
    var coverAnchor: VideoCoverAnchor = .end

    /// coverAnchor == .beforeEnd 时用：离结束还有几秒
    var beforeEndSeconds: Double = 0.5

    // MARK: 约束

    /// Live 图动态部分的硬上限是 3 秒，短于 2 秒又太像静态
    var clampedDuration: Double {
        min(max(duration, VideoEditOptions.minDuration), VideoEditOptions.maxDuration)
    }

    /// 文件里最后一帧的时间戳可能等于时长，精确 seek 会失败，所以留一点余量
    static let tailEpsilon: Double = 0.05

    // MARK: 换算成剪辑器认的参数

    func options(forTotal total: Double) -> VideoEditOptions {
        guard total > 0 else {
            return VideoEditOptions(coverTime: 0,
                                    segmentStart: 0,
                                    segmentDuration: VideoEditOptions.minDuration)
        }

        // 视频本身比设定时长还短时，就整段用掉，让上层决定要不要拒绝
        let span = min(clampedDuration, total)

        let start: Double
        switch segmentAnchor {
        case .tail:   start = max(total - span, 0)
        case .head:   start = 0
        case .middle: start = max((total - span) / 2, 0)
        }

        let end = min(start + span, total)

        let cover: Double
        switch coverAnchor {
        case .start:     cover = start
        case .middle:    cover = start + span / 2
        case .end:       cover = end
        case .beforeEnd: cover = end - min(max(beforeEndSeconds, 0), span)
        }

        return VideoEditOptions(coverTime: min(max(cover, 0), max(total - Self.tailEpsilon, 0)),
                                segmentStart: start,
                                segmentDuration: span)
    }

    // MARK: 文案

    var summary: String {
        let seconds = String(format: "%.1f", clampedDuration)

        let segment: String
        switch segmentAnchor {
        case .tail:   segment = String(localized: "取视频最后 \(seconds) 秒")
        case .head:   segment = String(localized: "取视频开头 \(seconds) 秒")
        case .middle: segment = String(localized: "取视频正中 \(seconds) 秒")
        }

        let cover: String
        switch coverAnchor {
        case .start:     cover = "封面＝片段起点"
        case .middle:    cover = "封面＝片段中点"
        case .end:       cover = "封面＝片段结尾"
        case .beforeEnd:
            cover = "封面＝结束前 \(String(format: "%.1f", beforeEndSeconds)) 秒"
        }

        return segment + " · " + cover
    }

    // MARK: 持久化
    //
    // 参数很少、也没有跨版本迁移的必要，直接 JSON 塞 UserDefaults。

    private static let storageKey = "fujilive.videoPreset.v1"

    static func load() -> VideoAutoPreset {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let preset = try? JSONDecoder().decode(VideoAutoPreset.self, from: data) else {
            return VideoAutoPreset()
        }
        return preset
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}
