//
//  VideoToLiveView.swift
//  FujiLive
//
//  视频转 Live 图：从系统相册选一段（或多段）视频，截 2–3 秒做成 Live 图存进相册。
//
//  这是这个 App 最初的核心能力之一，之前藏在「相机胶卷」的空状态里，很难找到。
//  现在独立成图库里的一个分段，跟相机无关，随时可用。
//
//  两种模式：
//   · 自动：按设置里的视频预设（截取位置/时长/封面帧）直接出图
//   · 手动：进剪辑器自己挑片段和封面
//

import SwiftUI
import PhotosUI

struct VideoToLiveView: View {

    @EnvironmentObject private var app: AppState

    @State private var autoMode = true
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var showPicker = false
    @State private var working = false
    @State private var failures: [String] = []
    @State private var showFailures = false
    @State private var doneCount = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                hero

                modeSection
                if autoMode { presetSection }
                pickButton

                if doneCount > 0 {
                    resultCard
                }

                hintCard
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .photosPicker(isPresented: $showPicker,
                      selection: $pickerItems,
                      maxSelectionCount: 10,
                      matching: .videos)
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            start(items)
        }
        .alert(String(localized: "有 \(failures.count) 段没成功"), isPresented: $showFailures) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(failures.prefix(3).joined(separator: "\n"))
        }
    }

    // MARK: - 头部

    private var hero: some View {
        VStack(spacing: 12) {
            Image(systemName: "livephoto.play")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(Color.fuji)
            Text("视频转 Live 图")
                .font(.title3.weight(.semibold))
            Text("从相册选视频，截 2–3 秒做成 Live 图。长按相册里的照片就能播放那段动态。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: - 模式

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("出图方式").font(.footnote).foregroundStyle(.secondary)

            HStack(spacing: 10) {
                modeCard(title: "自动",
                         subtitle: "按设置里的预设截取",
                         selected: autoMode) { autoMode = true }
                modeCard(title: "手动挑选",
                         subtitle: "进剪辑器选片段封面",
                         selected: !autoMode) { autoMode = false }
            }
        }
    }

    private func modeCard(title: String, subtitle: String,
                          selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(selected ? .white.opacity(0.85) : .secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? Color.fuji : Color(.tertiarySystemFill))
            )
            .foregroundStyle(selected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 预设（自动模式）

    private var presetSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("自动出图参数").font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Text(app.videoPreset.summary)
                    .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }

            // 截取位置
            Picker("截取位置", selection: $app.videoPreset.segmentAnchor) {
                ForEach(VideoSegmentAnchor.allCases) { anchor in
                    Text(anchor.title).tag(anchor)
                }
            }
            .pickerStyle(.segmented)

            // 时长
            HStack(spacing: 10) {
                Text("片段时长").font(.subheadline)
                Slider(value: $app.videoPreset.duration, in: 2.0...3.0, step: 0.1)
                Text(String(format: "%.1fs", app.videoPreset.clampedDuration))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 40, alignment: .trailing)
            }

            // 封面帧
            HStack {
                Text("封面帧").font(.subheadline)
                Spacer()
                Picker("封面帧", selection: $app.videoPreset.coverAnchor) {
                    ForEach(VideoCoverAnchor.allCases) { anchor in
                        Text(anchor.title).tag(anchor)
                    }
                }
                .pickerStyle(.menu)
            }

            if app.videoPreset.coverAnchor == .beforeEnd {
                HStack(spacing: 10) {
                    Text("结束前").font(.subheadline)
                    Slider(value: $app.videoPreset.beforeEndSeconds, in: 0.1...1.5, step: 0.1)
                    Text(String(format: "%.1fs", app.videoPreset.beforeEndSeconds))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 选择

    private var pickButton: some View {
        Button {
            showPicker = true
        } label: {
            HStack {
                Spacer()
                if working {
                    ProgressView().tint(.white).padding(.trailing, 6)
                    Text("处理中…")
                } else {
                    Image(systemName: "photo.on.rectangle.angled").font(.footnote)
                    Text("从相册选视频").fontWeight(.semibold)
                }
                Spacer()
            }
            .padding(.vertical, 14)
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.fuji))
            .foregroundStyle(.white)
        }
        .disabled(working)
        .opacity(working ? 0.6 : 1)
    }

    // MARK: - 结果 / 提示

    private var resultCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text(String(localized: "本次已生成 \(doneCount) 张 Live 图，去相册里长按查看。"))
                .font(.subheadline)
            Spacer()
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var hintCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Live 图时长固定 2–3 秒", systemImage: "info.circle")
                .font(.caption.weight(.semibold))
            Text("超过 3 秒 iOS 不会当 Live 图。自动模式用的是「设置 → 视频 → Live 图」里的预设；手动模式可以在剪辑器里挑封面帧和片段。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 逻辑

    private func start(_ items: [PhotosPickerItem]) {
        working = true
        failures = []
        Task {
            if autoMode {
                let fails = await app.importVideosToLive(items)
                await MainActor.run {
                    failures = fails
                    doneCount += max(0, items.count - fails.count)
                    working = false
                    pickerItems = []
                    if !fails.isEmpty { showFailures = true }
                }
            } else {
                // 手动：强制进剪辑器（不看「自动出图」开关）
                await MainActor.run {
                    if let first = items.first {
                        app.importVideoForManualEdit(first)
                    }
                    working = false
                    pickerItems = []
                }
            }
        }
    }
}