//
//  DebugLog.swift
//  FujiLive
//
//  富士的 Wi-Fi 协议是逆向出来的，不同机身固件存在差异。
//  所以把每一帧收发都记录下来，调试面板里能直接看到十六进制，
//  换机型时改协议常量有据可依。
//
//  注意：这个类是跨线程被调用的（socket 回调在后台队列），
//  所以不能加 @MainActor，内部用串行队列保护，最终在主线程发布。
//

import Foundation
import Combine
import UIKit

final class DebugLog: ObservableObject, @unchecked Sendable {

    static let shared = DebugLog()

    @Published private(set) var lines: [String] = []

    private let queue = DispatchQueue(label: "com.fujilive.debuglog")
    private var storage: [String] = []
    private var lastThrottledKey: String = ""
    private var lastThrottledAt: Date = .distantPast

    private let maxLines = 600

    /// 日志同时落盘到 App 沙盒的 Documents/fujilive.log，
    /// 目的：真机上出问题时不依赖用户手抄，可以直接从设备把文件拷出来分析。
    static var fileURL: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("fujilive.log")
    }

    private var fileHandle: FileHandle?

    /// 必须串行队列内调用
    private func persist(_ line: String) {
        if fileHandle == nil {
            let url = Self.fileURL
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            fileHandle = try? FileHandle(forWritingTo: url)
            fileHandle?.seekToEndOfFile()
        }
        if let data = (line + "\n").data(using: .utf8) {
            fileHandle?.write(data)
        }
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    /// 逐条记录
    func add(_ message: String) {
        let stamped = "[\(Self.formatter.string(from: Date()))] \(message)"
        print("[FujiLive] \(stamped)")
        queue.async {
            self.persist(stamped)
            self.storage.append(stamped)
            self.trim()
            let snapshot = self.storage
            DispatchQueue.main.async { self.lines = snapshot }
        }
    }

    /// 相同内容 0.4 秒内只记一次，避免状态轮询把日志刷爆
    func addThrottled(_ message: String) {
        queue.async {
            let now = Date()
            if message == self.lastThrottledKey, now.timeIntervalSince(self.lastThrottledAt) < 0.4 {
                return
            }
            self.lastThrottledKey = message
            self.lastThrottledAt = now
            let stamped = "[\(Self.formatter.string(from: Date()))] \(message)"
            self.persist(stamped)
            self.storage.append(stamped)
            self.trim()
            let snapshot = self.storage
            DispatchQueue.main.async { self.lines = snapshot }
        }
    }

    /// 必须串行队列内调用
    private func trim() {
        if storage.count > maxLines {
            storage.removeFirst(storage.count - maxLines)
        }
    }

    /// 启动时打一条分隔线，方便从日志里切出「这一次」的记录
    func beginSession() {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        add(String(localized: "===== 启动 v\(v)(\(b)) · \(UIDevice.current.systemName) \(UIDevice.current.systemVersion) · \(UIDevice.current.model) ====="))
    }

    func clear() {        queue.async {
            self.storage.removeAll()
            self.lastThrottledKey = ""
            DispatchQueue.main.async { self.lines = [] }
        }
    }

    func dump() -> String {
        var result = ""
        queue.sync {
            result = storage.joined(separator: "\n")
        }
        return result
    }
}
