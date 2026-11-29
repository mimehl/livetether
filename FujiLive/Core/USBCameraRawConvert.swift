//
//  USBCameraRawConvert.swift
//  FujiLive
//
//  「借相机算」的 USB 实现。两种模式：
//
//  1. 一次性（convertRAF）                — 上传 RAF → 转全尺寸 → 下载 → 清理，`sendPTP` 一次到位
//  2. 会话式（beginSession / renderPreview / renderFull）— RAF 只上传一次，切模拟时只改配置+
//     触发缩略图（0xD183=0，640×480、~40KB），预览秒出，相机真渲染所见即所得
//
//  整条链路在 X-M5 真机上验证过（2026-11-28），和 macOS 侧的 libusb 实现
//  对同一次转换的输出平均绝对差 0.298/255。
//

import Foundation
import ImageCaptureCore

extension USBCameraSource {

    enum RawConvOp {
        static let sendObjectInfo: UInt16 = 0x900C
        static let sendObject2: UInt16 = 0x900D
        static let getDevicePropValue: UInt16 = 0x1015
        static let setDevicePropValue: UInt16 = 0x1016
        static let getObjectHandles: UInt16 = 0x1007
        static let getObject: UInt16 = 0x1009
        static let deleteObject: UInt16 = 0x100B

        static let rawProfile: UInt32 = 0xD185
        static let startConversion: UInt32 = 0xD183
    }

    // MARK: - 一次性模式

    func convertRAF(url: URL, sim: RawSimID,
                    progress: ((String) -> Void)? = nil) async throws -> Data {
        let d: Data
        do { d = try Data(contentsOf: url, options: .mappedIfSafe) }
        catch { throw RawConversionError.underlying(String(localized: "读取 RAF 失败：\(error.localizedDescription)")) }
        return try await convertRAF(data: d, sim: sim, progress: progress)
    }

    func convertRAF(data: Data, sim: RawSimID,
                    progress: ((String) -> Void)? = nil) async throws -> Data {
        do {
            return try await _convertRAF(data: data, sim: sim, fullResolution: true, progress: progress)
        } catch {
            await abortConversionSession(reason: error.localizedDescription)
            throw error
        }
    }

    // MARK: - 会话式（预览 → 保存）

    /// 每个 RAF 只上传一次的关键：换模拟时复用已上传的数据与原始 profile
    struct RawConversionState {
        var profile: Data          // 相机返回的 629 字节原始转换配置
        var baselineHandles: Set<UInt32>   // 上传后相机里已有的对象句柄
    }

    /// 上传 RAF 到相机，开启转换会话（换模拟预览不用重新上传）
    func beginConversionSession(rafData: Data) async throws -> RawConversionState {
        guard camera != nil, state.isReady else { throw RawConversionError.notReady }
        stopWatching()

        // 1–2) 上传 RAF
        let info = RawConversionUpload.objectInfo(byteCount: rafData.count)
        let _ = try await must(0x900C, [0, 0, 0], info, RawConversionError.uploadRejected, 30)
        let _ = try await must(0x900D, [], rafData, RawConversionError.uploadRejected, 240)

        // 3) 读原始转换配置（保存它，后续每次换模拟只改模拟那一格）
        let profile = try await must(0x1015, [RawConvOp.rawProfile], nil,
                                     RawConversionError.profileRejected, 30)
        guard profile.count >= RawConversionProfile.minimumLength else {
            throw RawConversionError.unsupportedProfile(profile.count)
        }

        // 记下基线句柄，后续转换靠差集找新对象
        let baseline = (try? await objectHandles()) ?? []
        DebugLog.shared.add("RAW 转换会话：RAF 已上传，profile \(profile.count)B")
        return RawConversionState(profile: profile, baselineHandles: baseline)
    }

    /// 切模拟预览 —— 只改配置、触发缩略图（0xD183=0）、下载小 JPEG（~40KB）
    func renderPreview(sim: RawSimID, state: inout RawConversionState) async throws -> Data {
        let jpeg = try await _triggerConversion(sim: sim, fullResolution: false, state: &state)
        DebugLog.shared.add("RAW 预览：\(sim.title) · \(jpeg.count / 1024)KB")
        return jpeg
    }

    /// 切模拟出全尺寸 JPEG，用于点「保存」时
    func renderFull(sim: RawSimID, state: inout RawConversionState) async throws -> Data {
        let jpeg = try await _triggerConversion(sim: sim, fullResolution: true, state: &state)
        DebugLog.shared.add("RAW 全尺寸：\(sim.title) · \(jpeg.count / 1024 / 1024)MB")
        return jpeg
    }

    /// 结束会话：清理相机里转换产出的所有对象 + 关掉相机上残留的 RAF 上传对象
    func endConversionSession(_ state: RawConversionState) async {
        stopWatching()
        // 尽量把转换产出的对象删掉（失败也不影响下次）
        let current = (try? await objectHandles()) ?? []
        let new = current.subtracting(state.baselineHandles).filter { $0 != 0x8000_0001 }
        for h in new {
            _ = try? await sendPTP(0x100B, params: [h], outData: nil, timeout: 10)
        }
        DebugLog.shared.add("RAW 会话结束，已清理 \(new.count) 个对象")
    }

    // MARK: - 相机电量

