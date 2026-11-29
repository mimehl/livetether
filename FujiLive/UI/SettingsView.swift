//
//  SettingsView.swift
//  FujiLive
//

import SwiftUI
import UIKit

struct SettingsView: View {

    @EnvironmentObject private var app: AppState
    @Environment(\.openURL) private var openURL
    @State private var showLog = false
    @State private var showingRecords = false
    @State private var advancedExpanded = false
    @State private var confirmingReset = false
    @State private var confirmingClear = false
    @State private var storageText = "计算中…"
    @State private var probeText: String?
    @State private var probing = false

    var body: some View {
        NavigationStack {
            Form {
                presetSection

                Section {
                    Picker("连接方式", selection: $app.transport) {
                        ForEach(Transport.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(app.isBusy)
                } header: {
                    Text("连接方式")
                } footer: {
                    Text("USB-C 走系统自带的 PTP 主机端，稳定性和速度都明显更好；Wi-Fi 不需要线，但要让手机与相机处于同一网络。")
                }

                if app.transport == .wifi {
                    wifiSection
                } else {
                    usbSection
                }

                Section {
                    Button {
                        withAnimation { advancedExpanded.toggle() }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("高级 · 逐项微调")
                                Text("出片模式、直出强度、水印、Live 图、视频")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: advancedExpanded ? "chevron.up" : "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                } footer: {
                    Text("默认不用动：选一个预设，连上相机，按快门就行。")
                }

                if advancedExpanded {
                    Section {
                        Picker("出片模式", selection: $app.shotOutput) {
                            ForEach(ShotOutput.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                    } header: {
                        Text("出片模式")
                    } footer: {
                        Text("拍摄页已经改成选预设。这里保留单独切换，改完预设会显示「自定义」。")
                    }

                Section {
                    Picker("动态风格", selection: $app.options.style) {
                        ForEach(MotionStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("片段时长")
                            Spacer()
                            Text(String(format: "%.1f 秒", app.options.duration))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $app.options.duration, in: 1.5...3.0, step: 0.1)
                    }

                    Picker("视频长边", selection: $app.options.longEdge) {
                        Text("1080（更小更快）").tag(CGFloat(1080))
                        Text("1440（推荐）").tag(CGFloat(1440))
                        Text("1920（最清晰）").tag(CGFloat(1920))
                    }
                } header: {
                    Text("Live 图生成")
                } footer: {
                    Text("片段越长文件越大，相册里长按的观感也越长。iPhone 原生 Live 图是 3 秒，这里因为没有「拍摄前」的画面，2 秒左右最自然。")
                }

                Section {
                    Picker("直出强度", selection: $app.developStrength) {
                        ForEach(DevelopStrength.allCases) { level in
                            Text(level.title).tag(level)
                        }
                    }
                    .pickerStyle(.segmented)

                    Toggle(isOn: $app.keepOriginalJPEG) {
                        Text("保留原始 JPEG")
                    }
                    .tint(Color.fuji)
                } header: {
                    Text("自动直出")
                } footer: {
                    Text("直出先体检再动手：四项指标都在阈值内就原样输出，一个字节都不重编码。处理参数存成 JSON 留在 App 里（最近 200 条），勾选后原始 JPEG 也留底（最近 50 张），在「直出预设 → 直出记录」里可随时存回相册。")
                }

                watermarkSection

                Section {
                    Toggle(isOn: $app.videoPreset.autoGenerate) {
                        Text("视频自动出图")
                    }
                    .tint(Color.fuji)

                    Picker("截取位置", selection: $app.videoPreset.segmentAnchor) {
                        ForEach(VideoSegmentAnchor.allCases) { anchor in
                            Text(anchor.title).tag(anchor)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(!app.videoPreset.autoGenerate)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("截取时长")
                            Spacer()
                            Text(String(format: "%.1f 秒", app.videoPreset.clampedDuration))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $app.videoPreset.duration, in: 2.0...3.0, step: 0.1)
                    }
                    .disabled(!app.videoPreset.autoGenerate)

                    Picker("封面帧", selection: $app.videoPreset.coverAnchor) {
                        ForEach(VideoCoverAnchor.allCases) { anchor in
                            Text(anchor.title).tag(anchor)
                        }
                    }
                    .disabled(!app.videoPreset.autoGenerate)

                    if app.videoPreset.coverAnchor == .beforeEnd {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("结束前")
                                Spacer()
                                Text(String(format: "%.1f 秒", app.videoPreset.beforeEndSeconds))
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $app.videoPreset.beforeEndSeconds, in: 0.1...2.5, step: 0.1)
                        }
                        .disabled(!app.videoPreset.autoGenerate)
                    }

                    Text(app.videoPreset.summary)
                        .font(.caption)
                        .foregroundStyle(app.videoPreset.autoGenerate ? Color.fuji : Color.secondary)
                } header: {
                    Text("视频 → Live 图")
                } footer: {
                    Text("""
                    打开后，相机里的视频、从相册导入的视频、从 SD 卡导入的视频，都会按这套参数直接截好存进相册，不再弹剪辑器。

                    想单独调某一条：到「相机胶卷」长按那段视频，选「用剪辑器挑帧」。那里也可以用这里的参数做起点，再拖滑块微调。

                    iOS 只把 2–3 秒的动态认作 Live 图，所以时长锁在这个区间；封面取「结尾」时，相册里显示最后一帧，长按回放前一段。
                    """)
                }
                }

                Section {
                    Button {
                        probing = true
                        Task {
                            let text = await app.runTetherProbe()
                            probeText = text
                            probing = false
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("TETHER 探测")
                                Text("相机切到 USB TETHER 模式后点这里")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if probing {
                                ProgressView()
                            } else {
                                Image(systemName: "waveform.path.ecg")
                                    .foregroundStyle(Color.fuji)
                            }
                        }
                    }
                    .disabled(probing || app.isBusy)

                    Button {
                        showLog = true
                    } label: {
                        HStack {
                            Text("协议调试日志")
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    Button {
                        app.startRotationCheck()
                    } label: {
                        HStack {
                            Text("诊断相机姿态")
                            Spacer()
                            if app.rotationCheckRunning {
                                ProgressView()
                            } else {
                                Image(systemName: "rotate.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .disabled(app.rotationCheckRunning || !app.isConnected)

                    // 曾经有过「标定旋转方向（4 步）」：把 0xD22F 的值映射成机身角度。
                    // 实测两轮同一姿态读出 186/93/30/2 和 1/35/5/5，取景中更是在
                    // 0…621 之间乱跳 —— 这条属性在 X-M5 上是无效数据，功能已撤掉，
                    // 竖拍改由预览框右上角的 ↻ 手动旋转（点一下 90°，长按复位）。

                    if let result = app.rotationCheckResult {
                        Text(result)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button("清理临时文件", role: .destructive) {
                        app.clearTemporaryFiles()
                    }
                } header: {
                    Text("诊断")
                } footer: {
                    Text("探测只发只读命令（读设备信息、读属性），不会改相机设置。结果会同时写进协议调试日志。")
                }

                Section {
                    HStack {
                        Text("本地占用")
                        Spacer()
                        Text(storageText)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Button("恢复默认设置") { confirmingReset = true }
                    Button("清除 App 内缓存", role: .destructive) { confirmingClear = true }
                } header: {
                    Text("存储")
                } footer: {
                    Text("""
                    恢复默认设置：只把偏好改回出厂值（出图模式、预设、水印、视频参数、开关），不动任何文件。

                    清除 App 内缓存：删掉 App 沙盒里的 RAF 归档、留底原图、直出记录、分享缓存、日志和临时文件，释放约 \(storageText)。

                    这个 App 不会读取、也不会删除系统相册里的任何照片；上面两项都只动 App 自己的沙盒，不需要相册权限。
                    """)
                }

                Section {
                    Text("""
                    富士相机不支持拍摄 Live Photo。本 app 的做法是：把相机传回的静图当作画面帧，渲染一段缓慢运镜的 MOV，再用同一个 UUID 把两个文件标记成一对写入相册，系统就会识别为 Live 图。

                    视频那条路不一样：动态就是视频里真实存在的画面，所以直接截一帧当封面、再裁出 2–3 秒当作动态。开「视频自动出图」后，拍完视频点一下（或导入时）就会按预设自动完成。

                    USB-C 通道基于 Apple 的 ImageCaptureCore，不需要任何私有协议；Wi-Fi 通道走富士相机遥控协议（端口 55740，在 X-T1 / X-T2 世代验证充分），并按 SDK FTLPTPIP 的 PCSS 广播自动发现相机。SDK 电脑端的「无线联机拍摄固定」是另一套 PTP/IP，本通道暂不支持；新机身如遇握手失败，可到「协议调试日志」里对照十六进制调整 Core/FujiProtocol.swift 的常量。
                    """)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } header: {
                    Text("说明")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .task { storageText = Self.storageSummary() }
            .alert("恢复默认设置？", isPresented: $confirmingReset) {
                Button("恢复默认", role: .destructive) {
                    app.resetSettingsToDefault()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("出图模式、直出预设、水印、视频参数和各类开关都会回到出厂值。文件、相册都不受影响。")
            }
            .alert("清除 App 内缓存？", isPresented: $confirmingClear) {
                Button("清除", role: .destructive) {
                    _ = app.clearLocalData()
                    storageText = Self.storageSummary()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(String(localized: "只删 App 沙盒内的缓存：RAF 归档、留底原图、直出记录、分享缓存和日志，释放约 \(storageText)。\n\n系统相册完全不受影响。想长期保留 RAW 的话，建议先在图库 → RAW 后期里长按导出到「文件」。"))
            }
            .alert("现在把相机转成竖拍", isPresented: $app.rotationCheckPrompt) {
                Button("已转好，继续") { app.continueRotationCheck() }
                Button("取消", role: .cancel) { app.cancelRotationCheck() }
            } message: {
                Text("横拍姿态已经记录完毕。请把相机立起来（转 90°），然后点「已转好」。全程只读，不会改相机设置。")
            }
            .sheet(isPresented: $showLog) {
                DebugLogView()
            }
            .sheet(isPresented: $showingRecords) {
                DevelopRecordView()
            }
            .sheet(isPresented: Binding(get: { probeText != nil },
                                        set: { if !$0 { probeText = nil } })) {
                ProbeReportView(text: probeText ?? "")
            }
        }
    }

    private static func storageSummary() -> String {
        AppDataManager.totalText
    }

    // MARK: - 直出预设

    /// 首屏只留这一块需要用户决策的东西：选一次配方，之后就不用再进来。
    private var presetSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(ShotPreset.selectable) { preset in
                        chip(preset.title, on: app.shotPreset == preset) {
                            app.applyPreset(preset)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(height: 34)
            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 4, trailing: 12))

            Label {
                Text(app.shotPreset.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } icon: {
                Image(systemName: app.shotPreset.icon)
                    .foregroundStyle(Color.fuji)
            }

            Button {
                showingRecords = true
            } label: {
                HStack {
                    Text("直出记录")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }


        } header: {
            Text("直出预设")
        } footer: {
            Text("一次设定，之后每一张都沿同一套逻辑落地：拍完自动出片进相册，不用再点第二次。「纯净原片」拍到 RAW 时保持 .RAF 原文件，在图库 → RAW 后期里管理、导出。逐项微调收在下面的「高级」里。")
        }
    }

    // MARK: - 水印

    private var watermarkSection: some View {
        Section {
            Toggle(isOn: $app.watermark.enabled) {
                Text("生成时加水印")
            }
            .tint(Color.fuji)

            if app.watermark.enabled {
                // 自适应：横版、竖版（含方图/宽幅思路）两种画幅同时预览，
                // 不用手动切换 —— 水印本身就按图片实际比例自适应，这里只是两块样张
                WatermarkPreview(settings: app.watermark)
                    .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))

                StyleChips(selection: $app.watermark.style)
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 4, trailing: 12))

                Text(app.watermark.style.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if !app.watermark.style.keepsCanvas {
                    Label("Live 图会自动换成信息条：静帧和视频必须同尺寸，加边框的版式进不去",
                          systemImage: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Picker("墨色", selection: $app.watermark.ink) {
                    ForEach(WatermarkInk.allCases) { ink in
                        Text(ink.title).tag(ink)
                    }
                }
                .pickerStyle(.segmented)

                if app.watermark.style == .minimal {
                    Picker("位置", selection: $app.watermark.corner) {
                        ForEach(WatermarkCorner.allCases) { corner in
                            Text(corner.title).tag(corner)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                FontChips(selection: $app.watermark.font)
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 4, trailing: 12))

                Toggle("机型", isOn: $app.watermark.showCamera).tint(Color.fuji)
                Toggle("拍摄参数", isOn: $app.watermark.showExposure).tint(Color.fuji)
                Toggle("胶片模拟", isOn: $app.watermark.showFilmSim).tint(Color.fuji)
                Toggle("日期", isOn: $app.watermark.showDate).tint(Color.fuji)
                Toggle("地点", isOn: $app.watermark.showPlace).tint(Color.fuji)
                if app.watermark.showPlace {
                    placeRow
                }

                HStack {
                    Text("签名")
                    Spacer()
                    TextField("留空则不显示", text: $app.watermark.signature)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                }
            }
        } header: {
            Text("水印")
        } footer: {
            Text("""
            机型、镜头、焦距、光圈、快门、ISO、日期从照片 EXIF 读；胶片模拟从富士 MakerNote 解析（Provia / Classic Chrome / Classic Neg / ACROS 等全系列），读不出来就不显示。签名是一段固定文字。

            八种版式按「打扰程度」排：极简 → 信息条 → 品牌标 → 拍立得 → EXIF 卡片 → 画廊白框 → 胶片齿孔 → 日期戳。品牌标用的是你自己放的 BrandLogo.png；没放就显示 App 名称。前三种不改画布，Live 图里也能用；后五种会加边或加卡，只用于直出和单张。

            水印只画在成片上，原图不动。联机拍摄模式（只存原图）不加水印，那里要的是干净底片。

            「地点」用的是手机定位，只取城市和区两级（如「杭州 · 西湖区」），在手机本地解析、只写进水印像素，不会上传到任何地方。打开时会请求一次定位授权；没授权或定位失败就自动跳过这一项，不影响出图。地点每 5 分钟最多重取一次，换地方拍摄回到前台会自动刷新。

            墨色「自动」看的是水印落的那块角落，不是整张图 —— 画面整体偏暗但水印压在窗户上，也会自动改黑字。预设有暗角和逆光时仍建议手动定墨色。预览用示例参数，实际照片会显示它自己的 EXIF。

            水印按每张照片的实际比例自适应排版：字号、边距、条带全部跟画幅走，横拍、竖拍、方图、宽幅出来的观感一致。预览同时摆了横、竖两块样张。
            """)
        }
    }

    /// 地点水印的状态行 —— 定位是个会失败的外部依赖，得让用户看见现在到底什么情况：
    /// 定位中 / 已拿到哪个地点 / 没授权（给一个去设置的入口）/ 取不到。
    @ViewBuilder private var placeRow: some View {
        switch app.placeStatus {
        case .idle:
            Label("还没定位。拍第一张时会自动取一次当前位置", systemImage: "location")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .locating:
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini)
                Text("正在定位…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .ready(let name):
            Label(String(localized: "当前地点：\(name)"), systemImage: "location.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .denied:
            VStack(alignment: .leading, spacing: 6) {
                Label("没有定位权限，水印上不会出现地点", systemImage: "location.slash")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Button("去系统设置开启") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
                .font(.caption)
            }
        case .unavailable(let reason):
            Label(String(localized: "暂时取不到地点（\(reason)），下一张会再试"), systemImage: "location.slash")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Wi-Fi

    private var wifiSection: some View {
        Section {
            // 自动发现：SDK FTLPTPIP 的 PCSS DISCOVERY（UDP 广播 55743/55740）
            HStack {
                Text("局域网相机")
                Spacer()
                if app.isScanningWiFi {
                    ProgressView().scaleEffect(0.8)
                    Text("扫描中…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Button("扫描相机") { app.scanWiFi() }
                        .font(.footnote)
                }
            }

            ForEach(app.wifiCandidates) { camera in
                Button {
                    app.host = camera.host
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: app.host == camera.host
                              ? "checkmark.circle.fill" : "camera.fill")
                            .font(.caption)
                            .foregroundStyle(app.host == camera.host ? Color.fuji : Color.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(camera.title)
                                .font(.footnote)
                            Text(camera.subtitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .buttonStyle(.plain)
            }

            HStack {
                Text("相机地址")
                Spacer()
                TextField("192.168.0.1", text: $app.host)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.decimalPad)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
            HStack {
                Text("设备名")
                Spacer()
                TextField("FujiLive", text: $app.deviceName)
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
            }

            DisclosureGroup("机身怎么设置（按 SDK 手册）") {
                VStack(alignment: .leading, spacing: 7) {
                    Text("本 App 用的模式 · 相机热点遥控")
                        .fontWeight(.semibold)
                    Text("① 手机到「系统设置 → 无线局域网」加入相机热点（FUJIFILM-xxxx）。")
                    Text("② 机身进入无线通信／遥控；首次连接机身屏幕会弹确认，按 OK。")
                    Text("③ 回到这里点「扫描相机」；扫不到就填 192.168.0.1。")

                    Text("SDK 电脑端用的模式 · 本 App 暂不支持")
                        .fontWeight(.semibold)
                        .padding(.top, 4)
                    Text("SDK 手册 p30–33：相机与电脑接入同一 AP → 机身「连接设置 → PC 连接模式」选「无线联机拍摄固定／无线固定」→ 在「信息」里查相机实际 IP → 以 IPv4 地址连接。这是另一套 PTP/IP，端口不是 55740，本 App 连不上。")
                    Text("该模式下机身指示灯：红灯闪找 AP、橙灯闪等软件连接、绿灯闪可联机。")
                        .foregroundStyle(.secondary)
                }
                .font(.caption2)
                .padding(.vertical, 4)
            }
            .font(.footnote)

            Button(app.isConnected ? "断开连接" : "连接相机") {
                if app.isConnected {
                    app.disconnect()
                } else {
                    app.connect()
                }
            }
            .disabled(app.isBusy)
        } header: {
            Text("Wi-Fi 连接")
        } footer: {
            Text("先点「扫描相机」自动找（首次会向 iOS 申请本地网络权限，请允许）；扫不到就填机身「信息」里显示的 IP。地址和设备名会记住。")
        }
    }

    // MARK: - USB

    private var usbSection: some View {
        Section {
            Toggle(isOn: $app.autoImportFromBody) {
                Text("机身快门自动出图")
            }
            .tint(Color.fuji)

            Picker(selection: $app.liveViewSize) {
                ForEach(LiveViewSize.allCases) { size in
                    Text(size.title).tag(size)
                }
            } label: {
                Text("取景尺寸")
            }
            .pickerStyle(.segmented)

            HStack {
                Text(app.liveViewSize.detail)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
            }

            Toggle(isOn: $app.showRawFiles) {
                Text("列表里显示 RAW")
            }
            .tint(Color.fuji)

            Button(app.isConnected ? "断开连接" : "连接相机") {
                if app.isConnected {
                    app.disconnect()
                } else {
                    app.connect()
                }
            }
            .disabled(app.isBusy)

            if app.isConnected, !app.cameraInfo.isEmpty {
                HStack {
                    Text("相机")
                    Spacer()
                    Text(app.cameraInfo)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("USB-C")
        } footer: {
            Text("""
            相机菜单 → 网络/USB 设置里的 USB 模式：
            · 只想导照片：选「USB CARD READER」
            · 想用 app 里的快门键：选「USB TETHER SHOOTING AUTO」

            用的是数据线还是充电线很容易搞错。插上后没反应，先换一根线。

            关于 RAW：系统相册只能打开「未压缩 RAW」；机身若用了无损/有损压缩 RAW，.RAF 本体在 iPhone 上打不开。「日常直出 / 人像 / 胶片感」这几个预设不解马赛克，而是读 RAF 里那张全分辨率 JPEG（相机为预览存的，画质等同直出 JPEG，胶片模拟也保留），所以压缩 RAW 一样能出片。选「纯净原片」则相反：保持 .RAF 原文件输出，不封装成 JPEG，原件在图库 → RAW 后期里随时导出；系统相册收不下压缩 RAW 时会自动留档，不会丢片。

            RAW+JPEG 模式下卡里同一张照片会存两份，默认只列 JPEG；联机拍摄时若机身把两份都送进缓冲，可能会各出一张。
            """)
        }
    }
}

// MARK: - 版式 / 字体 胶囊选择

/// 八种版式塞不进 segmented 控件（iOS 会压成看不清的小块），
/// 横向滚动的胶囊既放得下，又能一眼扫完。
private struct StyleChips: View {
    @Binding var selection: WatermarkStyle

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(WatermarkStyle.allCases) { style in
                    chip(style.title, on: selection == style) { selection = style }
                }
            }
            .padding(.vertical, 2)
        }
        .frame(height: 34)
    }
}

private struct FontChips: View {
    @Binding var selection: WatermarkFont

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(WatermarkFont.allCases) { font in
                    chip(font.title, on: selection == font) { selection = font }
                }
            }
            .padding(.vertical, 2)
        }
        .frame(height: 34)
    }
}

private func chip(_ title: String, on: Bool, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Text(title)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background(
                Capsule().fill(on ? Color.fuji : Color(.tertiarySystemFill))
            )
            .foregroundStyle(on ? Color.white : Color.primary)
    }
    .buttonStyle(.plain)
}

// MARK: - 水印预览

/// 边调边看。水印是纯视觉的东西，没有预览就只能盲猜。
/// 样片是程序画的渐变，不是用户的照片 —— 只用来判断字号、边距、版式。
private struct WatermarkPreview: View {

    let settings: WatermarkSettings

    var body: some View {
        VStack(spacing: 10) {
            // 自适应：水印按图片实际比例计算，这里把最常见的两种画幅同时摆出来，
            // 横拍竖拍的效果一眼都看得到，不需要手动切换
            PreviewCanvas(settings: settings, landscape: true)
            PreviewCanvas(settings: settings, landscape: false)
        }
    }
}

/// 单块样张。样片是程序画的渐变，不是用户的照片 —— 只用来判断字号、边距、版式。
private struct PreviewCanvas: View {

    let settings: WatermarkSettings
    let landscape: Bool

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(.tertiarySystemFill))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if !settings.hasAnyContent {
                Text("勾选至少一项内容")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(height: landscape ? 150 : 210)
        .task(id: PreviewID(settings: settings, landscape: landscape)) { render() }
    }

    /// settings 是结构体，task(id:) 需要一个 Equatable 的复合键
    private struct PreviewID: Equatable {
        let settings: WatermarkSettings
        let landscape: Bool
    }

    private func render() {
        guard settings.hasAnyContent, let base = Self.sampleImage(landscape: landscape) else {
            image = nil
            return
        }
        let stamp = WatermarkRenderer.stamp(settings: settings, meta: .sample, sampling: base)
        image = WatermarkRenderer.preview(image: base, stamp: stamp, maxWidth: 900)
    }

    /// 渐变样片：左上暗、右下暖，中间一块亮主体。横版 3:2 / 竖版 2:3。
    /// 内容位置全部按比例画，两种画幅都能验到「亮斑压字」和「暗部压字」。
    private static func sampleImage(landscape: Bool) -> CGImage? {
        let size = landscape ? CGSize(width: 900, height: 600) : CGSize(width: 600, height: 900)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true

        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let ctx = context.cgContext
            let colors = [
                UIColor(red: 0.12, green: 0.16, blue: 0.24, alpha: 1).cgColor,
                UIColor(red: 0.34, green: 0.33, blue: 0.36, alpha: 1).cgColor,
                UIColor(red: 0.80, green: 0.64, blue: 0.47, alpha: 1).cgColor,
            ]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                         colors: colors as CFArray,
                                         locations: [0, 0.55, 1]) {
                ctx.drawLinearGradient(gradient,
                                       start: CGPoint(x: 0, y: 0),
                                       end: CGPoint(x: size.width, y: size.height),
                                       options: [])
            }
            // 亮主体 + 一块暗部，两种墨色都能验一遍
            UIColor.white.withAlphaComponent(0.52).setFill()
            ctx.fillEllipse(in: CGRect(x: size.width * 0.55, y: size.height * 0.14,
                                       width: size.width * 0.26, height: size.width * 0.26))
            UIColor.black.withAlphaComponent(0.26).setFill()
            ctx.fillEllipse(in: CGRect(x: size.width * 0.14, y: size.height * 0.48,
                                       width: size.width * 0.36, height: size.width * 0.30))
        }.cgImage
    }
}

// MARK: - 探测结果

/// 探测输出是一堆十六进制和返回码，用等宽字体排才好对位。
private struct ProbeReportView: View {
    let text: String

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .navigationTitle("TETHER 探测结果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    ShareLink(item: text) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 直出记录

/// 「设置 → 直出预设 → 直出记录」。
/// DevelopStore 以前只写不读，界面里那句「随时可以回溯」一直落不了地。
/// 这里只读 Documents/Develop/plan-*.json：看清每张动了什么，
/// 有留底的话把原始 JPEG 一键存回相册。
private struct DevelopRecordView: View {

    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var records: [DevelopStore.Record] = []
    @State private var restoring: String?

    var body: some View {
        NavigationStack {
            List {
                if records.isEmpty {
                    Text("还没有直出记录。用「日常直出 / 人像 / 胶片感」拍一张，就会记在这里。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(records) { record in
                        Section {
                            HStack {
                                Label(record.name, systemImage: "photo")
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                Text(Self.timeText(record.at))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }

                            Text(record.plan.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            HStack(spacing: 10) {
                                Text(record.skipped ? "未改动" : "已处理")
                                Text(DevelopStrength(rawValue: record.strength)?.title ?? record.strength)
                                Text(String(format: "%.2fs", record.elapsed))
                                Text("\(record.pixelWidth)×\(record.pixelHeight)")
                            }
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)

                            if record.hasOriginal {
                                Button {
                                    restoring = record.id
                                    Task {
                                        await app.restoreOriginal(record)
                                        restoring = nil
                                    }
                                } label: {
                                    HStack {
                                        Label("把原始 JPEG 存回相册", systemImage: "arrow.uturn.backward")
                                        Spacer()
                                        if restoring == record.id { ProgressView() }
                                    }
                                }
                                .disabled(restoring != nil)
                            } else {
                                Text(record.skipped
                                     ? "这张没动过，本来就是原图"
                                     : "原图留底已清理，或当时没开「保留原始 JPEG」")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("直出记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task { records = DevelopStore.recent() }
        }
    }

    private static func timeText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f.string(from: date)
    }
}
