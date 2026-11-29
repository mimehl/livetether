//
//  RAWAlbumPicker.swift
//  FujiLive
//
//  只列 RAW 的相册导入界面。
//
//  系统 PHPicker 不能按 RAW 筛选，所以这里自己画网格：
//  扫描相册 → 过滤出有 RAW 资源的照片 → 缩略图九宫格 → 多选 → 导入。
//  只读权限就够；导入时取的是 RAW 原件（不是系统渲染的 JPEG）。
//

import SwiftUI
import Photos

struct RAWAlbumPicker: View {

    /// 导入回调：返回 (数据, 文件名) 数组，由调用方落盘
    let onImport: ([(data: Data, name: String)]) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var assets: [PHAsset] = []
    @State private var thumbs: [String: UIImage] = [:]
    @State private var selected: Set<String> = []
    @State private var loading = true
    @State private var importing = false
    @State private var progress: (done: Int, total: Int) = (0, 0)
    @State private var denied = false
    @State private var failed = 0

    private let columns = [GridItem(.adaptive(minimum: 96), spacing: 4)]

    var body: some View {
        NavigationStack {
            Group {
                if denied {
                    deniedView
                } else if loading {
                    VStack(spacing: 14) {
                        ProgressView()
                        Text("正在扫描相册里的 RAW…")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if assets.isEmpty {
                    emptyView
                } else {
                    grid
                }
            }
            .navigationTitle("导入 RAW")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(importing ? String(localized: "导入中 \(progress.done)/\(progress.total)")
                           : (selected.isEmpty ? "导入" : String(localized: "导入 \(selected.count)"))) {
                        startImport()
                    }
                    .disabled(selected.isEmpty || importing)
                    .fontWeight(.semibold)
                }
            }
            .task { await load() }
        }
    }

    // MARK: - 网格

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(assets, id: \.localIdentifier) { asset in
                    cell(asset)
                }
            }
            .padding(4)
        }
        .overlay(alignment: .top) {
            if importing {
                ProgressView(value: Double(progress.done), total: Double(max(1, progress.total)))
                    .padding()
            }
        }
    }

    private func cell(_ asset: PHAsset) -> some View {
        let id = asset.localIdentifier
        let isOn = selected.contains(id)
        return Button {
            if isOn { selected.remove(id) } else { selected.insert(id) }
        } label: {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let img = thumbs[id] {
                        Image(uiImage: img)
                            .resizable().scaledToFill()
                    } else {
                        Color(.tertiarySystemFill)
                            .overlay(ProgressView().controlSize(.small))
                    }
                }
                .frame(width: 120, height: 120)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(isOn ? Color.fuji : .white.opacity(0.8))
                    .shadow(radius: 2)
                    .padding(5)
            }
        }
        .buttonStyle(.plain)
        .task(id: id) {
            guard thumbs[id] == nil else { return }
            if let img = await RAWAlbumImporter.thumbnail(of: asset, side: 240) {
                await MainActor.run { thumbs[id] = img }
            }
        }
    }

    // MARK: - 空态 / 权限

    private var emptyView: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.aperture").font(.system(size: 44, weight: .ultraLight))
                .foregroundStyle(.quaternary)
            Text("相册里没有 RAW").font(.headline)
            Text("这台 iPhone 的相册里没有找到 RAW 原件。\n用相机拍的 RAW 需要先导入到「照片」里。")
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var deniedView: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock").font(.title).foregroundStyle(.secondary)
            Text("需要相册读取权限").font(.headline)
            Text("到「设置 → FujiLive → 照片」里允许读取，才能找到 RAW 原件。")
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 逻辑

    private func load() async {
        guard await RAWAlbumImporter.requestAccess() else {
            denied = true; loading = false; return
        }
        let found = await RAWAlbumImporter.rawAssets()
        await MainActor.run {
            assets = found
            loading = false
        }
    }

    private func startImport() {
        let targets = assets.filter { selected.contains($0.localIdentifier) }
        guard !targets.isEmpty else { return }
        importing = true
        progress = (0, targets.count)

        Task {
            var imported: [(data: Data, name: String)] = []
            var fails = 0
            for (i, asset) in targets.enumerated() {
                if let got = await RAWAlbumImporter.data(of: asset) {
                    imported.append(got)
                } else {
                    fails += 1
                }
                await MainActor.run { progress = (i + 1, targets.count) }
            }
            await MainActor.run {
                importing = false
                failed = fails
                if !imported.isEmpty {
                    onImport(imported)
                    dismiss()
                }
            }
        }
    }
}