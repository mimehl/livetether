//
//  FujiCameraClient.swift
//  FujiLive
//
//  富士相机应用层客户端：握手、遥控拍、按序号取图。
//
//  ── 握手序列（对照 fuji-cam-wifi-tool 的 init_control_connection）──
//   1. hello            0x0000  注册本机（机身屏幕上会出现"是否连接"提示）
//   2. start            0x1002  payload 01 00 00 00
//   3. twoPart          0x1016  01 df 00 00  →  05 00
//   4. singlePart       0x1015  24 df 00 00   （0x24 = 遥控模式；0x21 取图 / 0x22 浏览 / 0x31 地理）
//   5. twoPart          0x1016  24 df 00 00  →  ff 00 02 00
//   6. capabilities     0x902B  读机身设置项
//   7. cameraRemote     0x101C  9 个 0 字节，正式进入遥控
//
//  ── 取图 ──
//   imageInfoByIndex 0x1008   payload = 序号(uint32)
//       → 响应 payload 偏移 8 处是 objectID（逆向得出的固定位置）
//   fullImage        0x101B   payload = 序号(uint32) + 0(uint32) + objectID(uint32)
//       → 响应的 payload 就是 JPEG 原始字节
//
//  ⚠️ 这套协议在 X-T1 / X-T10 / X-T2 世代验证充分；
//      X-T5 / X100VI 等新机身可能对握手细节有改动。
//      调试面板里能看到逐帧十六进制，必要时改这里的常量即可。
//

import Foundation
import Combine

@MainActor
final class FujiCameraClient: ObservableObject {

    enum State: Equatable {
        case idle
        case connecting
        case handshaking(String)
        case ready
        case failed(String)

        var label: String {
            switch self {
            case .idle:               return "未连接"
            case .connecting:         return "连接中…"
            case .handshaking(let s): return String(localized: "握手：\(s)")
            case .ready:              return "已连接"
            case .failed(let s):      return String(localized: "连接失败：\(s)")
            }
        }

        var isBusy: Bool {
            switch self {
            case .connecting, .handshaking: return true
            default: return false
            }
        }

        var isReady: Bool { self == .ready }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var cameraInfo: String = ""

    private var connection: PTPIPConnection?
    private var nextID: UInt32 = 1

    private func makeID() -> UInt32 {
        nextID += 1
        return nextID
    }

    var isConnected: Bool { state.isReady }

    // MARK: - 连接

    func connect(host: String, deviceName: String, port: UInt16 = 55740) async {
        guard !state.isBusy else { return }
        disconnect()

        state = .connecting
        let conn = PTPIPConnection()
        connection = conn
        currentHost = host
        currentPort = port

        do {
            // SDK 手册 p86：相机掉线不会主动通知，只能从后续通信错误里发现。
            // socket 一断就把状态落到 failed，AppState 才会走自动重连。
            try await conn.connect(host: host, port: port, timeout: 8,
                                   onFailure: { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, self.state.isReady || self.state.isBusy else { return }
                    self.connection?.clearFailureHandler()
                    self.connection?.close()
                    self.connection = nil
                    self.state = .failed(String(localized: "连接中断：\(error.localizedDescription)"))
                    DebugLog.shared.add("Wi-Fi 连接中断：\(error.localizedDescription)")
                }
            })
            state = .handshaking("hello")
            try await handshake(conn: conn, host: host, deviceName: deviceName)
            state = .ready
            DebugLog.shared.add("Wi-Fi 已就绪 \(host):\(port) · \(cameraInfo)")
        } catch {
            conn.clearFailureHandler()
            conn.close()
            connection = nil
            state = .failed(error.localizedDescription)
            DebugLog.shared.add("连接失败 \(host):\(port)：\(error.localizedDescription)")
        }
    }

    /// 最近一次连接的目标，给错误文案用（不再写死 192.168.0.1）。
    private(set) var currentHost: String = ""
    private(set) var currentPort: UInt16 = 55740

    func disconnect() {
        connection?.clearFailureHandler()
        connection?.close()
        connection = nil
        nextID = 1
        cameraInfo = ""
        state = .idle
    }

