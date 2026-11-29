//
//  VideoLiveEditorView.swift
//  FujiLive
//
//  视频 → Live 图的剪辑界面。
//
//  两件事要同时看得见：
//    · 封面帧（决定相册里那张缩略图）
//    · 动态片段（决定长按时播放哪 2–3 秒）
//
//  所以上面给一个大预览，中间给一条时间轴把两者画在同一把尺子上，
//  下面才是精确的滑块。最后一行胶片条用来判断「这段动态值不值得要」。
//

import SwiftUI
import UIKit
import AVFoundation

// MARK: - 片段播放器
//
//  实时预览选中的片段：循环播放 [segmentStart, segmentEnd]，
//  拖滑块改起点/时长时循环范围跟着变。暂停时隐藏播放层，
//  下面那张静态封面帧照旧 —— 两条预览互不干扰。

@MainActor
final class SegmentPlayerController: ObservableObject {

    let player = AVPlayer()
    private var timeObserver: Any?
    @Published var isPlaying = false
    /// 播放位置回调（主队列），剪辑界面用它驱动时间线播放头
    var onTimeUpdate: ((Double) -> Void)?

    private var loopStart: Double = 0
    private var loopEnd: Double = .infinity

    init() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let self else { return }
            let t = time.seconds
            self.onTimeUpdate?(t)
            guard self.isPlaying else { return }
            // 越过片段结尾（或意外跳到片段外很远）就绕回起点，形成无缝循环
            if t >= self.loopEnd - 0.05 || t < self.loopStart - 0.5 {
                self.player.seek(to: CMTime(seconds: self.loopStart, preferredTimescale: 600),
                                 toleranceBefore: CMTime(value: 1, timescale: 30),
                                 toleranceAfter: CMTime(value: 1, timescale: 30))
            }
        }
    }

    func attach(url: URL) {
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
    }

    func playSegment(start: Double, end: Double) {
        loopStart = start
        loopEnd = max(end, start + 0.3)
        player.seek(to: CMTime(seconds: start, preferredTimescale: 600),
                    toleranceBefore: CMTime(value: 1, timescale: 30),
                    toleranceAfter: CMTime(value: 1, timescale: 30))
        player.play()
        isPlaying = true
    }

    /// 起点或时长变了：正在播就把循环范围更新并跳回新起点
    func updateLoop(start: Double, end: Double) {
        loopStart = start
        loopEnd = max(end, start + 0.3)
        if isPlaying {
            player.seek(to: CMTime(seconds: start, preferredTimescale: 600),
                        toleranceBefore: CMTime(value: 1, timescale: 30),
                        toleranceAfter: CMTime(value: 1, timescale: 30))
        }
    }

    func stop() {
        player.pause()
        isPlaying = false
    }

    func teardown() {
        stop()
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        player.replaceCurrentItem(with: nil)
    }
}

/// AVPlayerLayer 的 SwiftUI 壳
private struct PlayerLayerView: UIViewRepresentable {

    let player: AVPlayer

    final class HostView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ uiView: HostView, context: Context) {}
}

struct VideoLiveEditorView: View {

    let session: VideoEditSession

    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var coverTime: Double = 0
    @State private var segmentStart: Double = 0
    @State private var segmentDuration: Double = VideoEditOptions.minDuration

    @State private var coverImage: UIImage?
    /// 整条素材的胶片条（均匀覆盖全片，给裁剪时间线用）
    @State private var fullStrip: [UIImage] = []
    @State private var isScrubbingCover = false

    /// 实时预览播放器（首次点播放时才创建）
    @State private var playerController: SegmentPlayerController?
    @State private var isPlayingVideo = false
    /// 播放头位置（秒），由播放器回调驱动
    @State private var playheadTime: Double = 0

    @State private var coverTask: Task<Void, Never>?
    @State private var stripTask: Task<Void, Never>?

    private var total: Double { max(session.extractor.duration, 0.1) }
    private var maxSegmentDuration: Double { min(VideoEditOptions.maxDuration, total) }
    private var maxStart: Double { max(total - segmentDuration, 0) }

