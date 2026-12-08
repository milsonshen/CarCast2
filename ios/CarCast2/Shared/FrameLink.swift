import Foundation
import Network

/// App 与 Broadcast 扩展之间的本地帧通道。
///
/// 扩展进程只有 ~50MB 内存上限，不能在里面跑 HTTP 服务和 DLNA 控制点，
/// 所以扩展只负责 ReplayKit → VideoToolbox 编码，把 Annex-B 帧通过 loopback TCP
/// 甩给主 App，由主 App 做 TS 封装、HTTP 分发和 SSDP/SOAP。
///
/// 帧格式：`[4B 大端长度][1B flags][4B 大端毫秒时间戳][Annex-B payload]`，
/// flags bit0 = keyframe，时间戳是广播开始后的毫秒数（真实时钟，不是帧序号）。

enum FrameFlags {
    static let keyframe: UInt8 = 0x01
}

/// 头长度：4B 长度 + 1B flags + 4B 毫秒
let kFrameHeaderSize = 9

// MARK: - 主 App 侧：监听扩展连进来

final class FrameLinkServer {
    static let port: UInt16 = 19999

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "carcast.frame.server")
    private let lock = NSLock()
    private var conns: [ObjectIdentifier: NWConnection] = [:]

    /// 收到一帧（在后台队列回调）：Annex-B 数据、是否关键帧、广播内时间戳（秒）
    var onFrame: ((Data, Bool, Double) -> Void)?
    /// 扩展连上/断开
    var onClientCount: ((Int) -> Void)?

    func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: Self.port)!)
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.stateUpdateHandler = { state in
            if case .failed(let e) = state { print("[FrameLink] listener \(e)") }
        }
        l.start(queue: queue)
        listener = l
    }

    func stop() {
        listener?.cancel(); listener = nil
        lock.lock()
        let all = Array(conns.values)
        conns.removeAll()
        lock.unlock()
        all.forEach { $0.cancel() }
        reportCount()
    }

    var clientCount: Int {
        lock.lock(); defer { lock.unlock() }
        return conns.count
    }

    private func reportCount() {
        let n = clientCount
        onClientCount?(n)
    }

    private func accept(_ conn: NWConnection) {
        lock.lock(); conns[ObjectIdentifier(conn)] = conn; lock.unlock()
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.drop(conn)
            default: break
            }
        }
        conn.start(queue: queue)
        reportCount()
        read(conn, buffer: Data())
    }

    private func drop(_ conn: NWConnection) {
        lock.lock()
        let existed = conns.removeValue(forKey: ObjectIdentifier(conn)) != nil
        lock.unlock()
        conn.cancel()
        if existed { reportCount() }
    }

    private func read(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] data, _, isDone, error in
            guard let self = self else { return }
            var acc = buffer
            if let d = data { acc.append(d) }

            // 尽量把缓冲里所有完整帧都取出来
            while acc.count >= kFrameHeaderSize {
                let len = Int(acc[acc.startIndex]) << 24
                    | Int(acc[acc.startIndex + 1]) << 16
                    | Int(acc[acc.startIndex + 2]) << 8
                    | Int(acc[acc.startIndex + 3])
                guard len > 0, len < 4 * 1024 * 1024 else { self.drop(conn); return }
                guard acc.count >= kFrameHeaderSize + len else { break }
                let flags = acc[acc.startIndex + 4]
                let ms = Int(acc[acc.startIndex + 5]) << 24
                    | Int(acc[acc.startIndex + 6]) << 16
                    | Int(acc[acc.startIndex + 7]) << 8
                    | Int(acc[acc.startIndex + 8])
                // 范围表达式不要跨行折 `..<`：Swift 在行首的 `..<` 之后会
                // 认为参数列表已经结束，直接报 "expected ',' separator"。
                // 先算出偏移再取子区间，一行写完。
                let bodyStart = acc.startIndex + kFrameHeaderSize
                let bodyEnd = bodyStart + len
                let payload = acc.subdata(in: bodyStart..<bodyEnd)
                acc.removeSubrange(acc.startIndex..<bodyEnd)
                self.onFrame?(payload, (flags & FrameFlags.keyframe) != 0, Double(ms) / 1000.0)
            }

            if isDone || error != nil { self.drop(conn); return }
            self.read(conn, buffer: acc)
        }
    }
}

// MARK: - 扩展侧：把帧推给主 App

final class FrameLinkClient {
    private var conn: NWConnection?
    private let queue = DispatchQueue(label: "carcast.frame.client")
    private var ready = false
    private var backlog: [Data] = []
    private let lock = NSLock()

    func connect() {
        let params = NWParameters.tcp
        let conn = NWConnection(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: FrameLinkServer.port)!,
            using: params)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.lock.lock(); self.ready = true
                let pending = self.backlog; self.backlog.removeAll()
                self.lock.unlock()
                pending.forEach { self.sendNow($0) }
            case .failed, .cancelled:
                self.lock.lock(); self.ready = false; self.lock.unlock()
            default: break
            }
        }
        conn.start(queue: queue)
        self.conn = conn
    }

    func disconnect() {
        lock.lock(); ready = false; backlog.removeAll(); lock.unlock()
        conn?.cancel(); conn = nil
    }

    /// 关键帧优先保留：积压超限时先丢非关键帧
    func send(_ annexB: Data, keyframe: Bool, seconds: Double = -1) {
        var packet = Data(capacity: annexB.count + kFrameHeaderSize)
        var len = UInt32(annexB.count).bigEndian
        withUnsafeBytes(of: &len) { packet.append(contentsOf: $0) }
        packet.append(keyframe ? FrameFlags.keyframe : 0)
        var ms = UInt32(max(0, seconds * 1000).rounded()).bigEndian
        withUnsafeBytes(of: &ms) { packet.append(contentsOf: $0) }
        packet.append(annexB)

        lock.lock()
        let isReady = ready
        if !isReady, backlog.count < 120 {
            backlog.append(packet)
        }
        lock.unlock()

        if isReady { sendNow(packet) }
    }

    private func sendNow(_ packet: Data) {
        conn?.send(content: packet, completion: .contentProcessed { _ in })
    }
}
