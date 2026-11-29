//
//  FujiProtocol.swift
//  FujiLive
//
//  富士 X 系列 Wi-Fi（PTP-IP 变种）报文格式。
//
//  线上格式（大端是错的，富士用的小端）：
//      [uint32 总长度（含这 4 字节）][uint16 index][uint16 type][uint32 消息 id][payload...]
//
//  - index = 1：请求（命令）
//  - index = 2：分段请求的第二段 / 带数据的响应
//  - index = 3：type = 0x2001 即"执行成功"回执，payload 只有 4 字节的 id
//
//  这套 opcode 来自对 X-T1 / X-T10 世代的逆向（fuji-cam-wifi-tool、ptp-ip）。
//  新款机身（X-T5 / X100VI 等）大体沿用，但握手细节可能有出入，
//  因此所有指令都集中在这里，配一个 HTTP 式的调试面板方便逐条试。
//

import Foundation

/// 富士私有操作码
enum FujiOp: UInt16 {
    case hello              = 0x0000   // 注册设备（首帧）
    case start              = 0x1002   // 开启会话
    case stop               = 0x1003   // 结束会话
    case imageInfoByIndex   = 0x1008   // 按序号取图片元信息
    case thumbnailByIndex   = 0x100A   // 按序号取缩略图
    case shutter            = 0x100E   // 释放快门
    case singlePart         = 0x1015   // 单段请求（状态轮询 / 设置项）
    case twoPart            = 0x1016   // 两段请求
    case fullImage          = 0x101B   // 取全尺寸图片
    case cameraRemote       = 0x101C   // 进入遥控模式
    case startRecord        = 0x9020   // 开始录像
    case stopRecord         = 0x9021   // 停止录像
    case lastImage          = 0x9022   // 取"刚拍的那张"
    case focusPoint         = 0x9026   // 移动对焦点
    case focusUnlock        = 0x9027   // 解除对焦
    case capabilities       = 0x902B   // 读取机身设置项
    case shutterSpeed       = 0x902C   // 快门速度增减
    case aperture           = 0x902D   // 光圈增减
    case exposureComp       = 0x902E   // 曝光补偿增减
    case responseOk         = 0x2001   // 成功回执

    var name: String {
        switch self {
        case .hello:            return "hello"
        case .start:            return "start"
        case .stop:             return "stop"
        case .imageInfoByIndex: return "imageInfoByIndex"
        case .thumbnailByIndex: return "thumbnailByIndex"
        case .shutter:          return "shutter"
        case .singlePart:       return "singlePart"
        case .twoPart:          return "twoPart"
        case .fullImage:        return "fullImage"
        case .cameraRemote:     return "cameraRemote"
        case .startRecord:      return "startRecord"
        case .stopRecord:       return "stopRecord"
        case .lastImage:        return "lastImage"
        case .focusPoint:       return "focusPoint"
        case .focusUnlock:      return "focusUnlock"
        case .capabilities:     return "capabilities"
        case .shutterSpeed:     return "shutterSpeed"
        case .aperture:         return "aperture"
        case .exposureComp:     return "exposureComp"
        case .responseOk:       return "responseOk"
        }
    }
}

/// 一个完整报文（不含长度前缀）
struct PTPIPFrame: Sendable {
    var index: UInt16
    var type: UInt16
    var id: UInt32
    var payload: Data

    init(index: UInt16, type: UInt16, id: UInt32, payload: Data = Data()) {
        self.index = index
        self.type = type
        self.id = id
        self.payload = payload
    }

    /// 从长度前缀之后的 body 解析
    init(body: Data) throws {
        guard body.count >= 8 else {
            throw FujiError.malformedFrame(String(localized: "body 只有 \(body.count) 字节，不足 8"))
        }
        self.index = body.leUInt16(0)
        self.type = body.leUInt16(2)
        self.id = body.leUInt32(4)
        self.payload = body.count > 8 ? body.subdata(in: 8..<body.count) : Data()
    }

    /// body + 4 字节长度前缀，可直接写 socket
    func encoded() -> Data {
        var body = Data(capacity: payload.count + 8)
        body.appendLE(index)
        body.appendLE(type)
        body.appendLE(id)
        body.append(payload)

        var out = Data(capacity: body.count + 4)
        out.appendLE(UInt32(body.count + 4))
        out.append(body)
        return out
    }

    var isSuccessAck: Bool {
        index == 3 && type == FujiOp.responseOk.rawValue
    }

    var debugDescription: String {
        var d = "index=\(index) type=0x\(String(format: "%04x", type)) id=\(id) len=\(payload.count)"
        if payload.count > 0 {
            d += " | \(payload.prefix(48).hexDump(limit: 48))"
        }
        return d
    }
}

extension PTPIPFrame {

    /// 注册报文（hello）。结构与普通报文不同：type 之后先插 16 字节 GUID，再是 id，最后是设备名。
    /// 固定 GUID 取自社区逆向结果，跨机型通用。
    static func hello(deviceName: String, id: UInt32) -> PTPIPFrame {
        let guid: [UInt8] = [
            0xf2, 0xe4, 0x53, 0x8f, 0xad, 0xa5, 0x48, 0x5d,
            0x87, 0xb2, 0x7f, 0x0b, 0xd3, 0xd5, 0xde, 0xd0
        ]
        var body = Data(capacity: 78)
        body.appendLE(UInt16(1))
        body.appendLE(FujiOp.hello.rawValue)
        body.append(contentsOf: guid)      // 16 字节
        body.appendLE(id)                  // 4 字节
        body.append(utf16LEFixedLength(deviceName, byteCount: 54))

        // payload 里已经手工塞了 GUID 与 id，这里用 0 占位，encodedFrame 单独拼
        return PTPIPFrame(index: 1, type: FujiOp.hello.rawValue, id: 0, payload: body)
    }

    /// hello 专用编码：payload 已经包含完整 body，不再额外拼头部
    func encodedHello() -> Data {
        var out = Data(capacity: payload.count + 4)
        out.appendLE(UInt32(payload.count + 4))
        out.append(payload)
        return out
    }
}
