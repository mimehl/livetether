//
//  RootView.swift
//  FujiLive
//

import SwiftUI

struct RootView: View {

    @StateObject private var app = AppState()
    @Environment(\.scenePhase) private var scenePhase

    /// 截图/演示用（仅 DEBUG 构建有效，见 DemoSupport）
    @State private var tab: Int = {
        #if DEBUG
        return DemoSupport.initialTab ?? 0
        #else
        return 0
        #endif
    }()

    var body: some View {
        ZStack {
            TabView(selection: $tab) {
                CaptureView()
                    .tabItem { Label("拍摄", systemImage: "camera.aperture") }
                    .tag(0)

                LibraryView()
                    .tabItem { Label("图库", systemImage: "photo.stack") }
                    .tag(1)

                SettingsView()
                    .tabItem { Label("设置", systemImage: "slider.horizontal.3") }
                    .tag(2)
            }
            .tint(Color.fuji)
            .environmentObject(app)

            if let busy = app.busyText {
                BusyOverlay(text: busy)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: app.busyText)
        .overlay(alignment: .bottom) {
            if let toast = app.toastText {
                ToastView(text: toast)
                    .padding(.bottom, 96)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
                            if app.toastText == toast { app.toastText = nil }
                        }
                    }
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: app.toastText)
        .task {
            // 冷启动自愈：上次是连着相机的就自己去接管（杀进程后相机会重新枚举 USB）
            app.bootstrap()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                // 进后台把取景流关掉：App 被系统杀掉时我们跑不到任何代码，
                // 相机会一直卡在取景态，之后就连不上 / 黑屏了
                app.enterBackground()
            case .active:
                app.becomeActive()
            default:
                break
            }
        }
        .alert("出错了", isPresented: Binding(
            get: { app.errorText != nil },
            set: { if !$0 { app.errorText = nil } }
        )) {
            Button("知道了", role: .cancel) { app.errorText = nil }
        } message: {
            Text(app.errorText ?? "")
        }
    }
}

// MARK: - 组件

struct BusyOverlay: View {
    let text: String

    var body: some View {
        ZStack {
            Color.black.opacity(0.18).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                Text(text)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: .black.opacity(0.15), radius: 20, y: 8)
        }
    }
}

struct ToastView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.footnote.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.black.opacity(0.78), in: Capsule())
    }
}

struct StatusDot: View {
    let color: Color
    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
    }
}
