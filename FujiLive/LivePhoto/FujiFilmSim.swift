//
//  FujiFilmSim.swift
//  FujiLive
//
//  胶片模拟名。ImageIO 不给 MakerNote（kCGImagePropertyMakerFujiDictionary 恒为 nil），
//  所以只能从 JPEG 原始字节里自己挖。
//
//  实测（X-M5 内嵌 JPEG，ExifTool 官方表逐项验证）：
//    · MakerNote 签名 "FUJIFILM" + 小端 IFD
//    · FilmMode   = tag 0x1401（0x1402 是 DynamicRangeSetting，别认错）
//    · 黑白系不进 FilmMode，编码在 Saturation(tag 0x1003) 里
//
//  解析策略是「模式扫描」而不是「标准 IFD 遍历」：X-M5 的 MakerNote 头部布局
//  和老机型不完全一样（IFD 入口偏移指不到有效条目区），但 12 字节条目本身
//  是标准的小端 TIFF entry。直接在 blob 里搜「tag+type+count」的字节模式，
//  比莫过于脆弱的偏移推算可靠。
//

import Foundation

enum FujiFilmSim {

    // MARK: 对外

    /// 从 JPEG 原始数据读胶片模拟名。读不到返回 nil，调用方就不显示 —— 宁缺毋滥。
    static func read(from jpeg: Data) -> String? {
        guard let blob = makerNoteBlob(in: jpeg) else { return nil }
        // 黑白系优先：ACROS/B&W 时 FilmMode 往往还是 0（Standard），
        // 真正的身份在 Saturation 里。
        return monoName(in: blob) ?? filmModeName(in: blob)
    }

    // MARK: 名字映射

    /// FilmMode (0x1401) 的官方名称。值表来自 ExifTool，与 X-M5 实测吻合。
    private static let filmModes: [Int: String] = [
        0x000: "PROVIA / STANDARD",
        0x100: "STUDIO PORTRAIT",
        0x120: "ASTIA / SOFT",
        0x200: "VELVIA / VIVID",
        0x300: "STUDIO PORTRAIT Ex",
        0x400: "VELVIA",
        0x500: "PRO Neg. Std",
        0x501: "PRO Neg. Hi",
        0x600: "CLASSIC CHROME",
        0x700: "ETERNA",
        0x800: "CLASSIC Neg.",
        0x900: "ETERNA BLEACH BYPASS",
        0xa00: "NOSTALGIC Neg.",
        0xb00: "REALA ACE",
    ]

    /// Saturation (0x1003) 里的黑白系编码。
    /// 这组值只在该位是「胶片模拟」时才出现（普通饱和度是 0/0x80/0x100…），不会撞车。
    private static let monochromes: [Int: String] = [
        0x300: "BLACK & WHITE",
        0x301: "B&W RED FILTER",
        0x302: "B&W YELLOW FILTER",
        0x303: "B&W GREEN FILTER",
        0x310: "SEPIA",
        0x500: "ACROS",
        0x501: "ACROS +R",
        0x502: "ACROS +Ye",
        0x503: "ACROS +G",
    ]

    // MARK: 模式扫描

    /// 在 MakerNote blob 里搜一个 12 字节小端 entry：
    /// `tag(2) type=3(2) count=1(4)`，值内联在后 2 字节。
    /// FilmMode / Saturation 在所有富士机型上都是 int16u 单值，这个形态是稳定的。
    private static func scanInline(_ blob: [UInt8], tag: Int) -> Int? {
        let pattern: [UInt8] = [
            UInt8(tag & 0xFF), UInt8(tag >> 8),   // 小端 tag
            0x03, 0x00,                            // type = SHORT
            0x01, 0x00, 0x00, 0x00,                // count = 1
        ]
        var i = 0
        while i + 12 <= blob.count {
            if Array(blob[i..<i + pattern.count]) == pattern {
                // 防误报：entry 后面应该跟着下一个合法 entry（tag 非零、type 合法）。
                // IFD 条目区里这几乎是必然的；撞进字符串/缩略图字节里则大概率露馅。
                let nextTag = Int(blob[i + 12]) | (Int(blob[i + 13]) << 8)
                let nextType = Int(blob[i + 14]) | (Int(blob[i + 15]) << 8)
                if nextTag >= 0x0100, nextType == 1 || nextType == 2
                    || nextType == 3 || nextType == 4 || nextType == 7
                    || nextType == 9 || nextType == 10 {
                    let value = Int(blob[i + 8]) | (Int(blob[i + 9]) << 8)
                    return value
                }
            }
            i += 1
        }
        return nil
    }

    private static func filmModeName(in blob: [UInt8]) -> String? {
        guard let value = scanInline(blob, tag: 0x1401) else { return nil }
        return filmModes[value]
    }

    private static func monoName(in blob: [UInt8]) -> String? {
        guard let value = scanInline(blob, tag: 0x1003) else { return nil }
        return monochromes[value]
    }

