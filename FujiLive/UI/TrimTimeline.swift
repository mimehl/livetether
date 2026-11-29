//
//  TrimTimeline.swift
//  FujiLive
//
//  图库（Apple Photos）风格的裁剪时间线，参考大疆 Mimo 的排版：
//
//    · 整条胶片条铺满全宽，代表完整素材时长；
//    · 选中片段是一个白框窗口，两端白色手柄可拖拽裁剪（窗口外压暗）；
//    · 一条白色竖线 = 封面帧位置，可拖；
//    · 播放中显示橙色播放头，和实时预览画面同步。
//
//  拖拽用绝对坐标换算（location.x → 时间），不累积 translation，
//  在 ScrollView 里也不会和滚动手势打架（手柄用 highPriorityGesture）。
//

import SwiftUI
import UIKit

struct TrimTimeline: View {

    let total: Double
    /// 整条素材的胶片条缩略图（均匀覆盖 [0, total]）
    let thumbs: [UIImage]

    @Binding var segmentStart: Double
    @Binding var segmentDuration: Double
    let minDuration: Double
    let maxDuration: Double

    /// 封面帧位置
    @Binding var coverTime: Double
    /// 是否显示封面线（拼接编辑器里没有封面概念，关掉）
    var showsCoverLine: Bool = true
    /// 播放头位置（秒）；不播放时传 nil
    var playheadTime: Double?

    /// 拖窗口手柄开始/结束
    var onTrimChanged: (Bool) -> Void = { _ in }
    /// 拖封面线开始/结束
    var onCoverChanged: (Bool) -> Void = { _ in }
    /// 片段起点变了（左手柄拖动落定）——拼接编辑器用它刷新该段的起点帧预览
    var onSegmentStartChanged: () -> Void = {}

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let h = geo.size.height
            let pxPerSec = w / CGFloat(max(total, 0.1))
            let xStart = CGFloat(segmentStart) * pxPerSec
            let xEnd = CGFloat(segmentStart + segmentDuration) * pxPerSec
            let thumbW = w / CGFloat(max(thumbs.count, 1))

            ZStack(alignment: .leading) {
                // 胶片条
                HStack(spacing: 1) {
                    ForEach(Array(thumbs.enumerated()), id: \.offset) { _, image in
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: thumbW, height: h)
                            .clipped()
                    }
                }
                .frame(width: w, height: h)

                // 窗口外压暗
                HStack(spacing: 0) {
                    Rectangle().fill(Color.black.opacity(0.55))
                        .frame(width: max(xStart, 0))
                    Rectangle().fill(Color.clear)
                        .frame(width: max(xEnd - max(xStart, 0), 0))
                    Rectangle().fill(Color.black.opacity(0.55))
                }
                .frame(width: w, height: h)

                // 选中窗口白框
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(Color.white, lineWidth: 2)
                    .frame(width: max(xEnd - xStart, 8), height: h)
                    .offset(x: xStart)

                // 左手柄：拖 = 改片段起点
                handle(centerX: xStart, height: h, isStart: true) { location in
                    onTrimChanged(true)
                    let t = Double(location.x / pxPerSec)
                    let upper = min(segmentStart + segmentDuration - minDuration,
                                    total - segmentDuration)
                    segmentStart = min(max(t, 0), max(upper, 0))
                }

                // 右手柄：拖 = 改片段时长
                handle(centerX: xEnd, height: h) { location in
                    onTrimChanged(true)
                    let t = Double(location.x / pxPerSec)
                    let newEnd = min(max(t, segmentStart + minDuration),
                                     min(segmentStart + maxDuration, total))
                    segmentDuration = max(newEnd - segmentStart, minDuration)
                }

                // 封面白线（可拖）
                if showsCoverLine {
                    let xCover = CGFloat(coverTime) * pxPerSec
                    Rectangle()
                        .fill(Color.white)
                        .frame(width: 2, height: h)
                        .overlay(alignment: .top) {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 10, height: 10)
                                .offset(y: -3)
                                .shadow(radius: 1)
                        }
                        .frame(width: 32, height: h)
                        .contentShape(Rectangle())
                        .offset(x: xCover - 16)
                        .highPriorityGesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                                .onChanged { value in
                                    onCoverChanged(true)
                                    let t = Double(value.location.x / pxPerSec)
                                    coverTime = min(max(t, 0), total)
                                }
                                .onEnded { _ in onCoverChanged(false) }
                        )
                }

                // 播放头
                if let playheadTime {
                    Rectangle()
                        .fill(Color.fuji)
                        .frame(width: 2.5, height: h + 4)
                        .shadow(radius: 1.5)
                        .offset(x: CGFloat(playheadTime) * pxPerSec - 1.25)
                }
            }
            .frame(width: w, height: h)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
    }

    // MARK: - 手柄（12pt 视觉宽度，36pt 命中区，中心对齐到 x）

    private func handle(centerX x: CGFloat,
                        height: CGFloat,
                        isStart: Bool = false,
                        onDrag: @escaping (CGPoint) -> Void) -> some View {
        RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(Color.white)
            .frame(width: 12, height: min(46, height + 8))
            .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
            .overlay {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .stroke(Color.black.opacity(0.15), lineWidth: 0.5)
            }
            .frame(width: 36, height: height)
            .contentShape(Rectangle())
            .offset(x: x - 18)
            .highPriorityGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in onDrag(value.location) }
                    .onEnded { _ in
                        onTrimChanged(false)
                        if isStart { onSegmentStartChanged() }
                    }
            )
    }
}
