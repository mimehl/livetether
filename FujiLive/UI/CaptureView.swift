//
//  CaptureView.swift
//  FujiLive
//
//  USB-C 和 Wi-Fi 两条通道在这里切换。
//  USB 的主路径是「机身按快门 → app 自动回传出图」，
//  所以这张页面在 USB 模式下会把「自动出图」开关放在显眼位置。
//

import SwiftUI
import UIKit

struct CaptureView: View {

    @EnvironmentObject private var app: AppState

    /// 缩略图点开看大图
    @State private var showingShot = false
    /// 长按缩略图时按住看处理前
    @State private var comparing = false
    /// 全屏实时取景
    @State private var showingLiveView = false
    /// 要分享的本地文件（成片 JPEG / RAF 原件）
    @State private var shareURL: URL?

    /// 「直出」和「联机拍摄」都不生成动态
    private var isStaticMode: Bool { app.shotOutput.isStaticPhoto }
    private var isStillMode: Bool { app.shotOutput == .still }
    private var isDevelopMode: Bool { app.shotOutput == .developed }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    transportPicker
                    modePicker
                    connectionCard
                    if app.transport == .usb {
                        if app.isTetherMode {
                            tetherCard
                        } else {
                            autoImportCard
                        }
                    }
                    if isStaticMode {
                        shotCard
                    } else {
                        stylePicker
                    }
                    shutterArea
                    if isStaticMode {
                        staticHintCard
                    } else {
                        lastResultCard
                        hintCard
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if app.isConnected {
                        Button("断开") { app.disconnect() }
                            .font(.subheadline)
                    }
                }
            }
            .fullScreenCover(isPresented: $showingShot) {
                shotViewer
            }
            .fullScreenCover(isPresented: $showingLiveView) {
                LiveViewScreen()
            }
            .sheet(isPresented: Binding(
                get: { shareURL != nil },
                set: { if !$0 { shareURL = nil } }
            )) {
                if let url = shareURL {
                    FileShareSheet(url: url)
                }
            }
        }
    }

    /// Live 图只能从系统相册分享，这里直接跳到「照片」
    private func openPhotos() {
        guard let url = URL(string: "photos-redirect://") else { return }
        UIApplication.shared.open(url)
    }

    private var navigationTitle: String {
        switch app.shotOutput {
        case .live:      return "拍摄"
        case .developed: return "直出"
        case .still:     return "联机拍摄"
        }
    }

    // MARK: - 直出预设

    /// 一行胶囊。原来这里是三个并排的模式卡片，下面还跟着一张直出强度卡 ——
    /// 想拍一张能直出的图，得先理解「模式 / 强度 / 水印」三件事。
    /// 现在只问一次「今天想怎么出片」，选完就一直生效；
    /// 单独切模式、调强度那些细项在「设置 → 高级」里，一个都没删。
    private var modePicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(ShotPreset.selectable) { preset in
                        PresetChip(title: preset.title,
                                   icon: preset.icon,
                                   on: app.shotPreset == preset) {
                            app.applyPreset(preset)
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            HStack(spacing: 5) {
                Image(systemName: app.shotPreset.icon)
                    .font(.caption2)
                Text(app.shotPreset.subtitle)
                    .font(.caption2)
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(.none, value: app.shotPreset.rawValue)
        }
    }

    // MARK: - 通道切换

    private var transportPicker: some View {
        Picker("连接方式", selection: $app.transport) {
            ForEach(Transport.allCases) { item in
                Text(item.title).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .disabled(app.isBusy)
    }

    // MARK: - 连接卡片

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                StatusDot(color: statusColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.reconnectNote != nil ? "相机断开 · 正在自动重连" : app.linkState.label)
                        .font(.subheadline.weight(.semibold))
                    if let note = app.reconnectNote {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if !app.cameraInfo.isEmpty {
                        Text(app.cameraInfo)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if app.reconnectNote != nil {
                    // 自愈期间给一个出口：用户可能就是想拔线收工了
                    Button("停止") { app.cancelReconnect() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                } else if !app.isConnected {
                    Button {
                        app.connect()
                    } label: {
                        Text("连接")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 7)
                            .background(Color.fuji, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .disabled(app.isBusy)
                }
            }

            if !app.isConnected && app.reconnectNote == nil {
                Text(app.transport.setupHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var statusColor: Color {
        if app.reconnectNote != nil { return .orange }
        switch app.linkState {
        case .ready: return .green
        case .failed: return .red
        case .idle: return Color(.systemGray3)
        default: return .orange
        }
    }

    // MARK: - 机身快门自动出图

    private var autoImportCard: some View {
        VStack(alignment: .leading, spacing: 14) {

            // 没有取景是这一页最容易被误解成「功能丢了」的地方，放在最上面说清楚
            noPreviewBox

            VStack(alignment: .leading, spacing: 6) {
                Label("相机现在把自己当「U 盘」", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)

                Text("CARD READER 模式只能读卡：没有实时画面，电脑快门也按不动。\n\n要取景拍摄 → 机身菜单「连接设置 → USB 模式」选 USB TETHER SHOOTING AUTO，拔插一次线，回来点下面的按钮。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                app.reprobeUSB()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.clockwise")
                    Text("重新检测相机")
                }
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.fuji)
            .disabled(!app.isConnected || app.isBusy)

            Divider()

            Toggle(isOn: $app.autoImportFromBody) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("机身快门自动出图")
                        .font(.subheadline.weight(.semibold))
                    Text(isStillMode
                         ? "在相机上按快门，这张照片会自动回传并原样存进相册（不合成动态）。App 每 1.5 秒扫一次卡，不依赖相机主动通知。"
                         : "在相机上按快门，这张照片会自动回传并生成 Live 图。App 每 1.5 秒扫一次卡，不依赖相机主动通知。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(Color.fuji)
            .disabled(!app.isConnected)

            if !isStillMode {
                Toggle(isOn: Binding(get: { app.keepRAWForPost }, set: { app.keepRAWForPost = $0 })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("同时留 RAW（后期换模拟）")
                            .font(.subheadline.weight(.semibold))
                        Text(String(localized: "拍 RAW 时，除了出成片，再多回传一份 .RAF 原件到图库 → RAW 后期。每张多 1–3 秒、约 50MB，只保留最近 \(RAFStore.keepLimit) 张。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .tint(Color.fuji)
                .disabled(!app.isConnected)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// U 盘模式下的取景占位。空着会让人以为画面在加载，其实这个模式根本没有画面。
    private var noPreviewBox: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(.tertiarySystemFill))
            VStack(spacing: 7) {
                Image(systemName: "video.slash")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(.secondary)
                Text("U 盘模式 · 没有实时取景")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text("实时画面只在 TETHER 模式下提供")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(height: 148)
    }

    // MARK: - 联机拍摄

    private var tetherCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .foregroundStyle(Color.fuji)
                Text("实时取景")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if app.isLiveViewOn {
                    LiveFPSBadge(store: app.livePreview)
                }
                Button {
                    if app.isLiveViewOn {
                        app.stopLiveView()
                    } else {
                        app.startLiveView()
                    }
                } label: {
                    Text(app.isLiveViewOn ? "关闭取景" : "开启取景")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(Color.fuji)
                .disabled(!app.isConnected || app.isBusy)
            }

            liveLauncher

            if !app.tetherSummary.isEmpty {
                Text(app.tetherSummary)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// 取景入口。
    ///
    /// 画面不再塞在这张卡片里 —— 卡片里能分到的空间太小，怎么调都会显示不全。
    /// 这里只放一个"进全屏取景"的入口，真正的取景在 LiveViewScreen（全屏黑底）。
    private var liveLauncher: some View {
        Button {
            showingLiveView = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "camera.viewfinder")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text("全屏取景")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(launcherDetail)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.black, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var launcherDetail: String {
        if !app.isConnected { return "连上相机后可进入" }
        if app.isLiveViewOn { return String(localized: "取景中 · 尺寸 \(app.liveViewSize.title) · 点开铺满全屏") }
        return "点开铺满全屏 · 画面按原比例完整显示"
    }

    // 直出强度的四档控件原来在拍摄页，现已并入预设；
    // 需要单独调的话在「设置 → 高级 → 自动直出」。

    // MARK: - 本次已存

    /// 「拍完立刻看见」。左边是计数，右边是刚拍那张的缩略图，
    /// 点开看大图 —— 不看一眼很难确认刚才那下有没有对上焦。
    /// 直出模式下**长按缩略图**可以看处理前的样子。
    private var shotCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.down.right")
                    .foregroundStyle(Color.fuji)
                Text(String(localized: "本次已存 \(app.stillShotCount) 张"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let shot = app.lastShot {
                    Text(shot.sizeText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if let shot = app.lastShot {
                Button {
                    showingShot = true
                } label: {
                    HStack(spacing: 12) {
                        ZStack(alignment: .bottomLeading) {
                            Image(uiImage: comparing ? (shot.before ?? shot.thumbnail) : shot.thumbnail)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 96, height: 72)
                                .clipped()

                            if let _ = shot.before {
                                Text(comparing ? "处理前" : "处理后")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(.black.opacity(0.55), in: Capsule())
                                    .padding(4)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .onLongPressGesture(minimumDuration: 0.15, maximumDistance: 30) {
                            // 长按结束（或移动超距）自动回落；持续按住由 pressing 控制
                        } onPressingChanged: { pressing in
                            if shot.before != nil { comparing = pressing }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(shot.name)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(shot.note + " · " + shot.at.formatted(date: .omitted, time: .standard))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(shot.before == nil ? "点开看大图" : "长按看处理前 · 点开看大图")
                                .font(.caption2)
                                .foregroundStyle(Color.fuji)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)

                // 拍完立刻能发：静图直接系统分享；Live 图必须走相册（iOS 只允许系统相册发配对资源）
                HStack(spacing: 10) {
                    if shot.isLivePhoto {
                        Button {
                            openPhotos()
                        } label: {
                            Label("在相册中分享", systemImage: "photo.stack")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .tint(Color.fuji)
                    } else if let url = shot.shareFileURL {
                        Button {
                            shareURL = url
                        } label: {
                            Label("分享", systemImage: "square.and.arrow.up")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color.fuji)
                    }
                    if let raw = shot.rawFileURL {
                        Button {
                            shareURL = raw
                        } label: {
                            Label("导出原件", systemImage: "folder.badge.plus")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                    }
                    Spacer()
                }
                if shot.isLivePhoto {
                    Text("Live 图需要从系统相册分享：小红书/微博支持实况，微信会变成静图。")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            } else {
                Text(isDevelopMode
                     ? "还没有拍到照片。机身按下快门后，这里会显示自动直出的结果；判定不需要动的会明确写「未改动」。"
                     : "还没有拍到照片。机身按下快门后，原文件会直接落地（RAW 保持 .RAF），这里显示最近一张。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    @ViewBuilder
    private var shotViewer: some View {
        if let shot = app.lastShot {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 14) {
                    Spacer(minLength: 0)
                    Image(uiImage: comparing ? (shot.before ?? shot.thumbnail) : shot.thumbnail)
                        .resizable()
                        .scaledToFit()
                        .padding(.horizontal, 8)
                        .onLongPressGesture(minimumDuration: 0.15, maximumDistance: 40) {
                        } onPressingChanged: { pressing in
                            if shot.before != nil { comparing = pressing }
                        }
                    Spacer(minLength: 0)
                    VStack(spacing: 4) {
                        Text(shot.name)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.white)
                        Text("\(shot.sizeText) · \(shot.note)")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.6))
                        if shot.before != nil {
                            Text(comparing ? "松开恢复看处理后的样子" : "按住画面看处理前")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.4))
                        }
                    }
                    if let shot = app.lastShot {
                        if shot.isLivePhoto {
                            Button {
                                openPhotos()
                            } label: {
                                Label("在相册中分享", systemImage: "photo.stack")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .tint(.white)
                        } else if let url = shot.shareFileURL {
                            Button {
                                shareURL = url
                            } label: {
                                Label("分享", systemImage: "square.and.arrow.up")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Color.fuji)
                        }
                    }
                    Button("关闭") { showingShot = false }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 26)
                        .padding(.vertical, 10)
                        .background(.white.opacity(0.15), in: Capsule())
                        .padding(.bottom, 24)
                }
            }
        } else {
            Color.black.ignoresSafeArea().onTapGesture { showingShot = false }
        }
    }

    // MARK: - 运镜风格

    private var stylePicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("动态风格")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(MotionStyle.allCases) { style in
                        let selected = app.options.style == style
                        Button {
                            app.options.style = style
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(style.title)
                                    .font(.subheadline.weight(.semibold))
                                Text(style.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            .frame(width: 132, alignment: .leading)
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(selected ? Color.fuji : Color(.secondarySystemGroupedBackground))
                            )
                            .foregroundStyle(selected ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - 快门

    private var shutterArea: some View {
        VStack(spacing: 12) {
            Button {
                app.shoot()
            } label: {
                ZStack {
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.15), lineWidth: 4)
                        .frame(width: 92, height: 92)
                    Circle()
                        .fill(app.isConnected ? Color.fuji : Color(.systemGray3))
                        .frame(width: 74, height: 74)
                    Image(systemName: "camera.aperture")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.white)
                }
            }
            .disabled(!app.isConnected || app.isBusy)

            Text(shutterCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if app.transport == .usb, app.isTetherMode, !isStaticMode {
                Button {
                    app.toggleRecording()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: app.isRecording ? "stop.circle.fill" : "record.circle")
                        Text(app.isRecording ? "停止录制" : "录制视频")
                        if app.isRecording, let start = app.recordingStartedAt {
                            TimelineView(.periodic(from: start, by: 1)) { context in
                                Text(clockText(from: start, to: context.date))
                                    .monospacedDigit()
                            }
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background(app.isRecording ? Color.red : Color(.secondarySystemGroupedBackground),
                                in: Capsule())
                    .foregroundStyle(app.isRecording ? Color.white : Color.primary)
                }
                .disabled(!app.isConnected || app.isBusy)

                Text("X-M5 不接受电脑端的录制指令（设备信息里没有 0x9020/0x9021）。把机身档位放到「视频」，直接在机身上按录制键；停止后 app 会取回这段 MOV，并按「视频 → Live 图」的预设自动出图。")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    private func clockText(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private var shutterCaption: String {
        switch app.transport {
        case .usb:
            if app.isTetherMode {
                if app.awaitingBodyShutter {
                    return String(localized: "已切到「等机身快门」：现在按机身快门，\(app.shotOutput.afterShutterHint)。")
                }
                if isDevelopMode {
                    return "机身按快门 → 自动回传 → 体检 → 只补它补不了的地方 → 存静图。\n判定不需要动的会原样存，不重编码。这个按钮会先试一次电脑快门，试不通自动切到「等机身快门」。"
                }
                if isStillMode {
                    return "机身按快门 → 自动回传 → 原图直存相册，不合成动态。\n这个按钮会先试一次电脑快门；X-M5 固件只收命令不曝光，试不通会自动切到「等机身快门」。"
                }
                return "连接后可直接在机身按快门，app 每 0.25 秒扫一次，拍完自动回传并生成 Live 图。\n下面这个按钮会先试一次电脑快门——X-M5 固件只接受写入但不曝光，试不通会自动切到「等机身快门」。"
            }
            return "U 盘模式下电脑快门基本按不动。直接按机身快门——App 每 1.5 秒扫一次卡，新照片会自动回传。\n想用这个按钮和实时取景，得把机身 USB 模式改成 TETHER SHOOTING AUTO（上面那张卡片里点「重新检测」）。"
        case .wifi:
            if isDevelopMode {
                return "拍一张，等新照片落到卡上后回传，自动体检并直出"
            }
            return isStillMode
                ? "拍一张，等新照片落到卡上后回传，原图直接进相册"
                : "拍一张，自动等新照片落到卡上，再回传并生成 Live 图"
        }
    }

    // MARK: - 不生成动态的两种模式：说明卡

    private var staticHintCard: some View {
        Group {
            if isDevelopMode { developHintCard } else { stillHintCard }
        }
    }

    private var developHintCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("直出在做什么", systemImage: "wand.and.stars")
                .font(.footnote.weight(.semibold))

            Text("每张先体检：中间调偏暗、高光溢出、暗部堆积、中性区偏色。四项都在阈值内就**原样输出**——不重编码、不动一个像素，卡片上会明确写「未改动」。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("• 只补三样：欠曝提亮（≤ +0.5EV）、高光滚降、阴影轻抬。黑点锁死，反差尽量不动。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("• 色彩默认不动：不碰色相、饱和度，也不套任何滤镜。白平衡只在有明显中性锚点、且偏差超出「配方刻意的暖调」时回退 45%。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("• 原图留底：成片进相册，原始 JPEG 和处理参数留在 App 里（最近 50 张 / 200 条），随时能回溯。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("• 不支持录视频：需要动态请切到「Live 图」。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
    /// 联机拍摄（原图直存）的说明
    private var stillHintCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("联机拍摄模式在做什么", systemImage: "camera.aperture")
                .font(.footnote.weight(.semibold))

            Text("从回传完成到落地只有两步：写文件、交给系统。不渲染运镜、不编码配对视频，所以比 Live 图快得多；留存的是相机原始文件 —— JPEG 就存 JPEG，RAF 就存 RAF，不二次编码。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("• RAW（本模式）：保持 .RAF 原格式输出，不封装成 JPEG、不改扩展名。原件会先留一份在 App 里，再尝试存进相册；iOS 18 只认「未压缩 RAW」，压缩 RAW 被相册拒收时也不丢片，可到「设置 → 直出预设 → RAF 原件」导出到电脑后期。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("• 其他预设（日常直出 / 人像 / 胶片感）：仍取 RAF 里那张全尺寸 JPEG 出片，画质和机身直出一致、胶片模拟也保留 —— 那几条路要的是能直接发的成片。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("• 不支持录视频：这个模式只处理照片，界面上没有录制入口。机身若在录，写好的 MOV 会原样存进相册，不会丢，但也不会转成动态。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("• 想回到「拍完自动生成动态」，把上面的模式切到「Live 图」即可，参数都还在。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 最近一次结果

    private var lastResultCard: some View {
        Group {
            if let artifact = app.lastArtifact {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Image(systemName: "livephoto")
                            .foregroundStyle(Color.fuji)
                        Text("已生成 Live 图")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(artifact.diskSizeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let image = UIImage(contentsOfFile: artifact.photoURL.path) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(height: 180)
                            .frame(maxWidth: .infinity)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    Text("去「照片」里长按这张图即可播放动态；顶部会显示 LIVE 标记。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    private var hintCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("关于「联机直出」", systemImage: "info.circle")
                .font(.footnote.weight(.semibold))

            Text("富士机身不录 Live Photo，所以动态是按你选的风格，从这张静图里做出来的运镜。想更接近真实瞬间，可以切到「缓推」配合人物微表情，观感最自然。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            Text("「拍完手机里自动就有」只有两条路：")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                Text("• Wi-Fi：app 里按快门 → 相机拍 → 自动等新图 → 回传 → 出 Live 图。首次使用要先在系统设置里连上相机热点。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("• USB 联机（TETHER）：相机选 USB TETHER SHOOTING AUTO，app 里按快门即可拍完直出。列表是空的，因为 tether 模式下相机不暴露存储卡。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("• USB 读卡器（CARD READER）：能看到卡里所有照片，靠机身上按快门 + 自动侦测新文件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - 预设胶囊

/// 四个预设横向排开，点一下就生效。比原来三张模式卡片更窄，
/// 一行文字就说清这套配方会做什么。
private struct PresetChip: View {
    let title: String
    let icon: String
    let on: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.caption2)
                Text(title)
                    .font(.footnote.weight(.medium))
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .background(
                Capsule().fill(on ? Color.fuji : Color(.secondarySystemGroupedBackground))
            )
            .foregroundStyle(on ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }
}