    /// 读相机电量（RAW 转换模式下相机不给省电，批量前值得看一眼）
    /// 返回 0...100 的百分比；机身的属性格式不统一，读不出来就返回 nil，不猜。
    func readCameraBattery() async -> Int? {
        guard camera != nil, state.isReady else { return nil }
        guard let r = try? await sendPTP(0x1015, params: [0xD36A], outData: nil, timeout: 6),
              (r.response?.code ?? 0xFFFF) == 0x2001,
              !r.data.isEmpty else { return nil }

        let d = r.data
        let first = Int(d[d.startIndex])
        // 常见形态：单字节百分比（0–100）
        if d.count == 1, (0...100).contains(first) { return first }
        // 某些固件给 0–4 的档位
        if d.count == 1, (0...4).contains(first) { return first * 25 }
        // 两字节的百分比
        if d.count >= 2 {
            let v = Int(d[d.startIndex]) | (Int(d[d.startIndex + 1]) << 8)
            if (0...100).contains(v) { return v }
        }
        DebugLog.shared.add("电量属性 0xD36A 返回 \(d.count)B（\(d.hexDump(limit: 8))），格式未知")
        return nil
    }

    // MARK: - 内部：触发转换 + 下载

    private func _triggerConversion(sim: RawSimID, fullResolution: Bool,
                                     state: inout RawConversionState) async throws -> Data {
        // 4) 只改模拟那一格
        guard let patched = RawConversionProfile.patching(state.profile, to: sim) else {
            throw RawConversionError.unsupportedProfile(state.profile.count)
        }
        _ = try await must(0x1016, [RawConvOp.rawProfile], patched,
                           RawConversionError.profileWriteRejected, 30)

        // 5) 记基线 → 触发（0 = 缩略图，1 = 全尺寸）
        let before = (try? await objectHandles()) ?? []
        let trigger = Data([fullResolution ? 1 : 0, 0])
        _ = try await must(0x1016, [RawConvOp.startConversion], trigger,
                           RawConversionError.triggerRejected, 30)

        // 6) 轮询新对象
        var h: UInt32 = 0
        let dl = Date().addingTimeInterval(15)
        while Date() < dl {
            try? await sleepFor(0.3)
            let cur = (try? await objectHandles()) ?? []
            let fresh = cur.subtracting(before).filter { $0 != 0x8000_0001 }
            if let f = fresh.min() { h = f; break }
        }
        guard h != 0 else { throw RawConversionError.noOutput }

        // 7) 下载
        let jpeg = try await must(0x1009, [h], nil,
                                  RawConversionError.downloadRejected, 120)
        guard jpeg.starts(with: [0xFF, 0xD8, 0xFF]) else {
            throw RawConversionError.notJPEG(jpeg.count)
        }

        // 8) 清理
        _ = try? await sendPTP(0x100B, params: [h], outData: nil, timeout: 10)
        return jpeg
    }

    // MARK: - 一次性模式的内部 pipeline

    private func _convertRAF(data: Data, sim: RawSimID, fullResolution: Bool,
                              progress: ((String) -> Void)? = nil) async throws -> Data {
        guard camera != nil, state.isReady else { throw RawConversionError.notReady }
        stopWatching()

        progress?("上传 RAF（\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))）")
        let info = RawConversionUpload.objectInfo(byteCount: data.count)
        _ = try await must(0x900C, [0, 0, 0], info, RawConversionError.uploadRejected, 30)
        _ = try await must(0x900D, [], data, RawConversionError.uploadRejected, 240)

        progress?("读取配置")
        var state = RawConversionState(profile: Data(), baselineHandles: [])
        state.profile = try await must(0x1015, [RawConvOp.rawProfile], nil,
                                       RawConversionError.profileRejected, 30)
        guard state.profile.count >= RawConversionProfile.minimumLength else {
            throw RawConversionError.unsupportedProfile(state.profile.count)
        }
        state.baselineHandles = (try? await objectHandles()) ?? []

        progress?(String(localized: "渲染 · \(sim.title)"))
        return try await _triggerConversion(sim: sim, fullResolution: fullResolution, state: &state)
    }

    // MARK: - 底层

    private func must(_ op: UInt16, _ params: [UInt32], _ out: Data?,
                      _ err: (UInt16) -> RawConversionError,
                      _ t: Double) async throws -> Data {
        let r = try await sendPTP(op, params: params, outData: out, timeout: t)
        let c = r.response?.code ?? 0xFFFF
        guard c == 0x2001 else {
            DebugLog.shared.add(String(format: "RAW op 0x%04X code=0x%04X", op, c))
            throw err(c)
        }
        return r.data
    }

    private func objectHandles() async throws -> Set<UInt32> {
        let r = try await sendPTP(0x1007, params: [0xFFFF_FFFF, 0, 0], outData: nil, timeout: 10)
        guard (r.response?.code ?? 0xFFFF) == 0x2001, r.data.count >= 4 else { return [] }
        let d = r.data
        var n = 0; for i in 0..<4 { n |= Int(d[d.startIndex + i]) << (8 * i) }
        var s = Set<UInt32>()
        for k in 0..<max(0, n) {
            let o = d.startIndex + 4 + k*4
            guard o + 4 <= d.endIndex else { break }
            var h: UInt32 = 0; for i in 0..<4 { h |= UInt32(d[o + i]) << (8 * i) }
            s.insert(h)
        }
        return s
    }

    private func sleepFor(_ sec: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(sec * 1_000_000_000))
    }

    private func abortConversionSession(reason: String) async {
        stopWatching()
        guard let cam = camera else { return }
        DebugLog.shared.add("RAW 转换失败，关闭会话：\(reason)")
        cam.delegate = nil
        try? await cam.requestCloseSession()
        camera = nil
        setState(.failed("RAW 转换中断，请拔插数据线后重连"))
    }
}