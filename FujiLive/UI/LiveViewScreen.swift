//
//  LiveViewScreen.swift
//  FujiLive
//
//  全屏实时取景页。
//
//  为什么单独做一页：取景是要"看画面"的事，把它塞进设置列表里的一张小卡片，
//  上面有标题行、下面有状态行、外层还有卡片内边距和 ScrollView —— 画面能拿到的
//  空间被层层挤压，怎么调都容易显示不全。
//  这里改成 DJI Mimo 那种布局：黑底整屏，画面按帧的真实比例算出来放在正中，
//  控件贴在屏幕边缘浮着，底部一个快门。
//
//  尺寸这件事（这一版重点）：
//  相机给的取景帧是 640×480px，比例 4:3（日志：首帧 640×480px · EXIF 1 · 比例 1.33）。
//  所以"显示多大"不是一个拍脑袋的数字，而是：
//      按 4:3 把整幅图装进可用屏幕 —— 谁先顶到边就按谁缩小。
//  竖屏 iPhone 上宽度先顶满 → 393×295pt，上下留黑边。想让画面更大就横过来用，
//  但当前 app 是竖屏锁定，横屏要另外放开方向（见 Info 配置）。
//

import SwiftUI
import UIKit

struct LiveViewScreen: View {

    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    /// 刚拍的成片：点开看大图，按住看处理前
    @State private var showingShot = false
    @State private var comparing = false
    /// 纯净原片拍到 RAW 时，把 .RAF 原件分享出去
    @State private var sharingRAW = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // 画面层：整屏可用，内部按帧比例算出一块"刚刚好装得下"的区域。
            LiveCanvas(store: app.livePreview)

