import Foundation
import Network

/// 本地 HTTP 服务，同时提供几种拉流方式：
///
///   GET /live.mp4      分片 MP4（fMP4）直播流 —— **主力**。用户实测这台车只吃 MP4
///   GET /live.m3u8     HLS 播放列表（分段带 Content-Length）
///   GET /segN.ts       HLS 分片
///   GET /live.ts       连续 MPEG-TS（chunked，退路）
///   GET /sample.mp4    测试片
///   GET /             说明页
///
/// 车机连上来先读到完整的请求行再做路由；早期版本一连上就发 200，部分车机直接判失败。
///
/// 另外这里记一份**请求流水**（谁、什么时候、要了哪个路径、给了多少字节、被谁断开）。
/// 排查"车机报播放失败"时它是唯一能分清责任方的证据：
///  - 车机压根没来请求 → 是 SOAP/URI 没被接受，跟码流无关
///  - 请求了但只收了几十字节就断 → 车机不认这个 Content-Type 或不吃 chunked
///  - 收了几百 KB 才断 → 码流本身解不了（参数集/Level/时间戳）
final class LiveStreamServer {
    let port: UInt16
    private var listener: NWListener?
    private let lock = NSLock()
    private var clients: [ObjectIdentifier: Client] = [:]

    /// 分片器由引擎注入
    var segmenter: HLSSegmenter?
    /// fMP4 封装器由引擎注入
    var fmp4: FMP4Muxer?
    /// 滚动分段录制器（主力：给车机完整 MP4 文件）
    var recorder: SegmentRecorder?

    /// 测试片（普通 MP4，带 Content-Length）
    var sampleFile: URL?
    /// 管线自检片（走 ScreenEncoder → MP4SegmentWriter passthrough，内存里）
    var pipeTestData: Data?

    /// 请求流水，最多留 40 条，UI 直接展示
    private var log: [String] = []
    private var logSeq = 0
    /// 每个客户端已发送字节，用来判断车机收了多少才断
    private var sent: [ObjectIdentifier: Int] = [:]

    private final class Client {
        let conn: NWConnection
        var headersSent = false
        var isLiveTS = false
        var isLiveMP4 = false
        var chunked = false
        var inFlight = false
        var pending = Data()
        var startedAt = CFAbsoluteTimeGetCurrent()
        var path = ""
        init(conn: NWConnection) { self.conn = conn }
    }

    init(port: UInt16 = 8080) { self.port = port }