    private func handshake(conn: PTPIPConnection, host: String, deviceName: String) async throws {
        // 1. hello
        DebugLog.shared.add("握手 1/7 hello  device=\"\(deviceName)\"")
        try await conn.sendHello(.hello(deviceName: deviceName, id: 0xC0A87802))
        let helloReply = try await readFrame(conn, timeout: 8, step: "hello")
        if helloReply.payload.count >= 4, helloReply.payload.leUInt32(0) == 0x0000_2019 {
            throw FujiError.registrationRejected
        }
        if helloReply.isSuccessAck {
            cameraInfo = "registration ok"
        }

        // 2. start session
        state = .handshaking("start")
        DebugLog.shared.add("握手 2/7 start")
        let startID = makeID()
        try await conn.send(PTPIPFrame(index: 1, type: FujiOp.start.rawValue, id: startID,
                                       payload: Data([0x01, 0x00, 0x00, 0x00])))
        try await expectAck(conn, id: startID, step: "start")

        // 3. two-part 01 df 00 00 → 05 00
        state = .handshaking("setMode 1")
        DebugLog.shared.add("握手 3/7 setMode1")
        let mode1ID = makeID()
        try await conn.send(PTPIPFrame(index: 1, type: FujiOp.twoPart.rawValue, id: mode1ID,
                                       payload: Data([0x01, 0xdf, 0x00, 0x00])))
        try await conn.send(PTPIPFrame(index: 2, type: FujiOp.twoPart.rawValue, id: mode1ID,
                                       payload: Data([0x05, 0x00])))
        try await expectAck(conn, id: mode1ID, step: "setMode1")

        // 4. single-part 24 df 00 00 → 进遥控模式，会推两条响应
        state = .handshaking("remote mode")
        DebugLog.shared.add("握手 4/7 singlePart 24 df")
        let mode2ID = makeID()
        try await conn.send(PTPIPFrame(index: 1, type: FujiOp.singlePart.rawValue, id: mode2ID,
                                       payload: Data([0x24, 0xdf, 0x00, 0x00])))
        let settings = try await readFrame(conn, timeout: 8, step: "remote mode 响应 1")
        cameraInfo = String(localized: "设置项 \(settings.payload.count) 字节")
        _ = try await readFrame(conn, timeout: 8, step: "remote mode 响应 2")

        // 5. two-part 24 df 00 00 → ff 00 02 00
        state = .handshaking("confirm mode")
        DebugLog.shared.add("握手 5/7 confirmMode")
        let mode3ID = makeID()
        try await conn.send(PTPIPFrame(index: 1, type: FujiOp.twoPart.rawValue, id: mode3ID,
                                       payload: Data([0x24, 0xdf, 0x00, 0x00])))
        try await conn.send(PTPIPFrame(index: 2, type: FujiOp.twoPart.rawValue, id: mode3ID,
                                       payload: Data([0xff, 0x00, 0x02, 0x00])))
        try await expectAck(conn, id: mode3ID, step: "confirmMode")

        // 6. capabilities
        state = .handshaking("capabilities")
        DebugLog.shared.add("握手 6/7 capabilities")
        let capsID = makeID()
        try await conn.send(PTPIPFrame(index: 1, type: FujiOp.capabilities.rawValue, id: capsID))
        let caps = try await readFrame(conn, timeout: 8, step: "capabilities")
        cameraInfo = String(localized: "能力表 \(caps.payload.count) 字节")
        _ = try await readFrame(conn, timeout: 8, step: "capabilities 追加")

        // 7. camera remote
        state = .handshaking("cameraRemote")
        DebugLog.shared.add("握手 7/7 cameraRemote")
        let remoteID = makeID()
        try await conn.send(PTPIPFrame(index: 1, type: FujiOp.cameraRemote.rawValue, id: remoteID,
                                       payload: Data(repeating: 0x00, count: 9)))
        try await expectAck(conn, id: remoteID, step: "cameraRemote")

        DebugLog.shared.add("握手完成，\(host) 进入遥控模式")
    }

    // MARK: - 拍摄

    /// 释放快门，返回相机给回的「刚拍那张」的缩略图（可选）
    @discardableResult
    func triggerShutter() async throws -> Data? {
        guard let conn = connection else { throw FujiError.notConnected }

        let shutterID = makeID()
        try await conn.send(PTPIPFrame(index: 1, type: FujiOp.shutter.rawValue, id: shutterID,
                                       payload: Data(repeating: 0x00, count: 8)))
        try await expectAck(conn, id: shutterID, step: "shutter")

        // 机身会把刚拍的缩略图推上来；拿不到不算失败
        let lastID = makeID()
        try await conn.send(PTPIPFrame(index: 1, type: FujiOp.lastImage.rawValue, id: lastID))
        let frame = try await readFrame(conn, timeout: 10, step: "lastImage")
        if looksLikeJPEG(frame.payload) {
            return frame.payload
        }
        return nil
    }

    // MARK: - 取图

    struct ImageInfo {
        let index: Int
        let objectID: UInt32
    }

