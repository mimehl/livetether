//
//  FujiLiveApp.swift
//  FujiLive
//
//  富士相机 → iPhone 直出 Live 图
//

import SwiftUI

@main
struct FujiLiveApp: App {
    init() {
        DebugLog.shared.beginSession()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .tint(Color.fuji)
        }
    }
}
