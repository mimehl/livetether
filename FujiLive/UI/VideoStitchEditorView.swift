//
//  VideoStitchEditorView.swift
//  FujiLive
//
//  多视频分屏合拍 Live 图的编辑界面（单拼 / 双拼 / 三拼 / 四拼）。
//
//  规则刻意做得直白：
//    · 所有段同时播放，画面叠在同一个画布上（双拼上下、三拼上中下、四拼田字格）；
//    · 画布比例由各段画面自适应（垂直拼接 → 竖画幅），每段画面按原比例铺满自己的格子；
//    · 每段各自选「从哪开始」，时长所有段共用一个（拖任何一段全部同步），锁 2–3 秒；
//    · 封面 = 各段起点画面按分屏布局合成，和成品逐像素一致。
//
//  界面从上到下：分屏封面预览 → 段落位置一览 → 每段的卡片（裁剪时间线）。
//

import SwiftUI
import UIKit
import AVFoundation

struct VideoStitchEditorView: View {

    let session: VideoStitchSession

    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    /// 单段的可调状态（下标与 session.clips 对应）
    private struct ClipState {
        var start: Double = 0
        var duration: Double = 1
        var sourceDuration: Double = 0
        /// 整条素材的胶片条（均匀覆盖 [0, sourceDuration]，给裁剪时间线用）
        var thumbs: [UIImage] = []
    }

    @State private var states: [ClipState] = []
    /// 显示顺序，存的是 session.clips 的下标
    @State private var order: [Int] = []
    /// 每段「起点那一帧」的预览图（下标与 clips 对应），封面预览按分屏布局拼这些帧
    @State private var startImages: [UIImage?] = []

    @State private var thumbsTasks: [Int: Task<Void, Never>] = [:]
    @State private var startImageTasks: [Int: Task<Void, Never>] = [:]

    /// 分屏合拍是所有段同时播放，成片时长 = 最长段（编辑器已把各段时长同步成一致）
    private var totalDuration: Double {
        states.map(\.duration).max() ?? 0
    }
    private var totalValid: Bool {
        totalDuration >= VideoEditOptions.minDuration - 0.01 &&
        totalDuration <= VideoEditOptions.maxDuration + 0.01
    }

    /// 防呆：拼接至少 2 段（1 段就是全屏单格，等于普通「视频转 Live」，不该走拼接）
    private var enoughClips: Bool { session.clips.count >= 2 }
    private var canGenerate: Bool { enoughClips && totalValid }