    /// 查询某个序号的图片信息，拿到 objectID
    func imageInfo(index: Int) async throws -> ImageInfo {
        guard let conn = connection else { throw FujiError.notConnected }

        let messageID = makeID()
        var payload = Data()
        payload.appendLE(UInt32(index))
        try await conn.send(PTPIPFrame(index: 1, type: FujiOp.imageInfoByIndex.rawValue,
                                       id: messageID, payload: payload))

        let frame = try await readDataResponse(conn, matchingID: messageID, step: "imageInfo(\(index))")
        let objectID = frame.leUInt32(8)
        guard objectID != 0 else {
            throw FujiError.malformedFrame(String(localized: "序号 \(index) 的 objectID 解析为 0，可能是新固件改了字段位置"))
        }
        return ImageInfo(index: index, objectID: objectID)
    }

    /// 按序号下载全尺寸 JPEG
    func downloadImage(index: Int) async throws -> Data {
        let info = try await imageInfo(index: index)
        return try await downloadImage(objectID: info.objectID, index: index)
    }

    func downloadImage(objectID: UInt32, index: Int) async throws -> Data {
        guard let conn = connection else { throw FujiError.notConnected }

        let messageID = makeID()
        var payload = Data()
        payload.appendLE(UInt32(index))
        payload.appendLE(UInt32(0))
        payload.appendLE(objectID)
        try await conn.send(PTPIPFrame(index: 1, type: FujiOp.fullImage.rawValue,
                                       id: messageID, payload: payload))

        let data = try await readDataResponse(conn, matchingID: messageID, step: "fullImage(\(index))",
                                              timeout: 45)
        guard looksLikeJPEG(data) || looksLikeHEIF(data) else {
            throw FujiError.imageDecodeFailed
        }
        return data
    }

    /// 按序号取缩略图（用于胶片条）
    func thumbnail(index: Int) async throws -> Data {
        guard let conn = connection else { throw FujiError.notConnected }

        let messageID = makeID()
        var payload = Data()
        payload.appendLE(UInt32(index))
        try await conn.send(PTPIPFrame(index: 1, type: FujiOp.thumbnailByIndex.rawValue,
                                       id: messageID, payload: payload))

        let data = try await readDataResponse(conn, matchingID: messageID, step: "thumbnail(\(index))", timeout: 15)
        guard data.count > 0 else { throw FujiError.malformedFrame("缩略图为空") }
        return data
    }

    // MARK: - 底层读

    private func readFrame(_ conn: PTPIPConnection, timeout: Double, step: String) async throws -> PTPIPFrame {
        try await withThrowingTaskGroup(of: PTPIPFrame.self) { group in
            group.addTask { try await conn.readFrame() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw FujiError.handshakeStep(step, String(localized: "等待相机响应超时（\(Int(timeout))s）"))
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw FujiError.cancelled }
            return result
        }
    }

    /// 等一条成功回执；有些固件会先推一条事件帧，所以最多多读一帧
    private func expectAck(_ conn: PTPIPConnection, id: UInt32, step: String) async throws {
        let frame = try await readFrame(conn, timeout: 8, step: step)
        if frame.isSuccessAck, frame.id == id { return }
        if frame.isSuccessAck {
            throw FujiError.handshakeStep(step, String(localized: "回执 id 不匹配（期望 \(id)，收到 \(frame.id)）"))
        }
        // 非回执帧：可能是异步事件，再等一帧
        let second = try await readFrame(conn, timeout: 8, step: step + " 重试")
        guard second.isSuccessAck else {
            throw FujiError.handshakeStep(step, String(localized: "未拿到成功回执，收到 \(second.debugDescription)"))
        }
    }

    /// 读一条「带数据」的响应，返回去掉 8 字节报文头之后的 payload
    private func readDataResponse(_ conn: PTPIPConnection,
                                  matchingID: UInt32,
                                  step: String,
                                  timeout: Double = 20) async throws -> Data {
        for attempt in 0..<4 {
            let frame = try await readFrame(conn, timeout: timeout, step: step)
            if frame.payload.count > 0, frame.index == 2 {
                return frame.payload
            }
            if frame.isSuccessAck, frame.id == matchingID, attempt > 0 {
                return Data()
            }
            DebugLog.shared.add("\(step) 跳过无关帧：\(frame.debugDescription)")
        }
        throw FujiError.handshakeStep(step, "连续 4 帧都没有拿到数据")
    }

    // MARK: - 格式嗅探

    private func looksLikeJPEG(_ data: Data) -> Bool {
        guard data.count > 3 else { return false }
        return data[data.startIndex] == 0xFF && data[data.startIndex + 1] == 0xD8
    }

    private func looksLikeHEIF(_ data: Data) -> Bool {
        guard data.count > 12 else { return false }
        let tag = String(decoding: data[(data.startIndex + 4)..<(data.startIndex + 8)], as: UTF8.self)
        return tag == "ftyp"
    }
}
