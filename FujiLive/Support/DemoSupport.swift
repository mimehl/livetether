//
//  DemoSupport.swift
//  FujiLive
//
//  仅 DEBUG 编译：给截图/演示用的启动参数。
//
//  用途：模拟器里没法点击操作相机链路，但 README 需要真实界面截图。
//  通过启动参数直接落到某个 tab / 分段，脚本就能逐屏抓图，不必做 UI 自动化。
//
//  用法（只在 Debug 构建生效，Release 完全不含这段代码）：
//    -demoTab capture|library|settings
//    -demoScope card|video|raw
//
//  这是**展示脚手架**，不参与任何业务逻辑。
//

#if DEBUG
import Foundation

enum DemoSupport {

    private static var args: [String] { ProcessInfo.processInfo.arguments }

    private static func value(after flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static var isActive: Bool {
        args.contains("-demoTab") || args.contains("-demoScope")
    }

    /// 目标 tab：0 拍摄 / 1 图库 / 2 设置
    static var initialTab: Int? {
        switch value(after: "-demoTab") {
        case "capture": return 0
        case "library": return 1
        case "settings": return 2
        default: return nil
        }
    }

    /// 图库分段：card / video / raw
    static var initialScope: String? {
        value(after: "-demoScope")
    }
}
#endif