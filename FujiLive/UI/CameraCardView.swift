//
//  CameraCardView.swift
//  FujiLive
//
//  读卡器模式：把相机卡里的素材原样导入手机相册。
//
//  这里不做任何"加工"——JPEG 原图存入、视频原样存入、RAF 原件归档并尝试存相册。
//  需要「相机照片合成 Live 图」的，去拍摄页；需要「换胶片模拟」的，去 RAW 后期。
//  每个入口只做一件事，操作逻辑才不拧巴。
//

import SwiftUI

struct CameraCardView: View {

    @EnvironmentObject private var app: AppState

    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var importing = false
    @State private var lastFailures: [String] = []
    @State private var showFailures = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    var body: some View {
        Group {
            if !app.isConnected {
                emptyState
            } else if app.assets.isEmpty {
                emptyState
            } else {
                grid
            }
        }
        .background(Color(.systemGroupedBackground))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !app.assets.isEmpty {
                    Button(selecting ? "完成" : "选择") {
                        selecting.toggle()
                        if !selecting { selected.removeAll() }
                    }
                    .disabled(importing)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                importBar
            }
        }
        .alert(String(localized: "有 \(lastFailures.count) 个导入失败"), isPresented: $showFailures) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(lastFailures.prefix(3).joined(separator: "\n"))
        }
    }

    // MARK: - 网格

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(app.assets) { cell in
                    cellView(cell)
                }
            }
            .padding(12)
        }
        .refreshable { app.refreshGallery() }
    }

    private func cellView(_ cell: AssetCell) -> some View {
        let isSelected = selected.contains(cell.id)
        return Button {
            if selecting {
                if isSelected { selected.remove(cell.id) } else { selected.insert(cell.id) }
            } else if cell.isVideo {
                app.openVideoEditor(id: cell.id)
            } else {
                // 非选择模式：点单个照片直接导入
                importNow([cell])
            }
        } label: {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))

                if let thumb = cell.thumbnail {
                    Image(uiImage: thumb)
                        .resizable().scaledToFill()
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: cell.thumbnailFailed ? "exclamationmark.triangle" : "photo")
                            .font(.system(size: 18, weight: .light))
                        Text(cell.formatText).font(.caption2)
                    }
                    .foregroundStyle(.tertiary)
                }

                if cell.isVideo {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.white, .black.opacity(0.35))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                // 类型角标
                VStack {
                    HStack {
                        Text(cell.isVideo ? "VIDEO" : (cell.isRaw ? "RAW" : "PHOTO"))
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(Color.black.opacity(0.55), in: Capsule())
                        Spacer()
                        if selecting {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 18))
                                .foregroundStyle(isSelected ? Color.fuji : .white.opacity(0.9))
                                .shadow(radius: 1)
                        }
                    }
                    Spacer()
                }
                .padding(5)

                if cell.isConverting {
                    Color.black.opacity(0.35)
                    ProgressView().tint(.white)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(importing || app.isBusy)
    }

    // MARK: - 底部导入条

    private var importBar: some View {
        HStack(spacing: 12) {
            Button(selected.count == app.assets.count ? "全不选" : "全选") {
                selected = selected.count == app.assets.count ? [] : Set(app.assets.map(\.id))
            }
            .font(.subheadline)

            Spacer()

            Button {
                let cells = app.assets.filter { selected.contains($0.id) }
                importNow(cells)
            } label: {
                HStack(spacing: 6) {
                    if importing { ProgressView().tint(.white) }
                    Text(importing ? "导入中…" : String(localized: "导入 \(selected.count) 个到相册"))
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 16).padding(.vertical, 11)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(selected.isEmpty ? Color.gray.opacity(0.4) : Color.fuji)
                )
                .foregroundStyle(.white)
            }
            .disabled(importing || selected.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: - 空态

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "cable.connector.slash")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(.tertiary)
            Text(app.isConnected ? "卡里没有可导入的素材" : "还没连上相机")
                .font(.headline)
            Text(app.isConnected
                 ? "把相机 USB 模式设为 USB CARD READER 后重新连接。"
                 : "用数据线连上相机，USB 模式选「USB CARD READER」，然后在「拍摄」页连接。")
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if !app.isConnected {
                Button("去连接") { app.connect() }
                    .buttonStyle(.borderedProminent).tint(Color.fuji)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 导入

    private func importNow(_ cells: [AssetCell]) {
        guard !cells.isEmpty else { return }
        importing = true
        Task {
            let failures = await app.importCardAssets(cells)
            await MainActor.run {
                importing = false
                selected.removeAll()
                selecting = false
                lastFailures = failures
                if !failures.isEmpty { showFailures = true }
            }
        }
    }
}