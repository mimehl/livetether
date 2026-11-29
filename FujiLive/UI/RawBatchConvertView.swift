//
//  RawBatchConvertView.swift
//  FujiLive
//
//  批量换模拟：一次选一批 RAF，统一按一种模拟交给相机重出。
//
//  串行执行（相机一次只能转一张），每张：上传 → 改配置 → 全尺寸转换 → 下载 → 存相册。
//  单张失败不中断整批，失败清单最后统一汇报。
//

import SwiftUI

struct RawBatchConvertView: View {

    let files: [RAFFile]
    let onDone: () -> Void

    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var selected: Set<String>
    @State private var sim: RawSimID = .provia
    @State private var running = false
    @State private var done = 0
    @State private var total = 0
    @State private var failures: [String] = []
    @State private var finished = false
    @State private var showLowBattery = false

    init(files: [RAFFile], onDone: @escaping () -> Void) {
        self.files = files
        self.onDone = onDone
        _selected = State(initialValue: Set(files.map(\.id)))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(files) { file in
                        Button {
                            guard !running else { return }
                            if selected.contains(file.id) { selected.remove(file.id) }
                            else { selected.insert(file.id) }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: selected.contains(file.id)
                                      ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected.contains(file.id) ? Color.fuji : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(file.name).font(.subheadline)
                                        .lineLimit(1)
                                    Text(file.sizeText)
                                        .font(.caption2).foregroundStyle(.tertiary)
                                }
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    HStack {
                        Text(String(localized: "已选 \(selected.count)/\(files.count) 张"))
                        Spacer()
                        Button(selected.count == files.count ? "全不选" : "全选") {
                            selected = selected.count == files.count ? [] : Set(files.map(\.id))
                        }
                        .font(.footnote)
                        .disabled(running)
                    }
                }

                Section {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], spacing: 8) {
                        ForEach(RawSimID.cameraSupported) { candidate in
                            Button {
                                guard !running else { return }
                                sim = candidate
                            } label: {
                                Text(candidate.title)
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1).minimumScaleFactor(0.7)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(sim == candidate ? Color.fuji : Color(.tertiarySystemFill))
                                    )
                                    .foregroundStyle(sim == candidate ? .white : .primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text("统一使用")
                }

                if running || finished {
                    Section {
                        if running {
                            ProgressView(value: Double(done), total: Double(max(1, total)))
                            Text(String(localized: "\(done)/\(total) · 相机正在逐张渲染"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if finished {
                            Text(failures.isEmpty
                                 ? "全部完成，已存到相册。"
                                 : String(localized: "完成 \(done) 张，失败 \(failures.count) 张"))
                                .font(.subheadline)
                                .foregroundStyle(failures.isEmpty ? .green : .orange)
                            ForEach(failures.prefix(5), id: \.self) { line in
                                Text(line).font(.caption).foregroundStyle(.red)
                            }
                        }
                    } header: {
                        Text("进度")
                    }
                }
            }
            .navigationTitle("批量换模拟")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(running ? "转换中…" : "关闭") {
                        if !running { dismiss(); onDone() }
                    }
                    .disabled(running)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("开始转换") { start() }
                        .fontWeight(.semibold)
                        .disabled(running || selected.isEmpty || !app.usbLinkState.isReady)
                }
            }
            .interactiveDismissDisabled(running)
            .alert("相机电量偏低", isPresented: $showLowBattery) {
                Button("继续转换") { start() }
                Button("取消", role: .cancel) {}
            } message: {
                Text(String(localized: "当前电量 \(app.cameraBattery ?? 0)%。RAW 转换模式下相机会持续耗电，批量中途断电可能让相机卡住，建议先充电。"))
            }
        }
    }

    private func start() {
        // 低电量先拦一次（用户确认后仍可继续）
        if !running, !finished, let battery = app.cameraBattery, battery < 25 {
            showLowBattery = true
            return
        }
        let targets = files.filter { selected.contains($0.id) }
        guard !targets.isEmpty else { return }
        running = true
        finished = false
        failures = []
        done = 0
        total = targets.count

        Task {
            let fails = await app.convertRAFsWithCamera(targets, sim: sim) { index, count in
                done = index
                total = count
            }
            await MainActor.run {
                done = targets.count
                failures = fails
                running = false
                finished = true
                if fails.isEmpty { onDone() }
            }
        }
    }
}