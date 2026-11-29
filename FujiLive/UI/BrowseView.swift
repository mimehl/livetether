//
//  BrowseView.swift
//  FujiLive
//
//  USB 通道能拿到完整文件列表；Wi-Fi 通道没有「列目录」指令，只能按序号逐张问，
//  所以默认只读前 8 张。两条通道在界面上长一个样，差别只体现在数量上。
//

import SwiftUI
import UIKit
import PhotosUI

struct BrowseView: View {

    @EnvironmentObject private var app: AppState

    @State private var showLibraryPicker = false
    @State private var showFileImporter = false
    @State private var pickedItem: PhotosPickerItem?
    /// 拼接 Live 图的两组多选入口
    @State private var showStitchLibraryPicker = false
    @State private var pickedStitchItems: [PhotosPickerItem] = []
    @State private var showStitchFileImporter = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    var body: some View {
        NavigationStack {
            ScrollView {
                if !app.isConnected {
                    emptyState
                } else if app.assets.isEmpty {
                    if app.isTetherMode {
                        tetherState
                    } else {
                        loadingState
                    }
                } else {
                    content
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("相机胶卷")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable {
                app.refreshGallery()
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    // 两个导入入口收进一个菜单，比并排放两个按钮清楚
                    Menu {
                        Button {
                            showLibraryPicker = true
                        } label: {
                            Label("从相册导入视频", systemImage: "photo.badge.plus")
                        }

                        Button {
                            showStitchLibraryPicker = true
                        } label: {
                            Label("相册选拼接片段（2–4 段）", systemImage: "square.stack.3d.up.badge.plus")
                        }

                        Button {
                            showFileImporter = true
                        } label: {
                            Label("从 SD 卡 / 文件导入", systemImage: "folder.badge.plus")
                        }

                        Button {
                            showStitchFileImporter = true
                        } label: {
                            Label("文件选拼接片段（2–4 段）", systemImage: "folder.badge.gearshape")
                        }
                    } label: {
                        Image(systemName: "plus.circle")
                    }
                    .disabled(app.isBusy)
                    .accessibilityLabel("导入")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        app.refreshGallery()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(!app.isConnected || app.isBusy)
                }
            }
            // 只筛视频；不传 photoLibrary，走进程外的系统选择器，不需要相册读取权限
            .photosPicker(isPresented: $showLibraryPicker,
                          selection: $pickedItem,
                          matching: .videos,
                          preferredItemEncoding: .current)
            .onChange(of: pickedItem) { _, item in
                guard let item = item else { return }
                pickedItem = nil
                app.importVideoFromLibrary(item)
            }
            // 拼接：相册多选（2–4 段，最少 2 段才能拼）
            .photosPicker(isPresented: $showStitchLibraryPicker,
                          selection: $pickedStitchItems,
                          maxSelectionCount: 4,
                          matching: .videos,
                          preferredItemEncoding: .current)
            .onChange(of: pickedStitchItems) { _, items in
                guard !items.isEmpty else { return }
                pickedStitchItems = []
                app.importVideosForStitch(items)
            }
            // SD 卡读卡器插上后就在「文件 → 位置」里，走系统文件选择器即可
            .fileImporter(isPresented: $showFileImporter,
                          allowedContentTypes: SDFileImporter.allowedTypes,
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    app.importFiles(urls)
                case .failure(let error):
                    app.noteFileImporterError(error)
                }
            }
            // 拼接：文件多选（2–4 段）
            .fileImporter(isPresented: $showStitchFileImporter,
                          allowedContentTypes: [.movie],
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    app.importFilesForStitch(urls)
                case .failure(let error):
                    app.noteFileImporterError(error)
                }
            }
            .sheet(item: $app.videoSession) { session in
                VideoLiveEditorView(session: session)
                    .environmentObject(app)
            }
            .sheet(item: $app.stitchSession) { session in
                VideoStitchEditorView(session: session)
                    .environmentObject(app)
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(app.cameraInfo.isEmpty ? "已连接" : app.cameraInfo)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(localized: "\(app.assets.count) 张可选"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(app.assets) { cell in
                    gridCell(for: cell)
                }
            }
            .padding(.horizontal, 12)

            Text("点照片 = 回传原图并合成 Live 图（动态是运镜）。点视频 = 按设置里的预设自动截成 Live 图（默认取最后 2.5 秒、封面用结尾帧）；长按视频可以改用剪辑器自己挑帧。RAW（RAF）也能用：不解马赛克，直接取文件里那张全分辨率 JPEG（压缩 RAW 一样能出片，iOS 相册只认未压缩 RAW 本体），所以只回传几 MB。RAW+JPEG 同名时默认只列 JPEG，可在设置 → USB-C 里调整。想保留 RAF 原件，先选「纯净原片」预设：那条路不转 JPEG，.RAF 原文件会留在 App 里并可导出。左上角「+」可以从相册导入视频，也可以从 SD 卡 / 文件 App 批量导入。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 20)
        }
    }

    private func gridCell(for cell: AssetCell) -> some View {
        Button {
            app.convertToLive(id: cell.id)
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))

                if let thumbnail = cell.thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: cell.thumbnailFailed ? "exclamationmark.triangle" : "photo")
                            .font(.system(size: 18, weight: .light))
                        Text(cell.formatText)
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(.tertiary)
                }

                if cell.isConverting {
                    Color.black.opacity(0.35)
                    ProgressView()
                        .tint(.white)
                }

                // 视频：中间一个播放标记，右上角标时长
                if cell.isVideo {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.white, .black.opacity(0.35))
                        .shadow(radius: 2)

                    VStack {
                        HStack {
                            Spacer()
                            Text(cell.durationText)
                                .font(.system(size: 9, weight: .bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color.black.opacity(0.55), in: Capsule())
                        }
                        Spacer()
                    }
                    .padding(5)
                }

                // RAW：左上角标一下，免得和同名 JPEG 混淆
                if cell.isRaw {
                    VStack {
                        HStack {
                            Text("RAW")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color.fuji.opacity(0.92), in: Capsule())
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(5)
                }

                VStack {
                    Spacer()
                    HStack(spacing: 4) {
                        Text(cell.name)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.45), in: Capsule())
                        Spacer(minLength: 0)
                    }
                }
                .padding(5)
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(app.isBusy)
        .contextMenu {
            if cell.isVideo {
                Button {
                    app.openVideoEditor(id: cell.id)
                } label: {
                    Label("用剪辑器挑帧", systemImage: "scissors")
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: app.transport == .usb ? "cable.connector.slash" : "wifi.exclamationmark")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.tertiary)
            Text("还没连上相机")
                .font(.headline)
            Text(app.transport.setupHint)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)
            Button("连接") { app.connect() }
                .buttonStyle(.borderedProminent)
                .tint(Color.fuji)
                .padding(.top, 4)
                .disabled(app.isBusy)

            Divider()
                .padding(.horizontal, 60)
                .padding(.vertical, 6)

            // 这两条路都不需要相机，所以未连接时也要给得出来
            Button {
                showFileImporter = true
            } label: {
                Label("从 SD 卡 / 文件导入", systemImage: "folder.badge.plus")
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: 240)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.fuji)
            .disabled(app.isBusy)

            Button {
                showLibraryPicker = true
            } label: {
                Label("从相册导入视频", systemImage: "photo.badge.plus")
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: 240)
            }
            .buttonStyle(.bordered)
            .tint(Color.fuji)
            .disabled(app.isBusy)

            Text("SD 卡里可以一次选多张照片批量生成；视频会按预设自动截好存相册。不需要连相机。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 56)
    }

    private var tetherState: some View {
        VStack(spacing: 12) {
            Image(systemName: "bolt.horizontal.circle")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Color.fuji)
            Text("联机拍摄模式")
                .font(.subheadline.weight(.semibold))
            Text("相机在 TETHER 模式下不把自己当存储卡，所以这里没有可浏览的照片。\n\n去「拍摄」页用快门按钮直接拍，拍完自动生成 Live 图；想看卡里的旧照片，把相机切成 USB CARD READER 再连一次。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }

    private var loadingState: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text("正在读取存储卡…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 96)
    }
}