    func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.any), port: NWEndpoint.Port(rawValue: port)!)
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.stateUpdateHandler = { state in
            if case .failed(let e) = state { print("[LiveStreamServer] \(e)") }
        }
        l.start(queue: .global())
        listener = l
    }

    func stop() {
        listener?.cancel(); listener = nil
        lock.lock()
        let all = Array(clients.values)
        clients.removeAll()
        sent.removeAll()
        lock.unlock()
        all.forEach { $0.conn.cancel() }
    }

    var clientCount: Int {
        lock.lock(); defer { lock.unlock() }
        return clients.values.filter { $0.headersSent }.count
    }

    /// 最近请求流水（倒序，最新在前）
    var requestLog: [String] {
        lock.lock(); defer { lock.unlock() }
        return Array(log.reversed())
    }

    func clearLog() {
        lock.lock(); log.removeAll(); logSeq = 0; lock.unlock()
    }

    /// 记一条流水（引擎也可以写，用来把 fMP4/HLS 状态并进同一份日志）
    func note(_ line: String) {
        lock.lock()
        logSeq += 1
        log.append("#\(logSeq) \(line)")
        if log.count > 40 { log.removeFirst(log.count - 40) }
        lock.unlock()
        print("[LiveStreamServer] \(line)")
    }

    // MARK: - 连接与路由

    private func accept(_ conn: NWConnection) {
        let c = Client(conn: conn)
        lock.lock(); clients[ObjectIdentifier(conn)] = c; lock.unlock()

        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let e):
                self?.close(conn, reason: "failed \(e)")
            case .cancelled:
                self?.close(conn, reason: "cancelled")
            default: break
            }
        }
        conn.start(queue: .global())
        readRequest(c, buffer: Data())
    }

    private func drop(_ conn: NWConnection) {
        close(conn, reason: "closed")
    }

    private func close(_ conn: NWConnection, reason: String) {
        let id = ObjectIdentifier(conn)
        lock.lock()
        let c = clients.removeValue(forKey: id)
        let bytes = sent.removeValue(forKey: id) ?? 0
        lock.unlock()
        conn.cancel()
        if let c = c, c.headersSent {
            let dt = CFAbsoluteTimeGetCurrent() - c.startedAt
            note("断 \(c.path)  \(bytes)B  \(String(format: "%.1f", dt))s  \(reason)")
        }
    }

    private func addSent(_ c: Client, _ n: Int) {
        lock.lock()
        sent[ObjectIdentifier(c.conn), default: 0] += n
        lock.unlock()
    }

    private func readRequest(_ c: Client, buffer: Data) {
        c.conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) {
            [weak self] data, _, isDone, error in
            guard let self = self else { return }
            var acc = buffer
            if let d = data { acc.append(d) }
            if let text = String(data: acc, encoding: .isoLatin1), text.contains("\r\n\r\n") {
                self.route(c, request: text)
                return
            }
            if acc.count > 64 * 1024 { self.drop(c.conn); return }
            if isDone || error != nil { self.drop(c.conn); return }
            self.readRequest(c, buffer: acc)
        }
    }

    private func route(_ c: Client, request: String) {
        guard let firstLine = request.split(separator: "\r\n").first else {
            drop(c.conn); return
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { drop(c.conn); return }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?").first.map(String.init) ?? rawPath
        c.path = path
        c.startedAt = CFAbsoluteTimeGetCurrent()

        // 车机 UA / Range 一并记下来，判断它是什么播放器
        var ua = ""
        var range = ""
        for line in request.split(separator: "\r\n") {
            let low = line.lowercased()
            if low.hasPrefix("user-agent:") { ua = String(line.dropFirst(11)).trimmingCharacters(in: .whitespaces) }
            if low.hasPrefix("range:") { range = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
        }
        note("来 \(method) \(path)\(range.isEmpty ? "" : " R[\(range)]")\(ua.isEmpty ? "" : " UA[\(ua.prefix(40))]")")

        switch path {
        case "/", "/index.html":
            let html = """
            <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
            <title>CarCast</title>
            <body style="font-family:-apple-system;background:#111;color:#eee;padding:24px">
            <h2>CarCast 正在推流</h2>
            <p>分段 MP4（主力）：<a style="color:#4ec9a8" href="/seg0.mp4">/seg0.mp4</a></p>
            <p>分片 MP4：<a style="color:#4ec9a8" href="/live.mp4">/live.mp4</a></p>
            <p>HLS：<a style="color:#4ec9a8" href="/live.m3u8">/live.m3u8</a></p>
            <p>连续 TS：<a style="color:#4ec9a8" href="/live.ts">/live.ts</a></p>
            <p>测试片：<a style="color:#4ec9a8" href="/sample.mp4">/sample.mp4</a></p>
            <p>管线自检片：<a style="color:#4ec9a8" href="/pipetest.mp4">/pipetest.mp4</a></p>
            </body>
            """
            send(c, status: "200 OK", type: "text/html; charset=utf-8",
                 body: Data(html.utf8), headOnly: method == "HEAD")

        case "/live.m3u8":
            guard let seg = segmenter else { sendStatus(c, 503); return }
            let body = Data(seg.playlist.utf8)
            send(c, status: "200 OK", type: "application/vnd.apple.mpegurl",
                 body: body, headOnly: method == "HEAD",
                 cache: "no-cache, no-store")

        case "/live.mp4":
            beginLiveMP4(c, headOnly: method == "HEAD")

        case "/live.ts":
            beginLiveTS(c, headOnly: method == "HEAD")

        case "/sample.mp4":
            guard let f = sampleFile, let data = try? Data(contentsOf: f) else {
                sendStatus(c, 404); return
            }
            sendFile(c, data: data, type: "video/mp4", method: method, request: request)

        case "/pipetest.mp4":
            guard let data = pipeTestData, data.count > 1024 else {
                note("404 /pipetest.mp4（自检片还没生成）")
                sendStatus(c, 404); return
            }
            sendFile(c, data: data, type: "video/mp4", method: method, request: request)

        default:
            // /segN.mp4 —— 分段完整 MP4（主力）。必须走这条，见 SegmentRecorder 注释。
            if path.hasPrefix("/seg"), path.hasSuffix(".mp4"),
               let n = Int(path.dropFirst(4).dropLast(4)) {
                sendSegment(c, index: n, method: method, request: request)
                return
            }
            // /segN.ts
            if path.hasPrefix("/seg"), path.hasSuffix(".ts"),
               let seg = segmenter,
               let n = Int(path.dropFirst(4).dropLast(3)),
               let data = seg.segment(n) {
                send(c, status: "200 OK", type: "video/mp2t", body: data,
                     headOnly: method == "HEAD", cache: "max-age=30")
            } else {
                sendStatus(c, 404)
            }
        }
    }

    // MARK: - 分段完整 MP4

    /// 把一段完整 MP4 当普通文件发出去：**必须有 Content-Length**。
    ///
    /// 这和 /live.mp4 的 chunked 是本质区别：车机是文件式播放器，
    /// 它靠 Content-Length 建时间轴、决定能不能播；没有总长它就判文件损坏。
    /// 支持 Range，因为播放器常先发 `bytes=0-` 探一下再决定。
    private func sendSegment(_ c: Client, index: Int, method: String, request: String = "") {
        guard let rec = recorder, let data = rec.segment(index), !data.isEmpty else {
            note("404 /seg\(index).mp4（录制器里没有这段）")
            sendStatus(c, 404)
            return
        }
        sendFile(c, data: data, type: "video/mp4", method: method,
                 request: request, cache: "no-cache")
    }

    /// 发一个内存里的完整文件，支持 Range
    ///
    /// 分块发送而不是一次 `send` 整个文件：一段 5 秒 720p 的 MP4 大约 1.5MB。
    /// 一次性丢给 NWConnection，内核发送缓冲会被瞬间灌满，而我们紧接着就 cancel
    /// 连接（Content-Length 够数了）。海量数据还在缓冲里就被 cancel，
    /// 在车机侧看到的就是"下到一半连接断了"——报的恰好是"视频文件播放出错"。
    /// 所以按 64KB 一块、等每块 contentProcessed 回来再发下一块，
    /// 保证连接活到最后一个字节真的写了出去。
    private func sendFile(_ c: Client, data: Data, type: String, method: String,
                          request: String = "", cache: String = "no-cache") {
        let range = parseRange(request, total: data.count)
        let slice = range.map { data.subdata(in: $0) } ?? data
        var head: String
        if let r = range {
            head = "HTTP/1.1 206 Partial Content\r\n"
            head += "Content-Type: \(type)\r\n"
            head += "Content-Length: \(slice.count)\r\n"
            head += "Content-Range: bytes \(r.lowerBound)-\(r.upperBound - 1)/\(data.count)\r\n"
        } else {
            head = "HTTP/1.1 200 OK\r\n"
            head += "Content-Type: \(type)\r\n"
            head += "Content-Length: \(data.count)\r\n"
        }
        head += "Accept-Ranges: bytes\r\n"
        head += "Cache-Control: \(cache)\r\n"
        head += "Connection: close\r\n\r\n"

        var out = Data(head.utf8)
        if method != "HEAD" { out.append(slice) }
        lock.lock(); c.headersSent = true; lock.unlock()
        pump(c, out, 0)
    }

    /// 按 64KB 顺序把 out 推完，最后再关连接
    private func pump(_ c: Client, _ out: Data, _ offset: Int) {
        let chunkSize = 64 * 1024
        guard offset < out.count else {
            // 不要在这最后一块刚"处理完"就 cancel。
            //
            // contentProcessed 的含义是"数据交给了传输层"，不是"对端收下了"。
            // 立刻 cancel 有可能让内核把尚未被 ACK 的尾部丢掉（甚至发 RST），
            // 对端看到的是一个短了几十 KB 的文件——盒子结构合法、字节不够，
            // 播放器的结论就是"文件损坏"。留一点时间让它真的写出去。
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.drop(c.conn)
            }
            return
        }
        let end = min(offset + chunkSize, out.count)
        let chunk = out.subdata(in: offset..<end)
        c.conn.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self = self else { return }
            if error != nil {
                self.close(c.conn, reason: "write err")
                return
            }
            self.addSent(c, chunk.count)
            self.pump(c, out, end)
        })
    }

    // MARK: - 普通响应

    /// 解析 "Range: bytes=START-END"，只支持单段
    private func parseRange(_ request: String, total: Int) -> Range<Int>? {
        for line in request.split(separator: "\r\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard name == "range" else { continue }
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard value.hasPrefix("bytes=") else { return nil }
            value = String(value.dropFirst(6))
            let parts = value.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let start = Int(parts[0]) ?? 0
            let endRaw = parts[1].trimmingCharacters(in: .whitespaces)
            let end = endRaw.isEmpty ? total : (Int(endRaw) ?? total - 1) + 1
            let lo = max(0, min(start, total))
            let hi = max(lo, min(end, total))
            return lo < hi ? lo..<hi : nil
        }
        return nil
    }

    private func send(_ c: Client, status: String, type: String, body: Data,
                      headOnly: Bool, cache: String = "no-cache") {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: \(type)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: \(cache)\r\n"
        head += "Connection: close\r\n"
        head += "Access-Control-Allow-Origin: *\r\n\r\n"
        var out = Data(head.utf8)
        if !headOnly { out.append(body) }
        lock.lock(); c.headersSent = true; lock.unlock()
        c.conn.send(content: out, completion: .contentProcessed { [weak self] _ in
            self?.addSent(c, out.count)
            self?.drop(c.conn)
        })
    }

    private func sendStatus(_ c: Client, _ code: Int) {
        let text = code == 404 ? "Not Found" : "Unavailable"
        let head = "HTTP/1.1 \(code) \(text)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        c.conn.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] _ in
            self?.drop(c.conn)
        })
    }

    // MARK: - 连续 TS（chunked）

    private func beginLiveTS(_ c: Client, headOnly: Bool) {
        let head = "HTTP/1.1 200 OK\r\n" +
            "Content-Type: video/mp2t\r\n" +
            "Transfer-Encoding: chunked\r\n" +
            "Cache-Control: no-cache, no-store\r\n" +
            "Pragma: no-cache\r\n" +
            "Connection: close\r\n" +
            "Access-Control-Allow-Origin: *\r\n\r\n"
        c.conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        if headOnly { drop(c.conn); return }
        lock.lock(); c.headersSent = true; c.isLiveTS = true; lock.unlock()
    }

    // MARK: - 分片 MP4（fMP4，chunked）

    /// 车机按 `video/mp4` 请求时先把 init segment 发过去，再持续推 moof+mdat。
    ///
    /// 这里用 chunked 而不是 Content-Length：直播没有总长。
    /// 但和连续 TS 的区别是——它给出去的是**合法 MP4 字节流**，
    /// 车机那套已经验证能放 MP4 的解封装器可以直接吃。
    private func beginLiveMP4(_ c: Client, headOnly: Bool) {
        let head = "HTTP/1.1 200 OK\r\n" +
            "Content-Type: video/mp4\r\n" +
            "Transfer-Encoding: chunked\r\n" +
            "Cache-Control: no-cache, no-store\r\n" +
            "Pragma: no-cache\r\n" +
            "Connection: close\r\n" +
            "Access-Control-Allow-Origin: *\r\n\r\n"
        c.conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        if headOnly { drop(c.conn); return }
        lock.lock(); c.headersSent = true; c.isLiveMP4 = true; lock.unlock()

        // 后接入的车机必须立刻拿到 ftyp+moov，否则后面的 moof 无处依附
        if let initSeg = fmp4?.initSegment, !initSeg.isEmpty {
            write(c, initSeg)
        } else {
            note("警告 车机请求 /live.mp4 但 init segment 还没生成（缺 IDR）")
        }
    }

    /// 引擎每出一个 MP4 分片调一次。
    ///
    /// 这里**不能丢帧**：MP4 分片是 moof+mdat 的严格序列，少一个 moof 后面的图全错。
    /// 所以读得慢就积压在 pending 里，而不是像 TS 那样丢旧数据保实时。
    /// 积压上限 4MB（约 12 秒 720p），超了才断开让车机重连——总比推一段错位的流强。
    func pushMP4(_ fragment: Data) {
        guard !fragment.isEmpty else { return }
        var toSend: [(Client, Data)] = []
        var kill: [Client] = []
        lock.lock()
        for c in clients.values where c.headersSent && c.isLiveMP4 {
            c.pending.append(fragment)
            if c.pending.count > 4 * 1024 * 1024 {
                kill.append(c)
                continue
            }
            if !c.inFlight {
                c.inFlight = true
                toSend.append((c, c.pending))
                c.pending.removeAll(keepingCapacity: true)
            }
        }
        lock.unlock()
        for c in kill { close(c.conn, reason: "积压超限") }
        for (c, chunk) in toSend { write(c, chunk) }
    }

    /// 引擎每出一段 TS 调一次（只喂 /live.ts 的客户端）
    func push(_ ts: Data) {
        guard !ts.isEmpty else { return }
        var toSend: [(Client, Data)] = []
        lock.lock()
        for c in clients.values where c.headersSent && c.isLiveTS {
            if c.pending.count > 2 * 1024 * 1024 {
                c.pending.removeAll(keepingCapacity: true)   // 读得慢就丢旧数据保实时
            }
            c.pending.append(ts)
            if !c.inFlight {
                c.inFlight = true
                toSend.append((c, c.pending))
                c.pending.removeAll(keepingCapacity: true)
            }
        }
        lock.unlock()
        for (c, chunk) in toSend { write(c, chunk) }
    }

    private func write(_ c: Client, _ chunk: Data) {
        var frame = Data(String(format: "%X\r\n", chunk.count).utf8)
        frame.append(chunk)
        frame.append(Data("\r\n".utf8))
        addSent(c, chunk.count)
        c.conn.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self = self else { return }
            if error != nil { self.close(c.conn, reason: "write err"); return }
            var next: Data?
            self.lock.lock()
            if c.pending.isEmpty {
                c.inFlight = false
            } else {
                next = c.pending
                c.pending.removeAll(keepingCapacity: true)
            }
            self.lock.unlock()
            if let n = next, !n.isEmpty {
                self.write(c, n)
            } else if next != nil {
                self.lock.lock(); c.inFlight = false; self.lock.unlock()
            }
        })
    }
}
