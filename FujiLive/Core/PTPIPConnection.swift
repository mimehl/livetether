//
//  PTPIPConnection.swift
//  FujiLive
//
//  基于 Network.framework 的定长分帧传输层。
//  只做三件事：连上去、按帧读写、出错时把还在等待的 continuation 全部唤醒。
//
//  富士的帧格式是「4 字节小端长度前缀 + body」，长度包含前缀自身。
//

import Foundation
import Network

final class PTPIPConnection: @unchecked Sendable {

    private let queue = DispatchQueue(label: "com.fujilive.ptpip")
    private var connection: NWConnection?

    private var buffer = Data()

    private struct PendingRead {
        let count: Int
        let continuation: CheckedContinuation<Data, Error>
    }
    private var pending: [PendingRead] = []

    private var failure: Error?
    private var isReady = false

    /// socket 中途断了要通知上层。SDK 手册 p86 明确写着：判断相机掉线
    /// 只能靠后续 API 调用的错误码（COMMUNICATION / TIMEOUT），
    /// 相机不会主动发「我走了」。没有这个回调，界面会一直假装「已连接」。
    private var failureHandler: ((Error) -> Void)?

    func clearFailureHandler() {
        queue.async { self.failureHandler = nil }
    }

    // MARK: - 连接

    func connect(host: String, port: UInt16, timeout: TimeInterval = 8,
                 onFailure: @escaping (Error) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.failureHandler = onFailure
                guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                    continuation.resume(throwing: FujiError.connectTimeout)
                    return
                }

                let tcpOptions = NWProtocolTCP.Options()
                tcpOptions.connectionTimeout = Int(timeout)
                tcpOptions.noDelay = true

                let params = NWParameters(tls: nil, tcp: tcpOptions)
                params.allowLocalEndpointReuse = true
                params.includePeerToPeer = true

                var resumed = false
                let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
                self.connection = conn

                conn.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isReady = true
                        DebugLog.shared.add("socket 已连接 \(host):\(port)")
                        if !resumed {
                            resumed = true
                            continuation.resume()
                        }
                        self.receiveLoop()
                    case .failed(let error):
                        DebugLog.shared.add("socket failed: \(error.localizedDescription)")
                        if !resumed {
                            resumed = true
                            continuation.resume(throwing: FujiError.connectTimeout)
                        }
                        self.finish(with: FujiError.handshakeStep("socket", error.localizedDescription))
                    case .waiting(let error):
                        // 相机热点刚连上时经常先 waiting 一会儿，不要立刻判死
                        DebugLog.shared.addThrottled("socket waiting: \(error.localizedDescription)")
                    default:
                        break
                    }
                }

                conn.start(queue: self.queue)

                // 兜底超时：TCP 有时会长时间卡在 .waiting 不返回
                self.queue.asyncAfter(deadline: .now() + timeout + 2) {
                    if !resumed {
                        resumed = true
                        continuation.resume(throwing: FujiError.connectTimeout)
                        self.close()
                    }
                }
            }
        }
    }

    // MARK: - 发送

    func send(_ frame: PTPIPFrame) async throws {
        let label = "type 0x\(String(format: "%04x", frame.type)) \(FujiOp(rawValue: frame.type)?.name ?? "?") id=\(frame.id)"
        try await sendRaw(frame.encoded(), label: label)
    }

    func sendHello(_ frame: PTPIPFrame) async throws {
        try await sendRaw(frame.encodedHello(), label: "hello")
    }

    private func sendRaw(_ data: Data, label: String) async throws {
        guard let conn = connection else { throw FujiError.notConnected }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: FujiError.handshakeStep(String(localized: "发送 \(label)"), error.localizedDescription))
                } else {
                    DebugLog.shared.add("→ \(label)  \(data.count)B  \(data.prefix(32).hexDump(limit: 32))")
                    continuation.resume()
                }
            })
        }
    }

    // MARK: - 接收

    func readFrame() async throws -> PTPIPFrame {
        let header = try await readExact(4)
        let size = Int(header.leUInt32(0))
        guard size >= 8 else {
            throw FujiError.malformedFrame(String(localized: "长度前缀 \(size) 小于最小值 8"))
        }
        guard size <= 48 * 1024 * 1024 else {
            throw FujiError.frameTooLarge(size)
        }
        let body = try await readExact(size - 4)
        let frame = try PTPIPFrame(body: body)
        DebugLog.shared.add("← \(frame.debugDescription)")
        return frame
    }

    private func readExact(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            queue.async {
                if let failure = self.failure {
                    continuation.resume(throwing: failure)
                    return
                }
                if !self.isReady {
                    continuation.resume(throwing: FujiError.notConnected)
                    return
                }
                self.pending.append(PendingRead(count: count, continuation: continuation))
                self.flushPending()
            }
        }
    }

    private func receiveLoop() {
        guard let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.flushPending()
            }
            if let error {
                self.finish(with: FujiError.handshakeStep("接收", error.localizedDescription))
                return
            }
            if isComplete {
                self.finish(with: FujiError.notConnected)
                return
            }
            self.receiveLoop()
        }
    }

    private func flushPending() {
        while let first = pending.first, buffer.count >= first.count {
            let chunk = buffer.prefix(first.count)
            buffer.removeFirst(first.count)
            pending.removeFirst()
            first.continuation.resume(returning: Data(chunk))
        }
    }

    // MARK: - 收尾

    private func finish(with error: Error) {
        guard failure == nil else { return }
        failure = error
        let waiters = pending
        pending.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(throwing: error)
        }
        DebugLog.shared.add("连接结束：\(error.localizedDescription)")
        // .cancelled 是 App 主动断开，不该被当成「相机掉了」
        if let fuji = error as? FujiError, case .cancelled = fuji {
            return
        }
        failureHandler?(error)
    }

    func close() {
        queue.async {
            self.connection?.cancel()
            self.connection = nil
            self.isReady = false
            self.finish(with: FujiError.cancelled)
        }
    }
}
