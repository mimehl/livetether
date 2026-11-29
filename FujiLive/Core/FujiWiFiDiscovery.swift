//
//  FujiWiFiDiscovery.swift
//  FujiLive
//
//  局域网里找相机 —— 按富士 SDK 的 FTLPTPIP 反汇编还原，不是猜的。
//
//  ── 依据（本地 SDK 13410）──
//  macOS/SDK_13400/FTLPTPIP.dylib 的 __cstring 里有一整组 PCSS 报文常量：
//    "DISCOVERY " / "* " / "HTTP/1.1" / "HOST: " / "MX: " / "MX: 5"
//    "SERVICE: PCSS/1.0" / "NOTIFY * HTTP/1.1" / "DSC: " / "CAMERANAME: "
//    "DSCPORT: 55743" / "DSCADDR:" / "DSCMODEL:" / "IMPORTER:" / "HTTP/1.1 200 OK"
//  符号：_FTL_EnumDevice、waitConnectableDeviceNotify(...)、convBcastAddr(...)、
//        CWiFiLayer、SetSocketWrapperUdpRecvCall() —— 即 UDP 广播发现，
//        相机回 NOTIFY 里带 DSCADDR / DSCMODEL / CAMERANAME / DSCPORT。
//  手册 p77 / p85：XSDK_Detect 的 XSDK_DSC_IF_WIFI_LOCAL 就是「searches in local segment」；
//        p89：XSDK_OpenEx 用 "IPv4:<ip>" 连接。p30–33 是机身侧准备步骤。
//
//  ── 为什么用 BSD socket 而不是 NWConnection ──
//  NWConnection(udp) 是「connected UDP」，目标写成广播地址时，相机的单播回包
//  （源地址不是广播地址）会被内核丢掉。这里必须 bind 一个本地端口、
//  从同一个 fd 发广播再收任意来源的回包，POSIX socket 最直接。
//
//  ⚠️ 相机响应这个发现报文有两种机身模式：
//     · 热点遥控（本 App 现在这条 55740 通路）
//     · 无线联机拍摄固定（SDK 的 PTP/IP，端口由 DSCPORT 告知）
//  扫描只是拿到 IP，能不能握手取决于机身当前模式。手输地址始终保留兜底。
//

import Foundation
import Darwin

// MARK: - 一台被发现的相机

struct WiFiCamera: Identifiable, Equatable {
    let host: String
    let model: String
    let name: String
    /// 相机在 NOTIFY 里自报的服务端口，没有就给 nil
    let reportedPort: UInt16?

    var id: String { host }

    var title: String {
        if !model.isEmpty { return model }
        if !name.isEmpty { return name }
        return host
    }

