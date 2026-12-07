import Foundation
import Network

/// 本地 HTTP 服务，同时提供两种拉流方式：
///
///   GET /live.m3u8     HLS 播放列表（推荐，车机兼容性最好）
///   GET /segN.ts       HLS 分片
///   GET /live.ts       连续 MPEG-TS（chunked，HLS 不行时的退路）
///   GET /             说明页，方便用浏览器验证服务是否活着
///
/// 车机连上来先读到完整的请求行再做路由；早期版本一连上就发 200，部分车机直接判失败。
final class LiveStreamServer {
    let port: UInt16
    private var listener: NWListener?
    private let lock = NSLock()
    private var clients: [ObjectIdentifier: Client] = [:]

    /// 分片器由引擎注入；nil 时只提供 /live.ts
    var segmenter: HLSSegmenter?

    /// 测试片（普通 MP4，带 Content-Length）。
    /// 先让车机播这个，用来判断“链路通不通”，与直播流格式无关。
    var sampleFile: URL?

    private final class Client {
        let conn: NWConnection
        var headersSent = false
        var isLiveTS = false
        var inFlight = false
        var pending = Data()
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
        lock.unlock()
        all.forEach { $0.conn.cancel() }
    }

    var clientCount: Int {
        lock.lock(); defer { lock.unlock() }
        return clients.values.filter { $0.headersSent }.count
    }

    // MARK: - 连接与路由

    private func accept(_ conn: NWConnection) {
        let c = Client(conn: conn)
        lock.lock(); clients[ObjectIdentifier(conn)] = c; lock.unlock()

        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.drop(conn)
            default: break
            }
        }
        conn.start(queue: .global())
        readRequest(c, buffer: Data())
    }

    private func drop(_ conn: NWConnection) {
        lock.lock()
        clients.removeValue(forKey: ObjectIdentifier(conn))
        lock.unlock()
        conn.cancel()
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

        switch path {
        case "/", "/index.html":
            let html = """
            <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
            <title>CarCast</title>
            <body style="font-family:-apple-system;background:#111;color:#eee;padding:24px">
            <h2>CarCast 正在推流</h2>
            <p>HLS：<a style="color:#4ec9a8" href="/live.m3u8">/live.m3u8</a></p>
            <p>连续 TS：<a style="color:#4ec9a8" href="/live.ts">/live.ts</a></p>
            <p>测试片：<a style="color:#4ec9a8" href="/sample.mp4">/sample.mp4</a></p>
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

        case "/live.ts":
            beginLiveTS(c, headOnly: method == "HEAD")

        case "/sample.mp4":
            guard let f = sampleFile, let data = try? Data(contentsOf: f) else {
                sendStatus(c, 404); return
            }
            // 部分车机会带 Range 头；不支持就回 200 全量，支持则回 206
            if let range = parseRange(request, total: data.count) {
                let slice = data.subdata(in: range)
                var head = "HTTP/1.1 206 Partial Content\r\n"
                head += "Content-Type: video/mp4\r\n"
                head += "Content-Length: \(slice.count)\r\n"
                head += "Content-Range: bytes \(range.lowerBound)-\(range.upperBound - 1)/\(data.count)\r\n"
                head += "Accept-Ranges: bytes\r\n"
                head += "Connection: close\r\n\r\n"
                var out = Data(head.utf8)
                if method != "HEAD" { out.append(slice) }
                c.conn.send(content: out, completion: .contentProcessed { [weak self] _ in
                    self?.drop(c.conn)
                })
            } else {
                var head = "HTTP/1.1 200 OK\r\n"
                head += "Content-Type: video/mp4\r\n"
                head += "Content-Length: \(data.count)\r\n"
                head += "Accept-Ranges: bytes\r\n"
                head += "Connection: close\r\n\r\n"
                var out = Data(head.utf8)
                if method != "HEAD" { out.append(data) }
                c.conn.send(content: out, completion: .contentProcessed { [weak self] _ in
                    self?.drop(c.conn)
                })
            }

        default:
            // /segN.ts
            if path.hasPrefix("/seg"), path.hasSuffix(".ts"),
               let seg = segmenter,
               let n = Int(path.dropFirst(4).dropLast(3)),
               let data = seg.segment(n) {
                send(c, status: "200 OK", type: "video/mp2t", body: data,
                     headOnly: method == "HEAD", cache: "max-age=30")
            } else if path == "/favicon.ico" {
                sendStatus(c, 404)
            } else {
                sendStatus(c, 404)
            }
        }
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
        c.conn.send(content: out, completion: .contentProcessed { [weak self] _ in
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
        c.conn.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self = self else { return }
            if error != nil { self.drop(c.conn); return }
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
