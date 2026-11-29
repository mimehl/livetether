//
//  RawConvertView.swift
//  FujiLive
//
//  相机真预览 · 胶片模拟切换。
//  打开一张 RAF → 上传到相机 → 切模拟出缩略图预览（640×480，~0.4s）
//  → 确认后点保存 → 相机出全尺寸写相册。
//

import SwiftUI

struct RawConvertView: View {

    let file: RAFFile
    let onDismiss: () -> Void

    @EnvironmentObject private var app: AppState

    @State private var sim: RawSimID = .provia
    @State private var preview: UIImage?

    private enum Phase: Equatable { case connecting, uploading, previewing, saving, error(String) }
    @State private var phase: Phase = .connecting
    @State private var previewTask: Task<Void, Never>?
    @State private var asShotSim: RawSimID?
    @State private var renderGeneration = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                previewArea
                simChips
                saveBar
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("关闭") { dismiss() } }
                if let battery = app.cameraBattery {
                    ToolbarItem(placement: .topBarTrailing) {
                        HStack(spacing: 3) {
                            Image(systemName: battery > 20 ? "battery.75" : "battery.25")
                            Text("\(battery)%")
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(battery > 20 ? Color.secondary : Color.orange)
                    }
                }
                if let shot = asShotSim {
                    ToolbarItem(placement: .principal) {
                        VStack(spacing: 1) {
                            Text(file.name).font(.footnote.weight(.semibold)).lineLimit(1)
                            Text(String(localized: "拍摄时：\(shot.title)")).font(.system(size: 9)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled()
            .task { await boot() }
            .onDisappear {
                // 兜底：任何退出路径都保证收掉相机会话
                previewTask?.cancel()
                Task { await app.endRawConversionSession() }
            }
        }
    }

    // MARK: - 预览

    @ViewBuilder
    private var previewArea: some View {
        switch phase {
        case .connecting:
            center("连接相机…", icon: "cable.connector", progress: true)
        case .uploading:
            center("上传 RAW 到相机…", icon: "arrow.up.doc", progress: true)
        case .error(let msg):
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle").font(.title).foregroundStyle(.orange)
                Text(msg).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal)
                Button("重试") { Task { await boot() } }.buttonStyle(.bordered)
            }
            .frame(maxHeight: .infinity)
        default:
            if let img = preview {
                Image(uiImage: img)
                    .resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(12)
                    .overlay(alignment: .bottomTrailing) {
                        Text("相机预览")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(18)
                    }
            } else {
                center("渲染预览…", icon: "camera.fill", progress: phase == .saving)
            }
        }
    }

    private func center(_ text: String, icon: String, progress: Bool = false) -> some View {
        VStack(spacing: 12) {
            if progress { ProgressView() } else { Image(systemName: icon).font(.system(size: 32, weight: .light)).foregroundStyle(.tertiary) }
            Text(text).font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 模拟芯片

    private var simChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(RawSimID.cameraSupported) { s in
                    Button {
                        guard sim != s, phase == .previewing else { return }
                        sim = s
                        previewTask?.cancel()
                        previewTask = Task {
                            try? await Task.sleep(nanoseconds: 120_000_000)
                            guard !Task.isCancelled else { return }
                            await requestPreview(sim: s)
                        }
                    } label: {
                        VStack(spacing: 4) {
                            Text(s.title)
                                .font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.6)
                            Text(s.hint).font(.system(size: 8)).lineLimit(1)
                        }
                        .frame(width: 88)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(sim == s ? Color.fuji : Color(.tertiarySystemFill)))
                        .foregroundStyle(sim == s ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
        .opacity(phase == .previewing ? 1 : 0.3)
        .disabled(phase != .previewing)
    }

    // MARK: - 保存

    private var saveBar: some View {
        Button {
            guard phase == .previewing else { return }
            phase = .saving
            Task {
                do {
                    try await app.renderConversionFull(sim: sim)
                    phase = .previewing
                    app.toastText = String(localized: "\(sim.title) 已存到相册")
                } catch {
                    phase = .error(error.localizedDescription)
                }
            }
        } label: {
            HStack {
                Spacer()
                Image(systemName: "square.and.arrow.down").font(.footnote)
                Text("存到相册").fontWeight(.semibold)
                Spacer()
            }
            .padding(.vertical, 13)
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.fuji))
            .foregroundStyle(.white)
        }
        .disabled(phase != .previewing)
        .opacity(phase == .previewing ? 1 : 0.4)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    // MARK: - 逻辑

    private func boot() async {
        phase = .connecting

        // 1) 先确保相机连着（机型检测依赖连接后的相机型号）
        if !app.usbLinkState.isReady {
            app.connectForRawConversion()
            for _ in 0..<350 {
                if app.usbLinkState.isReady { break }
                if case .failed = app.usbLinkState {
                    phase = .error("相机没连上。请确认 USB 模式是 RAW CONV，数据线已插好。")
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard app.usbLinkState.isReady else {
                phase = .error("连接超时。请拔插数据线后再试。")
                return
            }
        }

        // 2) 机型检测：别机身的 RAW，相机不接受转换（0x2002），别浪费 55MB 上传
        if let camModel = app.currentCameraModel,
           let rafModel = RAWPreview.cameraModel(from: file.url),
           !rafModel.isEmpty, !rafModel.contains(camModel) {
            phase = .error(String(localized: "这张 RAW 是 \(rafModel) 拍的，不是 \(camModel) 拍的。\n相机只能转换自己拍的 RAW。"))
            return
        }

        // 3) 读 + 上传，拿回「拍摄时的模拟」作为默认选中项
        guard let data = try? Data(contentsOf: file.url, options: .mappedIfSafe) else {
            phase = .error("读取 RAW 文件失败。")
            return
        }
        phase = .uploading
        do {
            if let shot = try await app.beginRawConversionSession(rafData: data) {
                asShotSim = shot
                sim = shot
            }
            phase = .previewing
            await requestPreview(sim: sim)
        } catch {
            phase = .error(error.localizedDescription)
        }
    }

    @MainActor
    private func requestPreview(sim target: RawSimID) async {
        guard phase == .previewing else { return }
        renderGeneration += 1
        let generation = renderGeneration
        guard let jpeg = try? await app.renderConversionPreview(sim: target) else { return }
        // 期间又切了别的模拟 → 丢弃这次结果，避免「选中 VELVIA 但显示 ACROS」
        guard generation == renderGeneration, target == sim else { return }
        preview = UIImage(data: jpeg)
    }

    private func dismiss() {
        previewTask?.cancel()
        Task { await app.endRawConversionSession() }
        onDismiss()
    }
}