    var subtitle: String {
        var parts: [String] = [host]
        if !name.isEmpty, name != model { parts.append(name) }
        if let reportedPort { parts.append(String(localized: "端口 \(reportedPort)")) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 扫描器

final class FujiWiFiDiscovery: @unchecked Sendable {

    static let shared = FujiWiFiDiscovery()

    /// SDK 常量 DSCPORT: 55743；55740 是相机热点遥控通道的端口，两个都投一次。
    private let discoveryPorts: [UInt16] = [55743, 55740]

    private let queue = DispatchQueue(label: "com.fujilive.wifidiscovery")

    private init() {}

    /// 广播找相机。返回结果按 host 去重，最多等 `seconds` 秒。
    /// 即使一台都没找到也会正常返回空数组（相机可能只允许单播、或 iOS 没给本地网络权限）。
    func scan(seconds: TimeInterval = 3.2) async -> [WiFiCamera] {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: [])
                    return
                }
                let found = self.scanBlocking(seconds: seconds)
                continuation.resume(returning: found)
            }
        }
    }

    // MARK: - socket 层

    private func scanBlocking(seconds: TimeInterval) -> [WiFiCamera] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            DebugLog.shared.add("Wi-Fi 扫描：socket 创建失败（errno \(errno)）")
            return []
        }
        defer { close(fd) }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        // 别让一次丢包把整个扫描卡死
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = 0                         // 系统分配
        local.sin_addr.s_addr = INADDR_ANY.bigEndian
        let bound = withUnsafePointer(to: &local) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                bind(fd, sock, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            DebugLog.shared.add("Wi-Fi 扫描：bind 失败（errno \(errno)）")
            return []
        }

        let network = broadcastTargets()
        let targets = network.targets
        DebugLog.shared.add("Wi-Fi 扫描：广播目标 \(targets.joined(separator: ", ")) · 端口 \(discoveryPorts)")

        let deadline = Date().addingTimeInterval(seconds)
        var lastProbe = Date.distantPast
        var results: [String: WiFiCamera] = [:]
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 8192)
        defer { buffer.deallocate() }

        // 每 0.8 秒重投一次：相机不会一直守着广播，多投几轮命中率高得多
        while Date() < deadline {
            if Date().timeIntervalSince(lastProbe) >= 0.8 {
                lastProbe = Date()
                probe(fd: fd, targets: targets)
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 200)
            guard ready > 0, (pfd.revents & Int16(POLLIN)) != 0 else { continue }

            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                    recvfrom(fd, buffer, 8192, 0, sock, &fromLen)
                }
            }
            guard count > 0 else { continue }

            let host = String(cString: inet_ntoa(from.sin_addr))
            // 有些网络会把广播回环给自己；自己的 DISCOVER 报文里也带 PCSS，
            // 不排除本机 IP 就会把手机列成一台「相机」。
            guard isPlausibleCameraHost(host), !network.local.contains(host) else { continue }
            let raw = Data(bytes: buffer, count: count)
            let text = String(decoding: raw, as: UTF8.self)

            // 只认 PCSS / HTTP NOTIFY 家族的回包，避免把局域网里别的 UDP 广播当相机
            guard looksLikePCSS(text) else {
                DebugLog.shared.addThrottled("Wi-Fi 扫描：忽略来自 \(host) 的非 PCSS 报文")
                continue
            }
            let camera = parse(text: text, fallbackHost: host)
            if results[camera.host] == nil {
                DebugLog.shared.add("Wi-Fi 扫描：发现 \(camera.subtitle)")
                results[camera.host] = camera
            }
        }

        return Array(results.values).sorted { $0.host < $1.host }
    }

    // MARK: - 报文

    private func probe(fd: Int32, targets: [String]) {
        for target in targets {
            for port in discoveryPorts {
                // SDK 里同时出现 "DISCOVERY *" 与 "DISCOVER *" 两种拼法，
                // 不同固件认的不一样，两份都很小，一起投。
                for verb in ["DISCOVER", "DISCOVERY"] {
                    let packet = [
                        "\(verb) * HTTP/1.1",
                        "HOST: \(target):\(port)",
                        "MX: 5",
                        "SERVICE: PCSS/1.0",
                        "",
                        "",
                    ].joined(separator: "\r\n")
                    send(fd: fd, packet, to: target, port: port)
                }
            }
        }
    }

    private func send(fd: Int32, _ text: String, to host: String, port: UInt16) {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(host)
        guard addr.sin_addr.s_addr != INADDR_NONE else { return }

        let bytes = Array(text.utf8)
        bytes.withUnsafeBufferPointer { raw in
            withUnsafePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                    _ = sendto(fd, raw.baseAddress, raw.count, 0, sock,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private func parse(text: String, fallbackHost: String) -> WiFiCamera {
        var fields: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces).uppercased()
            let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { fields[key] = value }
        }

        // 来源 IP 最可靠：DSCADDR 有些固件写的是相机自己那张网卡，
        // HOST 也可能带端口，一律先按来源地址走。
        var host = fallbackHost
        if let declared = fields["DSCADDR"], isIPv4(declared) {
            host = declared
        }

        let port: UInt16? = fields["DSCPORT"].flatMap { UInt16($0.filter(\.isNumber)) }

        return WiFiCamera(host: host,
                          model: fields["DSCMODEL"] ?? fields["DSC"] ?? "",
                          name: fields["CAMERANAME"] ?? "",
                          reportedPort: port)
    }

    private func looksLikePCSS(_ text: String) -> Bool {
        let upper = text.uppercased()
        return upper.contains("PCSS")
            || upper.contains("DSCADDR")
            || upper.contains("DSCMODEL")
            || upper.contains("CAMERANAME")
            || upper.contains("NOTIFY * HTTP/1.1")
    }

    // MARK: - 网络地址

    /// 从本机网卡算出真正的子网广播地址；再补几个常见兜底。
    /// iOS 连相机热点时通常 en0 上是 192.168.0.x/24，广播就是 192.168.0.255。
    private func broadcastTargets() -> (targets: [String], local: Set<String>) {
        var result: [String] = []
        var local: Set<String> = []
        var cursor: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&cursor) == 0, let first = cursor else {
            return (["255.255.255.255", "192.168.0.1", "192.168.1.1"], local)
        }
        defer { freeifaddrs(first) }

        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let entry = current.pointee
            if let own = entry.ifa_addr, own.pointee.sa_family == sa_family_t(AF_INET) {
                let sin = own.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                local.insert(String(cString: inet_ntoa(sin.sin_addr)))
            }
            if let dst = entry.ifa_dstaddr,
               dst.pointee.sa_family == sa_family_t(AF_INET),
               (entry.ifa_flags & UInt32(IFF_BROADCAST)) != 0 {
                let sin = dst.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let address = String(cString: inet_ntoa(sin.sin_addr))
                if isPlausibleCameraHost(address) { result.append(address) }
            }
            pointer = entry.ifa_next
        }

        result.append("255.255.255.255")
        // 有些相机只回单播探测、不回广播；把常见热点网关也投一份
        for host in ["192.168.0.1", "192.168.1.1", "192.168.10.1"] {
            if !result.contains(host) { result.append(host) }
        }
        return (Array(Set(result)).sorted(), local)
    }

    private func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".")
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { UInt8($0) != nil }
    }

    private func isPlausibleCameraHost(_ text: String) -> Bool {
        guard isIPv4(text) else { return false }
        return text != "0.0.0.0" && !text.hasPrefix("127.") && text != "255.255.255.255"
    }
}
