//
//  DataLE.swift
//  FujiLive
//
//  富士 PTP-IP 报文里所有多字节整数都是小端序（little-endian）。
//  这里集中放读写工具，避免各处手写位移出错。
//

import Foundation

extension Data {

    // MARK: - 写入

    mutating func appendLE(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendLE(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }

    // MARK: - 读取（越界一律返回 0，让上层逻辑可以容错）

    func leUInt16(_ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= count else { return 0 }
        let a = UInt16(self[startIndex + offset])
        let b = UInt16(self[startIndex + offset + 1])
        return a | (b << 8)
    }

    func leUInt32(_ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else { return 0 }
        let b0 = UInt32(self[startIndex + offset])
        let b1 = UInt32(self[startIndex + offset + 1])
        let b2 = UInt32(self[startIndex + offset + 2])
        let b3 = UInt32(self[startIndex + offset + 3])
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }

    func byte(_ offset: Int) -> UInt8? {
        guard offset >= 0, offset < count else { return nil }
        return self[startIndex + offset]
    }

    /// 把 Data 前面的若干字节转成 "01 1b 10 30 ..." 形式的十六进制串，用于调试面板
    func hexDump(limit: Int = 256) -> String {
        let n = Swift.min(count, limit)
        guard n > 0 else { return "<empty>" }
        var out = ""
        out.reserveCapacity(n * 3)
        for i in 0..<n {
            out += String(format: "%02x ", self[startIndex + i])
        }
        if count > limit { out += "… (+\(count - limit)B)" }
        return out.trimmingCharacters(in: .whitespaces)
    }
}

/// 把字符串编码成定长的 UTF-16LE 缓冲（富士 hello 报文的设备名就是这种格式）
func utf16LEFixedLength(_ string: String, byteCount: Int) -> Data {
    var out = Data(count: byteCount)
    var cursor = 0
    for scalar in string.unicodeScalars {
        var units = Array(String(scalar).utf16)
        // 需要代理对的字符会给出 2 个 unit，逐个小端写入
        for unit in units {
            guard cursor + 2 <= byteCount else { return out }
            out[cursor] = UInt8(unit & 0xFF)
            out[cursor + 1] = UInt8((unit >> 8) & 0xFF)
            cursor += 2
        }
        units.removeAll()
        guard cursor + 2 <= byteCount else { return out }
    }
    // 结尾补一个 0x0000 终止符（若还有空间）
    if cursor + 2 <= byteCount {
        out[cursor] = 0
        out[cursor + 1] = 0
    }
    return out
}

/// 从一段 Data 里尽力抽出 UTF-16LE 字符串（富士的照片信息里文件名/日期是这种格式）
func extractUTF16LEStrings(from data: Data, minLength: Int = 4) -> [String] {
    var results: [String] = []
    var current: [UInt16] = []
    var index = 0
    while index + 1 < data.count {
        let unit = UInt16(data[data.startIndex + index]) | (UInt16(data[data.startIndex + index + 1]) << 8)
        index += 2
        if unit == 0 {
            if current.count >= minLength {
                let s = String(decoding: current, as: UTF16.self)
                if s.allSatisfy({ $0.isASCII || $0.isLetter || $0.isNumber || $0.isPunctuation || $0 == " " }) {
                    results.append(s)
                }
            }
            current.removeAll(keepingCapacity: true)
        } else if unit >= 0x20 && unit < 0x3000 {
            current.append(unit)
        } else {
            current.removeAll(keepingCapacity: true)
        }
    }
    return results
}