            if !app.livePreviewHasFrame {
                LiveEmptyState(
                    message: app.liveViewMessage,
                    isLiveViewOn: app.isLiveViewOn,
                    isBusy: app.isBusy,
                    onStart: { app.startLiveView() }
                )
            }
        }
        // 控件用 overlay 贴在屏幕边上，而不是塞进同一个 VStack：
        // 万一画面层算大了，VStack 会跟着变宽变高，把关闭按钮顶到屏幕外
        // （上一版就是这样，进了全屏页退不出来）。overlay 的尺寸永远等于父层。
        .overlay(alignment: .top) { topBar }
        .overlay(alignment: .bottom) { bottomBar }
        .statusBarHidden(true)
        .preferredColorScheme(.dark)
        .onAppear {
            // 盯着取景看的时候屏幕不该自己黑掉
            UIApplication.shared.isIdleTimerDisabled = true
            DebugLog.shared.add("全屏取景：打开")
            if !app.isLiveViewOn { app.startLiveView() }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            DebugLog.shared.add("全屏取景：关闭")
        }
        .sheet(isPresented: $showingShot, onDismiss: { comparing = false }) {
            shotViewer
                .presentationDetents([.large])
        }
    }

    // MARK: - 顶栏

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.5), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭全屏取景")

            VStack(alignment: .leading, spacing: 1) {
                Text(app.cameraInfo.isEmpty ? "USB 联机" : app.cameraInfo)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(statusLine)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            LiveFrameChip(store: app.livePreview)
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    private var statusLine: String {
        var parts: [String] = [app.isLiveViewOn ? "取景中" : "取景未开启"]
        parts.append(String(localized: "尺寸 \(app.liveViewSize.title)"))
        if app.isRecording { parts.append("录制中") }
        return parts.joined(separator: " · ")
    }

    // MARK: - 底栏

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if let busy = app.busyText, !busy.isEmpty {
                Text(busy)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.5), in: Capsule())
            }

            HStack(alignment: .center) {
                // 左：刚拍的成片。点开看大图，按住看处理前 ——
                // 拍摄现场就知道直出效果对不对，不用退回上一页。
                HStack {
                    if let shot = app.lastShot {
                        ZStack(alignment: .bottomLeading) {
                            Image(uiImage: comparing ? (shot.before ?? shot.thumbnail) : shot.thumbnail)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 54, height: 54)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(.white.opacity(0.5), lineWidth: 1)
                                )
                            if shot.before != nil {
                                Text(comparing ? "原图" : "成片")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(.black.opacity(0.6), in: Capsule())
                                    .padding(3)
                            }
                        }
                        .onTapGesture { showingShot = true }
                        .onLongPressGesture(minimumDuration: 0.15, maximumDistance: 30) {
                            // 松手回落到成片；持续按住由 pressing 控制
                        } onPressingChanged: { pressing in
                            if shot.before != nil { comparing = pressing }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 84)

                Spacer(minLength: 0)

                shutterButton

                Spacer(minLength: 0)

                HStack {
                    Spacer(minLength: 0)
                    LiveRotationControls(store: app.livePreview)
                }
                .frame(width: 84)
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 8)
    }

    private var shutterButton: some View {
        Button {
            app.shoot()
        } label: {
            ZStack {
                Circle()
                    .strokeBorder(.white.opacity(0.85), lineWidth: 3)
                    .frame(width: 76, height: 76)
                Circle()
                    .fill(app.isBusy ? Color.white.opacity(0.4) : Color.white)
                    .frame(width: 62, height: 62)
                if app.isBusy {
                    ProgressView().tint(.black)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(!app.isConnected || app.isBusy)
        .opacity(app.isConnected ? 1 : 0.4)
        .accessibilityLabel("快门")
    }

    // MARK: - 成片查看

    /// 不切页面就能验直出效果：大图看细节，长按对比处理前。
    /// 这里只做「看」，不做任何编辑 —— 拍摄现场要的是确认，不是又一套参数。
    @ViewBuilder private var shotViewer: some View {
        if let shot = app.lastShot {
            ZStack {
                Color.black.ignoresSafeArea()
                Image(uiImage: comparing ? (shot.before ?? shot.thumbnail) : shot.thumbnail)
                    .resizable()
                    .scaledToFit()
                    .onLongPressGesture(minimumDuration: 0.15, maximumDistance: 30) {
                    } onPressingChanged: { pressing in
                        if shot.before != nil { comparing = pressing }
                    }
            }
            .overlay(alignment: .top) {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(shot.name)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("\(shot.sizeText) · \(shot.note)")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    Spacer(minLength: 8)
                    if shot.rawFileURL != nil {
                        Button {
                            sharingRAW = true
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 32)
                                .background(.black.opacity(0.55), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("导出 RAF 原件")
                    }
                    Button {
                        showingShot = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(.black.opacity(0.55), in: Circle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
            }
            .sheet(isPresented: $sharingRAW) {
                if let url = shot.rawFileURL {
                    FileShareSheet(url: url)
                }
            }
            .overlay(alignment: .bottom) {
                if shot.before != nil {
                    Text(comparing ? "处理前" : "长按画面看处理前")
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(.bottom, 20)
                }
            }
        }
    }
}

// MARK: - 画面

/// 只订阅帧的小层：全屏里除了它，别的控件都不该因为来了一帧而重算。
///
/// 尺寸是算出来的，不是靠 contentMode 兜的：
/// 先拿到帧的显示比例（store.aspectRatio，已含旋转），再按"宽度先顶满、
/// 高度超了就按高度缩"求出显示尺寸，最后 `.frame(width:height:)` 定死。
/// 这样即使 UIImageView 哪天又把 640×480 的点尺寸报上来，也只会被塞进这块区域。
private struct LiveCanvas: View {

    @ObservedObject var store: LivePreviewStore

    var body: some View {
        GeometryReader { geo in
            let display = Self.fittedSize(for: store.aspectRatio ?? Self.defaultAspect, in: geo.size)

            ZStack {
                Color.black
                LivePreviewView(store: store)
                    .frame(width: display.width, height: display.height)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .onChange(of: display) { _, size in
                Self.logLayout(store: store, display: size, screen: geo.size)
            }
        }
        .ignoresSafeArea()
    }

    /// X-M5 的取景流是 4:3（640×480）。没有帧的时候先按它占位。
    private static let defaultAspect: CGFloat = 4.0 / 3.0

    /// 把 aspect 比例的矩形装进 box：宽度先顶满，装不下就改成高度顶满。
    static func fittedSize(for aspect: CGFloat, in box: CGSize) -> CGSize {
        guard aspect > 0.05, box.width > 1, box.height > 1 else { return box }
        let widthLimited = CGSize(width: box.width, height: (box.width / aspect).rounded())
        if widthLimited.height <= box.height { return widthLimited }
        return CGSize(width: (box.height * aspect).rounded(), height: box.height)
    }

    private static func logLayout(store: LivePreviewStore, display: CGSize, screen: CGSize) {
        let pixels = store.pixelSize.map { "\(Int($0.width))×\(Int($0.height))px" } ?? "未知"
        DebugLog.shared.add(String(
            format: "全屏取景：帧 %@（比例 %.2f）· 屏 %.0f×%.0fpt → 显示 %.0f×%.0fpt",
            pixels, store.aspectRatio ?? defaultAspect,
            screen.width, screen.height, display.width, display.height
        ))
    }
}

// MARK: - 帧信息

private struct LiveFrameChip: View {

    @ObservedObject var store: LivePreviewStore

    var body: some View {
        HStack(spacing: 6) {
            if let pixels = store.pixelSize {
                Text("\(Int(pixels.width))×\(Int(pixels.height))")
            }
            Text("\(store.fps)fps")
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.black.opacity(0.5), in: Capsule())
    }
}

// MARK: - 旋转

/// 旋转按钮。
///
/// 相机不上报机身姿态（X-M5：0xD109 不支持、0xD22F 已证实是噪声），
/// 所以竖拍只能人点一下。这里给它一个正经位置：右下角圆钮 + 当前角度，
/// 转过错位时左边会多出「复位」——不用记手势。
private struct LiveRotationControls: View {

    @ObservedObject var store: LivePreviewStore

    var body: some View {
        if store.cameraReportsOrientation {
            // 相机自己在帧里带了方向，完全不需要手动干预
            EmptyView()
        } else {
            HStack(spacing: 8) {
                if store.manualTurns != 0 {
                    Button {
                        store.resetRotation()
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 13, weight: .semibold))
                            Text("复位")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(width: 46, height: 46)
                        .background(.black.opacity(0.5), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("旋转复位")
                }

                Button {
                    store.rotateQuarter()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "rotate.right")
                            .font(.system(size: 15, weight: .semibold))
                        Text(store.manualTurns == 0 ? "旋转" : "\(store.manualTurns * 90)°")
                            .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    }
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(.black.opacity(0.5), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    store.manualTurns == 0
                        ? "旋转画面 90 度"
                        : String(localized: "再转 90 度，当前 \(store.manualTurns * 90) 度")
                )
            }
        }
    }
}

// MARK: - 空态

private struct LiveEmptyState: View {

    let message: String?
    let isLiveViewOn: Bool
    let isBusy: Bool
    let onStart: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            if let message {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 26, weight: .light))
                Text(message)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button("重试取景", action: onStart)
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .disabled(isBusy)
            } else if isLiveViewOn || isBusy {
                // 按快门时取景会被主动停掉，这期间别弹「取景未开启」吓人
                ProgressView().tint(.white)
                Text(isBusy ? "正在拍摄…" : "正在接收画面…")
                    .font(.caption)
            } else {
                Image(systemName: "camera.metering.unknown")
                    .font(.system(size: 28, weight: .light))
                Text("取景未开启")
                    .font(.caption)
                Button("开启取景", action: onStart)
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .disabled(isBusy)
            }
        }
        .foregroundStyle(.white.opacity(0.82))
        .padding(24)
    }
}