    /// 封面帧与片段起点差得远时，长按播放会「跳」一下，提示用户
    private var coverMismatch: Bool { abs(coverTime - segmentStart) > 0.08 }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    previewCard
                    trimCard
                    quickCard
                    hintCard
                }
                .padding(16)
            }
            .background(Color.pageBackground)
            .navigationTitle("视频转 Live 图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        coverTask?.cancel()
                        stripTask?.cancel()
                        playerController?.teardown()
                        app.closeVideoEditor()
                    }
                    .disabled(app.isBusy)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        playerController?.teardown()
                        playerController = nil
                        isPlayingVideo = false
                        generate()
                    } label: {
                        if app.isBusy {
                            ProgressView()
                        } else {
                            Text("生成").bold()
                        }
                    }
                    .disabled(app.isBusy || total < VideoEditOptions.minDuration)
                }
            }
            .interactiveDismissDisabled(app.isBusy)
        }
        .onAppear(perform: bootstrap)
        .onDisappear {
            coverTask?.cancel()
            stripTask?.cancel()
            playerController?.teardown()
            playerController = nil
        }
        .onChange(of: coverTime) { _, _ in
            if isScrubbingCover { scheduleCoverRefresh() }
        }
        .onChange(of: segmentStart) { _, _ in
            // 播放中改了起点：循环范围立即跟着挪，避免绕回旧起点
            if isPlayingVideo {
                playerController?.updateLoop(start: segmentStart, end: segmentStart + segmentDuration)
            }
        }
        .onChange(of: segmentDuration) { _, _ in
            if isPlayingVideo {
                playerController?.updateLoop(start: segmentStart, end: segmentStart + segmentDuration)
            }
        }
        .onChange(of: app.isBusy) { _, busy in
            // 生成开始就停播，避免导出和预览抢解码器
            if busy && isPlayingVideo {
                playerController?.stop()
                isPlayingVideo = false
            }
        }
    }

    // MARK: - 大预览

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Color.black

                if let image = coverImage {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                } else {
                    ProgressView().tint(.white)
                }

                // 播放中的实时画面盖在静态帧上；暂停立即回到封面帧
                if isPlayingVideo, let controller = playerController {
                    PlayerLayerView(player: controller.player)
                        .transition(.opacity)
                }

                // 图库交互：点画面播放/暂停。播放中图标淡化，不挡画面
                Image(systemName: isPlayingVideo ? "pause.circle" : "play.circle.fill")
                    .font(.system(size: 46, weight: .medium))
                    .foregroundStyle(.white, .black.opacity(0.35))
                    .shadow(radius: 3)
                    .opacity(isPlayingVideo ? 0.55 : 1)
            }
            .frame(height: 260)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { togglePlayback() }

            HStack(spacing: 6) {
                Label(isPlayingVideo ? "循环播放选段" : "封面帧",
                      systemImage: isPlayingVideo ? "loop" : "photo")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(timeText(isPlayingVideo ? segmentStart : coverTime))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.fuji)
                Spacer()
                Text(String(localized: "源片 \(timeText(total)) · 点画面播放"))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.top, 8)
        }
    }

    // MARK: - 播放控制

    private func togglePlayback() {
        if isPlayingVideo {
            playerController?.stop()
            isPlayingVideo = false
            return
        }

        let controller: SegmentPlayerController
        if let existing = playerController {
            controller = existing
        } else {
            let created = SegmentPlayerController()
            created.attach(url: session.url)
            created.onTimeUpdate = { value in
                playheadTime = value
            }
            playerController = created
            controller = created
        }
        controller.playSegment(start: segmentStart, end: segmentStart + segmentDuration)
        isPlayingVideo = true
    }

    // MARK: - 裁剪时间线（图库交互：拖两端手柄裁剪，拖白线选封面，播放头实时同步）

    private var trimCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if fullStrip.isEmpty {
                HStack {
                    ProgressView()
                    Text("正在取帧…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 64)
            } else {
                TrimTimeline(total: total,
                             thumbs: fullStrip,
                             segmentStart: $segmentStart,
                             segmentDuration: $segmentDuration,
                             minDuration: VideoEditOptions.minDuration,
                             maxDuration: maxSegmentDuration,
                             coverTime: $coverTime,
                             playheadTime: isPlayingVideo ? playheadTime : nil,
                             onCoverChanged: { editing in
                                 isScrubbingCover = editing
                                 if !editing { scheduleCoverRefresh(immediate: true) }
                             })
                    .frame(height: 64)
            }

            HStack {
                Text(timeText(segmentStart))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text("片段 \(String(format: "%.1f", segmentDuration)) 秒")
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(Color.fuji)
                Spacer()
                Text(timeText(segmentStart + segmentDuration))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if coverMismatch {
                Button {
                    coverTime = segmentStart
                    scheduleCoverRefresh(immediate: true)
                } label: {
                    Label("把封面对齐到片段起点", systemImage: "arrow.left.and.right.text.vertical")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .tint(Color.fuji)
            }
        }
        .padding(14)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 快速定位
    //
    //  拖滑块适合微调，但「我要最后 2.5 秒、封面用结尾那一帧」这种需求
    //  拖三次很难对准。这里把常用档位做成胶囊按钮，一下到位，再用滑块微调。

    private var quickCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("快速定位")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Button {
                    applyPreset()
                } label: {
                    Label("按预设", systemImage: "wand.and.stars")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(Color.fuji)
                .disabled(app.isBusy)
            }

            chipRow(title: "截取") {
                ForEach(VideoSegmentAnchor.allCases) { anchor in
                    chip(anchor.title, active: isSegmentAnchor(anchor)) {
                        moveSegment(to: anchor)
                    }
                }
            }

            chipRow(title: "封面") {
                ForEach(VideoCoverAnchor.allCases) { anchor in
                    chip(coverTitle(anchor), active: isCoverAnchor(anchor)) {
                        moveCover(to: anchor)
                    }
                }
            }

            Text(String(localized: "当前预设：\(app.videoPreset.summary)"))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func chipRow<Content: View>(title: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 32, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
    }

    private func chip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(active ? .semibold : .regular))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(active ? Color.fuji : Color(.tertiarySystemFill), in: Capsule())
                .foregroundStyle(active ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
        .disabled(app.isBusy)
    }

    // MARK: - 提示

    private var hintCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(app.busyText ?? "长按相册里的这张图会播放下面这段 \(String(format: "%.1f", segmentDuration)) 秒。")
                .font(.caption)
                .foregroundStyle(app.busyText == nil ? Color.secondary : Color.fuji)
                .fixedSize(horizontal: false, vertical: true)

            Text("点画面或播放键循环播放选中的片段；拖时间线两端的白色手柄裁剪片段，拖白线选封面帧。iOS 规定 Live 图的动态部分最长 3 秒，超出就不会被识别为 Live 图，所以这里锁在 2–3 秒。封面帧决定相册里显示哪张静图——封面取结尾帧时，相册里就是「定格收尾画面 + 回放前 2.5 秒」。想拍完不调参数直接出图，去设置里打开「视频自动出图」。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 12)
    }

    // MARK: - 行为

    private func bootstrap() {
        // 打开就落在预设上：绝大多数情况下用户想要的正是「最后 2.5 秒 + 结尾帧」，
        // 直接给出来比每次都从 0 秒开始更省事。
        applyPreset(refreshCover: true)
        fetchFullStrip()
    }

    private func generate() {
        let options = VideoEditOptions(coverTime: coverTime,
                                       segmentStart: segmentStart,
                                       segmentDuration: segmentDuration)
        app.makeLivePhotoFromVideo(options: options)
    }

    // MARK: - 预设与快速档位

    private func applyPreset(refreshCover: Bool = true) {
        let preset = app.videoPreset.options(forTotal: total)
        segmentDuration = min(max(preset.segmentDuration, 0.1), total)
        segmentStart = min(max(preset.segmentStart, 0), max(total - segmentDuration, 0))
        coverTime = min(max(preset.coverTime, 0), max(total - VideoAutoPreset.tailEpsilon, 0))
        if refreshCover { scheduleCoverRefresh(immediate: true) }
    }

    /// 整条素材的胶片条：均匀覆盖全片，时间线只取一次，拖动零开销
    private func fetchFullStrip() {
        stripTask?.cancel()
        let duration = total
        stripTask = Task {
            let frames = await session.extractor.filmstrip(from: 0, duration: duration, count: 14)
            guard !Task.isCancelled else { return }
            fullStrip = frames.map { UIImage(cgImage: $0) }
        }
    }

    private func expectedSegmentStart(for anchor: VideoSegmentAnchor) -> Double {
        switch anchor {
        case .head:   return 0
        case .middle: return max((total - segmentDuration) / 2, 0)
        case .tail:   return max(total - segmentDuration, 0)
        }
    }

    private func expectedCoverTime(for anchor: VideoCoverAnchor) -> Double {
        switch anchor {
        case .start:  return segmentStart
        case .middle: return segmentStart + segmentDuration / 2
        case .end:    return min(segmentStart + segmentDuration, max(total - VideoAutoPreset.tailEpsilon, 0))
        case .beforeEnd:
            let offset = min(max(app.videoPreset.beforeEndSeconds, 0), segmentDuration)
            return max(segmentStart + segmentDuration - offset, 0)
        }
    }

    private func isSegmentAnchor(_ anchor: VideoSegmentAnchor) -> Bool {
        abs(segmentStart - expectedSegmentStart(for: anchor)) < 0.05
    }

    private func isCoverAnchor(_ anchor: VideoCoverAnchor) -> Bool {
        abs(coverTime - expectedCoverTime(for: anchor)) < 0.05
    }

    private func coverTitle(_ anchor: VideoCoverAnchor) -> String {
        guard anchor == .beforeEnd else { return anchor.title }
        let seconds = String(format: "%.1f", app.videoPreset.beforeEndSeconds)
        return String(localized: "结束前\(seconds)s")
    }

    private func moveSegment(to anchor: VideoSegmentAnchor) {
        segmentStart = expectedSegmentStart(for: anchor)
    }

    private func moveCover(to anchor: VideoCoverAnchor) {
        coverTime = expectedCoverTime(for: anchor)
        scheduleCoverRefresh(immediate: true)
    }

    private func scheduleCoverRefresh(immediate: Bool = false) {
        coverTask?.cancel()
        let time = coverTime
        coverTask = Task {
            if !immediate {
                try? await Task.sleep(nanoseconds: 60_000_000)   // 拖动时别刷太凶
            }
            guard !Task.isCancelled else { return }
            if let image = try? await session.extractor.previewFrame(at: time) {
                guard !Task.isCancelled else { return }
                coverImage = UIImage(cgImage: image)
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
