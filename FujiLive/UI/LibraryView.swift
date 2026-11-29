//
//  LibraryView.swift
//  FujiLive
//
//  图库：分段切换「相机胶卷」和「RAW 后期」。
//  RAW 段统一收纳 RAF 原件列表、相册/文件导入、相机换模拟预览。
//

import SwiftUI

struct LibraryView: View {

    @EnvironmentObject private var app: AppState

    private enum Scope: String, CaseIterable {
        case card = "相机卡"
        case video = "视频转 Live"
        case raw = "RAW 后期"
    }

    @State private var scope: Scope = {
        #if DEBUG
        switch DemoSupport.initialScope {
        case "video": return .video
        case "raw":   return .raw
        default:      return .card
        }
        #else
        return .card
        #endif
    }()
    @State private var files: [RAFFile] = []
    @State private var selectedFile: RAFFile?
    @State private var showImporter = false
    @State private var showAlbumPicker = false
    @State private var modelCache: [String: String] = [:]
    @State private var pendingDelete: RAFFile?
    @State private var confirmingClear = false
    @State private var showBatch = false
    @State private var sharingFile: RAFFile?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $scope) {
                    ForEach(Scope.allCases, id: \.self) { s in Text(s.rawValue).tag(s) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                switch scope {
                case .card:  CameraCardView()
                case .video: VideoToLiveView()
                case .raw:   rawSection
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("图库")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                files = RAFStore.recent()
                loadModels()
            }
            .onChange(of: scope) { _, _ in
                files = RAFStore.recent()
                loadModels()
            }
            .sheet(isPresented: $showAlbumPicker) {
                RAWAlbumPicker { items in importRaw(items) }
            }
            .sheet(item: $app.videoSession) { session in
                VideoLiveEditorView(session: session)
            }
            .sheet(item: $sharingFile) { file in
                FileShareSheet(url: file.url)
            }
            .sheet(isPresented: $showBatch) {
                RawBatchConvertView(files: files) {
                    showBatch = false
                    files = RAFStore.recent()
                }
            }
            .alert("删除这张 RAW？", isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            )) {
                Button("删除", role: .destructive) {
                    if let file = pendingDelete {
                        RAFStore.delete(file)
                        pendingDelete = nil
                        files = RAFStore.recent()
                    }
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: {
                Text(pendingDelete?.name ?? "")
            }
            .alert("清空全部 RAW？", isPresented: $confirmingClear) {
                Button("清空", role: .destructive) {
                    RAFStore.clear()
                    files = RAFStore.recent()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只删 App 里的归档，相册里已经存的成片不受影响。")
            }
        }
    }

    // MARK: - RAW 段

    @ViewBuilder
    private var rawSection: some View {
        if files.isEmpty {
            emptyRAW
        } else {
            rawList
        }
    }

    private var emptyRAW: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "camera.aperture")
                .font(.system(size: 48, weight: .ultraLight))
                .foregroundStyle(.quaternary)
            Text("还没有 RAW 文件")
                .font(.title3.weight(.semibold))
            Text(String(localized: "把机身图像质量设为 RAW，拍摄页选「原图」拍几张；或从相册/文件导入 RAW 原件。\nApp 最多保留最近 \(RAFStore.keepLimit) 张，超出会自动淘汰最旧的。"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)

            HStack(spacing: 12) {
                importButton("相册", icon: "photo.on.rectangle") { showAlbumPicker = true }
                importButton("文件", icon: "folder") { showImporter = true }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.rawImage, .image, .data],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { importFiles(urls) }
            }
            Spacer()
        }
    }

    private var rawList: some View {
        List {
            Section {
                ForEach(files) { file in
                    Button { selectedFile = file } label: { rawFileRow(file) }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                sharingFile = file
                            } label: {
                                Label("导出到文件 / 隔空投送", systemImage: "square.and.arrow.up")
                            }
                            Button(role: .destructive) {
                                pendingDelete = file
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                pendingDelete = file
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                }
            } header: {
                HStack {
                    Text(String(localized: "\(files.count) 张 · \(Self.bytesText(totalBytes))"))
                    Spacer()
                    Menu {
                        Button { showAlbumPicker = true } label: {
                            Label("从相册导入", systemImage: "photo.on.rectangle")
                        }
                        Button { showImporter = true } label: {
                            Label("从文件导入", systemImage: "folder")
                        }
                        if !files.isEmpty {
                            Divider()
                            Button { showBatch = true } label: {
                                Label("批量换模拟", systemImage: "square.stack.3d.up")
                            }
                        }
                        if !files.isEmpty {
                            Divider()
                            Button(role: .destructive) { confirmingClear = true } label: {
                                Label("清空全部 RAW", systemImage: "trash")
                            }
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Color.fuji)
                    }
                }
            } footer: {
                Text("从相册导入只认 RAW 原件（.RAF 等）。相册里存的是 JPEG/HEIC 成片的照片没有原始数据，会被跳过。")
                    .font(.caption2)
            }
        }
        .listStyle(.insetGrouped)
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.rawImage, .image, .data],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { importFiles(urls) }
        }
        .sheet(item: $selectedFile) { file in
            RawConvertView(file: file) { selectedFile = nil; files = RAFStore.recent() }
        }
    }

    private func rawFileRow(_ file: RAFFile) -> some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(.tertiarySystemFill))
                .frame(width: 44, height: 44)
                .overlay {
                    Image(systemName: "camera.aperture")
                        .font(.title3).foregroundStyle(.tertiary)
                }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(file.name).font(.subheadline.weight(.medium))
                    if let rafModel = modelCache[file.id], !rafModel.isEmpty {
                        let mismatch: Bool = {
                            guard let cam = app.currentCameraModel, !cam.isEmpty else { return false }
                            return !rafModel.contains(cam)
                        }()
                        Text(mismatch ? String(localized: "其它机身 · \(rafModel)") : rafModel)
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(mismatch ? .orange : .secondary)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(
                                (mismatch ? Color.orange : Color.gray).opacity(0.12),
                                in: Capsule()
                            )
                    }
                }
                Text("\(file.sizeText) · \(timeText(file.at))")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    private func importButton(_ title: String, icon: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.title2)
                Text(title).font(.caption.weight(.medium))
            }
            .frame(width: 80, height: 80)
            .background(.regularMaterial,
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 导入

    /// 自定义 RAW 相册选择器的回调：把选中的 RAW 原件落盘归档。
    private func importRaw(_ items: [(data: Data, name: String)]) {
        var ok = 0
        var failed = 0
        for item in items {
            guard RAWPreview.isRawName(item.name) || RAWPreview.isRAF(item.data) else {
                failed += 1
                continue
            }
            if (try? RAFStore.archive(item.data, name: item.name)) != nil { ok += 1 } else { failed += 1 }
        }
        files = RAFStore.recent()
        loadModels()
        if ok > 0 {
            toast(failed > 0 ? String(localized: "已导入 \(ok) 张 RAW，\(failed) 张跳过") : String(localized: "已导入 \(ok) 张 RAW"))
        } else {
            toast(String(localized: "没有导入成功（\(failed) 张不是可用的 RAW）"))
        }
    }

    private func toast(_ text: String) {
        app.toastText = text
        DebugLog.shared.add("[图库] \(text)")
    }

    private func importFiles(_ urls: [URL]) {
        var ok = 0
        var skipped = 0
        for url in urls {
            guard url.startAccessingSecurityScopedResource() else { skipped += 1; continue }
            defer { url.stopAccessingSecurityScopedResource() }
            let name = url.lastPathComponent
            guard RAWPreview.isRawName(name), let data = try? Data(contentsOf: url) else {
                skipped += 1; continue
            }
            if (try? RAFStore.archive(data, name: name)) != nil { ok += 1 } else { skipped += 1 }
        }
        files = RAFStore.recent()
        loadModels()
        if ok > 0 {
            toast(skipped > 0 ? String(localized: "已导入 \(ok) 张，\(skipped) 个文件跳过（不是 RAW）") : String(localized: "已导入 \(ok) 张 RAW"))
        } else if skipped > 0 {
            toast(String(localized: "没有导入：\(skipped) 个文件不是 RAW"))
        }
    }

    private var totalBytes: Int64 { RAFStore.totalBytes() }

    private static func bytesText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func timeText(_ date: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"; return f.string(from: date)
    }

    /// 后台预读每张 RAF 的拍摄机型（只读内嵌 JPEG 的 EXIF，不解马赛克）
    private func loadModels() {
        let current = files
        Task.detached(priority: .utility) {
            for file in current {
                if Task.isCancelled { return }
                guard let model = RAWPreview.cameraModel(from: file.url) else { continue }
                await MainActor.run {
                    if self.modelCache[file.id] == nil {
                        self.modelCache[file.id] = model
                    }
                }
            }
        }
    }
}