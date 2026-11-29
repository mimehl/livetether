//
//  DebugLogView.swift
//  FujiLive
//

import SwiftUI
import UIKit

struct DebugLogView: View {

    @ObservedObject private var log = DebugLog.shared
    @Environment(\.dismiss) private var dismiss

    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                if log.lines.isEmpty {
                    Text("暂无日志。连接一次相机就能看到逐帧报文。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(log.lines.indices), id: \.self) { index in
                            Text(log.lines[index])
                                .font(.system(size: 10, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(10)
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("调试日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            UIPasteboard.general.string = log.dump()
                            copied = true
                        } label: {
                            Label("复制全部", systemImage: "doc.on.doc")
                        }
                        Button(role: .destructive) {
                            log.clear()
                        } label: {
                            Label("清空", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if copied {
                    Text("已复制")
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.bottom, 20)
                        .transition(.opacity)
                        .onAppear {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
                        }
                }
            }
        }
    }
}