    // MARK: 定位 MakerNote

    /// 走 JPEG 段结构 → APP1 Exif → TIFF → IFD0 → ExifIFD(0x8769) → MakerNote(0x927C)。
    /// 这一段的偏移体系是标准 TIFF，可以放心按规范走；不可靠的只是 MakerNote 内部。
    private static func makerNoteBlob(in jpeg: Data) -> [UInt8]? {
        let bytes = [UInt8](jpeg)
        guard bytes.count > 8 else { return nil }

        // 1. 找 APP1 Exif
        var i = 2
        var tiffStart = -1
        while i + 4 < bytes.count {
            guard bytes[i] == 0xFF else { break }
            let marker = bytes[i + 1]
            if marker == 0xDA { break }                       // SOS：后面是像素流
            if marker == 0xD8 || (marker >= 0xD0 && marker <= 0xD7) || marker == 0x01 {
                i += 2
                continue
            }
            let len = Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
            if marker == 0xE1, i + 10 <= bytes.count,
               bytes[i + 4] == 0x45, bytes[i + 5] == 0x78,    // "Ex"
               bytes[i + 6] == 0x69, bytes[i + 7] == 0x66,    // "if"
               bytes[i + 8] == 0x00, bytes[i + 9] == 0x00 {
                tiffStart = i + 10
                break
            }
            i += 2 + len
        }
        guard tiffStart > 0, tiffStart + 8 <= bytes.count else { return nil }

        // 2. 字节序
        let little: Bool
        if bytes[tiffStart] == 0x49, bytes[tiffStart + 1] == 0x49 {
            little = true                                     // "II"
        } else if bytes[tiffStart] == 0x4D, bytes[tiffStart + 1] == 0x4D {
            little = false                                    // "MM"
        } else {
            return nil
        }

        // 3. IFD0 → ExifIFD
        guard let ifd0Off = u32(bytes, tiffStart + 4, little: little),
              let exifOff = findTag(bytes, tiffStart: tiffStart, ifdOff: ifd0Off, want: 0x8769, little: little)
        else { return nil }

        // 4. ExifIFD → MakerNote（type 7 = undefined，count 即 blob 长度）
        guard let mnRel = findTag(bytes, tiffStart: tiffStart, ifdOff: exifOff, want: 0x927C, little: little),
              let mnCount = entryCount(bytes, tiffStart: tiffStart, ifdOff: exifOff, want: 0x927C, little: little),
              mnCount > 16
        else { return nil }

        let start = tiffStart + mnRel
        guard start > 0, start + mnCount <= bytes.count else { return nil }
        let blob = Array(bytes[start..<(start + mnCount)])

        // 富士的签名确认。别的厂商的 MakerNote 格式完全不同，扫错会出鬼。
        let sig = Array("FUJIFILM".utf8)
        guard blob.count >= sig.count, Array(blob[0..<sig.count]) == sig else { return nil }
        return blob
    }

    // MARK: TIFF 基础读取

    private static func u16(_ bytes: [UInt8], _ off: Int, little: Bool) -> Int? {
        guard off >= 0, off + 2 <= bytes.count else { return nil }
        return little
            ? Int(bytes[off]) | (Int(bytes[off + 1]) << 8)
            : (Int(bytes[off]) << 8) | Int(bytes[off + 1])
    }

    private static func u32(_ bytes: [UInt8], _ off: Int, little: Bool) -> Int? {
        guard off >= 0, off + 4 <= bytes.count else { return nil }
        if little {
            return Int(bytes[off]) | (Int(bytes[off + 1]) << 8)
                | (Int(bytes[off + 2]) << 16) | (Int(bytes[off + 3]) << 24)
        }
        return (Int(bytes[off]) << 24) | (Int(bytes[off + 1]) << 16)
            | (Int(bytes[off + 2]) << 8) | Int(bytes[off + 3])
    }

    /// 在一个 IFD 里找指定 tag 的值偏移（相对 TIFF 头）。
    private static func findTag(_ bytes: [UInt8], tiffStart: Int, ifdOff: Int, want: Int, little: Bool) -> Int? {
        guard let n = u16(bytes, tiffStart + ifdOff, little: little) else { return nil }
        for k in 0..<n {
            let e = tiffStart + ifdOff + 2 + k * 12
            guard let tag = u16(bytes, e, little: little) else { return nil }
            if tag == want {
                guard let off = u32(bytes, e + 8, little: little) else { return nil }
                return off
            }
        }
        return nil
    }

    private static func entryCount(_ bytes: [UInt8], tiffStart: Int, ifdOff: Int, want: Int, little: Bool) -> Int? {
        guard let n = u16(bytes, tiffStart + ifdOff, little: little) else { return nil }
        for k in 0..<n {
            let e = tiffStart + ifdOff + 2 + k * 12
            guard let tag = u16(bytes, e, little: little) else { return nil }
            if tag == want {
                return u32(bytes, e + 4, little: little)
            }
        }
        return nil
    }
}