    /// 与 VideoLivePhotoBuilder 同一套排版：画布比例由各段画面比例算出来，
    /// 竖着拼就是竖画幅，不会再出现「横画布里两条细横条」。
    private var stitchLayout: StitchLayout {
        var aspects: [CGFloat] = []
        for index in order {
            if startImages.indices.contains(index),
               let image = startImages[index],
               image.size.height > 0, image.size.width > 0 {
                aspects.append(image.size.width / image.size.height)
            } else {
                aspects.append(9.0 / 16.0)   // 帧还没加载好时先按竖构图占位
            }
        }
        return StitchLayout(aspects: aspects)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    coverCard
                    orderCard
                    ForEach(order, id: \.self) { index in
                        clipCard(index)
                    }
                    hintCard
                }
                .padding(16)
            }
            .background(Color.pageBackground)
            .navigationTitle(String(localized: "\(session.clips.count) 段拼接 Live 图"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        thumbsTasks.values.forEach { $0.cancel() }
                        startImageTasks.values.forEach { $0.cancel() }
                        app.closeStitchEditor()
                    }
                    .disabled(app.isBusy)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        generate()
                    } label: {
                        if app.isBusy {
                            ProgressView()
                        } else {
                            Text("生成").bold()
                        }
                    }
                    .disabled(app.isBusy || !canGenerate)
                }
            }
            .interactiveDismissDisabled(app.isBusy)
        }
        .onAppear(perform: bootstrap)
        .onDisappear {
            thumbsTasks.values.forEach { $0.cancel() }
            startImageTasks.values.forEach { $0.cancel() }
        }
    }

    // MARK: - 分屏封面预览

    /// 各段起点帧按分屏布局拼出来的封面预览 —— 和成品静帧的构图完全一致
    private var coverCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Color.black

                if startImages.allSatisfy({ $0 != nil }) {
                    // 画布比例自适应：竖着拼 → 竖画幅预览
                    splitPreview
                        .aspectRatio(stitchLayout.canvasAspect, contentMode: .fit)
                        .padding(8)
                } else {
                    ProgressView().tint(.white)
                        .frame(height: 200)
                }

                VStack {
                    Spacer()
                    HStack {
                        Label("封面预览 · 各段起点合成", systemImage: "photo")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.55), in: Capsule())
                            .padding(8)
                        Spacer()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: 320)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            HStack {
                Text("总时长")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(String(format: "%.1f 秒", totalDuration))
                    .font(.caption.monospacedDigit().weight(.bold))
                    .foregroundStyle(totalValid ? Color.fuji : Color.red)
                if !totalValid {
                    Text("（需 2.0–3.0 秒）")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
                if !enoughClips {
                    Text("（至少 2 段才能拼接）")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
                Spacer()
                Text(String(localized: "\(session.clips.count) 段同框 · 画幅自适应"))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.top, 8)
        }
    }

    /// 分屏布局：双拼上下、三拼上中下、四拼田字格；行高按各段画面比例自适应
    @ViewBuilder private var splitPreview: some View {
        let layout = stitchLayout
        let total = max(layout.rowRatios.reduce(0, +), 0.0001)
        GeometryReader { geo in
            VStack(spacing: 0) {
                ForEach(0..<layout.rows, id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(0..<layout.cols, id: \.self) { col in
                            let slot = row * layout.cols + col
                            if slot < order.count {
                                startCell(order[slot])
                            } else {
                                Color.black
                            }
                        }
                    }
                    .frame(height: geo.size.height * layout.rowRatios[row] / total)
                }
            }
        }
    }

    /// 单格：对应 builder 里 aspect-fill 的几何，画面裁切对齐、居中
    private func startCell(_ index: Int) -> some View {
        ZStack {
            Color.black
            if let image = startImages.indices.contains(index) ? startImages[index] : nil {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ProgressView().tint(.white.opacity(0.6))
            }
        }
        .clipped()
    }

    // MARK: - 段落顺序

    private var orderCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(session.clips.count == 4 ? "画面位置（田字格）" : "画面位置（从上到下）")
                .font(.subheadline.weight(.medium))

            HStack(spacing: 6) {
                ForEach(Array(order.enumerated()), id: \.offset) { position, index in
                    if position > 0 {
                        Image(systemName: session.clips.count == 4 ? "arrowtriangle.right.fill" : "arrow.down")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                    clipBadge(index, position: position)
                }
            }

            Text("每格 = 一段视频的画面，按各自比例铺满，画布随比例自适应。上下箭头调换画面位置。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func clipBadge(_ index: Int, position: Int) -> some View {
        VStack(spacing: 3) {
            ZStack(alignment: .topLeading) {
                if let thumb = states[index].thumbs.first {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                } else {
                    Rectangle().fill(Color(.tertiarySystemFill))
                }
                Text("\(position + 1)")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(3)
                    .background(Color.black.opacity(0.5), in: Circle())
                    .padding(3)
            }
            .frame(width: 54, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            Text(session.clips[index].name)
                .font(.system(size: 8))
                .lineLimit(1)
                .frame(width: 54)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 单段卡片

    private func clipCard(_ index: Int) -> some View {
        Group {
            // 视频时长还没解析出来时，滑块的范围是非法的
            //（Slider 的 stride 会断言闪退），先给占位卡片
            if states[index].sourceDuration > 0.45 {
                loadedClipCard(index)
            } else {
                VStack(spacing: 8) {
                    HStack {
                        Text(String(localized: "第 \(index + 1) 段"))
                            .font(.subheadline.weight(.semibold))
                        Text(session.clips[index].name)
                            .font(.caption)
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在解析视频…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 56)
                }
                .padding(14)
                .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }

    private func loadedClipCard(_ index: Int) -> some View {
        let state = states[index]

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(String(localized: "第 \(index + 1) 段"))
                    .font(.subheadline.weight(.semibold))
                Text(session.clips[index].name)
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                Spacer()
                moveButtons(index)
            }

            // 图库式裁剪时间线：拖左手柄选起点，拖右手柄改时长（全段同步）
            if state.thumbs.isEmpty {
                HStack {
                    ProgressView()
                    Text("正在取帧…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 48)
            } else {
                TrimTimeline(total: state.sourceDuration,
                             thumbs: state.thumbs,
                             segmentStart: Binding(
                                get: { states[index].start },
                                set: { states[index].start = min(max($0, 0),
                                                                 max(state.sourceDuration - states[index].duration, 0)) }),
                             segmentDuration: Binding(
                                get: { states[index].duration },
                                set: { newDuration in
                                    let clipped = min(max(newDuration, 0.4), min(state.sourceDuration, 3.0))
                                    // 分屏同时播放：一段改时长，所有段同步
                                    for i in states.indices {
                                        states[i].duration = clipped
                                        let sd = states[i].sourceDuration
                                        states[i].start = min(states[i].start, max(sd - clipped, 0))
                                    }
                                }),
                             minDuration: 0.4,
                             maxDuration: 3.0,
                             coverTime: .constant(0),
                             showsCoverLine: false,
                             onSegmentStartChanged: { refreshStartImage(index) })
                    .frame(height: 48)
            }

            HStack {
                Text(timeText(state.start))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text("时长 \(String(format: "%.1f", state.duration)) 秒")
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(Color.fuji)
                Spacer()
                Text(timeText(state.start + state.duration))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func moveButtons(_ index: Int) -> some View {
        HStack(spacing: 2) {
            Button {
                move(index, by: -1)
            } label: {
                Image(systemName: "arrow.up")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.plain)
            .disabled(index == 0 || app.isBusy)

            Button {
                move(index, by: 1)
            } label: {
                Image(systemName: "arrow.down")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.plain)
            .disabled(index == session.clips.count - 1 || app.isBusy)
        }
        .foregroundStyle(Color.secondary)
    }

    // MARK: - 提示

    private var hintCard: some View {
        Text("分屏合拍（同大疆 Pocket / Mimo）：所有片段同时播放，画面叠在同一个画布上——双拼上下两格、三拼上中下、四拼田字格。画布比例由各段画面自己算：两段横画面竖着叠会自动变成接近方形/竖的构图，两段竖画面就更竖，横竖混排也不会出现细横条。拖时间线左手柄选每段的起点，右手柄改时长（所有段同步），锁 2–3 秒。")
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 12)
    }

    // MARK: - 行为

    @MainActor private func bootstrap() {
        let count = session.clips.count
        order = Array(0..<count)

        // 时长还没解析出来，先按 2.5 秒占位，解析完再夹到每段实际可用的范围
        var initial: [ClipState] = []
        for _ in 0..<count {
            var state = ClipState()
            state.duration = 2.5
            initial.append(state)
        }
        states = initial
        startImages = Array(repeating: nil, count: count)

        Task {
            for index in 0..<count {
                let duration = session.clips[index].extractor.duration
                // 分屏同时播放：各段共用一个时长，默认 2.5 秒、取每段的结尾
                let clipDuration = min(2.5, duration)
                states[index].sourceDuration = duration
                states[index].duration = clipDuration
                states[index].start = max(duration - clipDuration, 0)
                // 每段独立的取帧任务：四段并行解码也互不干扰（各自有独立的 generator）
                scheduleThumbs(index)
                refreshStartImage(index)
            }
        }
    }

    private func move(_ index: Int, by offset: Int) {
        guard let position = order.firstIndex(of: index) else { return }
        let target = position + offset
        guard order.indices.contains(target) else { return }
        order.swapAt(position, target)
    }

    private func generate() {
        let sources = order.map { index in
            StitchClipSource(url: session.clips[index].url,
                             start: states[index].start,
                             duration: states[index].duration)
        }
        // 封面 = 各段起点画面的分屏合成，不再需要指定封面段
        app.makeStitchedLivePhoto(clips: sources, coverClipIndex: 0)
    }

    /// 整条素材的胶片条：均匀覆盖全片，只取一次，拖动零开销
    @MainActor private func scheduleThumbs(_ index: Int) {
        thumbsTasks[index]?.cancel()
        let duration = states[index].sourceDuration
        let extractor = session.clips[index].extractor
        thumbsTasks[index] = Task {
            let frames = await extractor.filmstrip(from: 0, duration: duration, count: 12)
            guard !Task.isCancelled, index < states.count else { return }
            states[index].thumbs = frames.map { UIImage(cgImage: $0) }
        }
    }

    /// 某段「起点那一帧」的预览图：封面分屏预览 + 成品静帧都靠它
    @MainActor private func refreshStartImage(_ index: Int) {
        startImageTasks[index]?.cancel()
        guard index < states.count, states[index].sourceDuration > 0 else { return }
        let time = states[index].start
        let extractor = session.clips[index].extractor
        startImageTasks[index] = Task {
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            if let image = try? await extractor.previewFrame(at: time) {
                guard !Task.isCancelled else { return }
                if index < startImages.count {
                    startImages[index] = UIImage(cgImage: image)
                }
            }
        }
    }

    private func timeText(_ seconds: Double) -> String {
        let clamped = max(seconds, 0)
        let minutes = Int(clamped) / 60
        let rest = clamped - Double(minutes * 60)
        return String(format: "%d:%05.2f", minutes, rest)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
