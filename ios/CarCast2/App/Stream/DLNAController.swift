import Foundation

/// 串行闸门：同一时刻只放一个 SOAP 请求过去。
///
/// 为什么必须有：车机那侧的 UPnP 服务是**单连接**的。我们这边同时在跑
///   - 推段：SetAVTransportURI / Play
///   - 轮询：GetTransportInfo 每秒一次
///   - 排队：SetNextAVTransportURI
/// 三路并发打到同一个 controlURL 时，车机会直接掐掉其中一条，
/// URLSession 报的就是 `NSURLErrorDomain -1005 网络连接已中断`——
/// 用户看到的「投屏失败」很可能就是它，而不是码流有问题。
///
/// 用一个先进先出的续体队列实现，调用方 `await acquire()`、用完 `release()`。
/// 不要用 NSLock：跨 await 持锁就是死锁。
final class AsyncGate {
    private let lock = NSLock()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        lock.lock()
        if !busy {
            busy = true
            lock.unlock()
            return
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            waiters.append(c)
            lock.unlock()
        }
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            busy = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}

/// DLNA 控制点：解析 LOCATION XML → 探测 Sink 能力 → SOAP AVTransport 推流。
/// 兼容策略（对齐 OpenXPlay-Stream 的实测经验）：
///  - SetAVTransportURI 带 DIDL-Lite metadata 失败时，去掉 metadata 重试
///  - Play 遇到 UPnP 错误码 701（Transition not available）时重试数次
///  - ConnectionManager GetProtocolInfo 只做诊断，不因 Sink 不宣告 video/mp2t 就放弃
///  - 所有 SOAP 请求串行化；传输层瞬时错误（-1005/-1001/-1009）换新连接重试
final class DLNAController {
    struct Renderer {
        let location: String
        let friendlyName: String
        let serviceType: String
        let controlURL: String
        var connectionURL: String?
    }

    var renderer: Renderer?
    /// Sink 宣告的 SinkProtocolInfo，仅用于日志/诊断
    private(set) var sinkProtocolInfo: String = ""
    private let session: URLSession
    private var lastError: String = ""
    /// SOAP 串行闸门：车机侧只吃单连接，并发会被掐
    private let gate = AsyncGate()
    /// 诊断用：累计的 SOAP 失败计数，UI 显示
    private(set) var soapFailures = 0
    private(set) var lastSoapNote = ""

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 8
        cfg.waitsForConnectivity = false
        // 每个 host 只留一条连接、禁用流水线：车机那侧的 HTTP 服务是极简实现，
        // 多条连接或连接复用都会让它把其中一条悄悄关掉，
        // URLSession 报的就是 -1005「网络连接已中断」。
        cfg.httpMaximumConnectionsPerHost = 1
        cfg.httpShouldUsePipelining = false
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        session = URLSession(configuration: cfg)
    }

    // MARK: - 描述文档

    func fetchRenderer(from location: String, completion: @escaping (Renderer?) -> Void) {
        guard let url = URL(string: location) else { completion(nil); return }
        session.dataTask(with: url) { [weak self] data, _, _ in
            guard let self = self, let data = data else { completion(nil); return }
            completion(self.parseDescription(data, location: location))
        }.resume()
    }

    // MARK: - 直连探测（SSDP 组播不通时的主路径）

    /// 常见 UPnP 设备描述路径
    static let descriptionPaths = [
        "/description.xml", "/rootDesc.xml", "/upnp/description.xml",
        "/DeviceDescription.xml", "/desc.xml", "/dmr.xml", "/",
    ]

    /// 常见 DLNA 服务端口
    static let candidatePorts = [80, 49152, 49153, 8080, 9197]

    private lazy var probeSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.2
        cfg.timeoutIntervalForResource = 1.8
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: cfg)
    }()

    /// 直接对一个 IP 拉设备描述，拿到 AVTransport 服务就返回。
    /// iOS 个人热点默认不转发 SSDP 组播，这条路是热点场景的唯一出路。
    func probeHost(_ host: String, ports: [Int] = candidatePorts,
                   paths: [String] = descriptionPaths) async -> Renderer? {
        for port in ports {
            for path in paths {
                guard let url = URL(string: "http://\(host):\(port)\(path)") else { continue }
                guard let (data, resp) = try? await probeSession.data(from: url),
                      let http = resp as? HTTPURLResponse,
                      http.statusCode == 200, data.count > 64 else { continue }
                if let r = parseDescription(data, location: url.absoluteString) {
                    return r
                }
            }
        }
        return nil
    }

    struct ProbeNote {
        let url: String
        let status: Int
        let bytes: Int
        let head: String
    }

    /// 诊断用：把每个探测点的状态码和响应首段抓回来，截图就能定位问题
    func diagnose(_ host: String, ports: [Int] = [80, 49152, 49153],
                  paths: [String] = Array(descriptionPaths.prefix(4))) async -> [ProbeNote] {
        var notes: [ProbeNote] = []
        for port in ports {
            for path in paths {
                guard let url = URL(string: "http://\(host):\(port)\(path)") else { continue }
                do {
                    let (data, resp) = try await probeSession.data(from: url)
                    let http = resp as? HTTPURLResponse
                    let head = String(data: data.prefix(100), encoding: .utf8)?
                        .replacingOccurrences(of: "\r", with: " ")
                        .replacingOccurrences(of: "\n", with: " ") ?? ""
                    notes.append(ProbeNote(url: url.absoluteString,
                                           status: http?.statusCode ?? -1,
                                           bytes: data.count, head: head))
                } catch {
                    notes.append(ProbeNote(url: url.absoluteString,
                                           status: -2, bytes: 0,
                                           head: "\(error.localizedDescription)"))
                }
            }
        }
        return notes
    }

    func parseDescription(_ xml: Data, location: String) -> Renderer? {
        let parser = XMLParser(data: xml)
        let d = DescriptionDelegate(baseURL: URL(string: location))
        parser.delegate = d
        guard parser.parse(), let desc = d.result,
              let av = desc.services.first(where: { $0.contains("AVTransport") }),
              let control = d.controlURLs[av] else { return nil }
        let connType = desc.services.first(where: { $0.contains("ConnectionManager") })
        let connURL = connType.flatMap { d.controlURLs[$0] }
        return Renderer(location: location, friendlyName: desc.friendlyName,
                        serviceType: av,
                        controlURL: DLNAController.rehost(control, like: location),
                        connectionURL: connURL.map { DLNAController.rehost($0, like: location) })
    }

    /// 车机常在描述文档里写自己另一张网卡的地址（比如 192.168.1.5），
    /// 而我们是从热点段 172.20.10.x 摸进去的。把 controlURL 的主机改成我们实际能到的那个，
    /// 否则 SOAP 会打到不可达的地址上。
    static func rehost(_ serviceURL: String, like location: String) -> String {
        guard let loc = URL(string: location), let locHost = loc.host,
              let u = URL(string: serviceURL), let sHost = u.host else { return serviceURL }
        if sHost == locHost || sHost.hasPrefix("127.") || sHost == "localhost" {
            return serviceURL
        }
        var comps = URLComponents(url: u, resolvingAgainstBaseURL: false)
        comps?.host = locHost
        if let locPort = loc.port, u.port == nil || u.port == 80 {
            comps?.port = locPort
        }
        return comps?.url?.absoluteString ?? serviceURL
    }

    // MARK: - 能力探测（诊断）

    func probeSink() async {
        guard let r = renderer, let conn = r.connectionURL, let url = URL(string: conn) else { return }
        let connType = "urn:schemas-upnp-org:service:ConnectionManager:1"
        do {
            let xml = try await soap(url: url, service: connType, action: "GetProtocolInfo", args: [:])
            sinkProtocolInfo = DLNAController.tagValue(xml, "Sink") ?? ""
        } catch {
            sinkProtocolInfo = "probe failed: \(error)"
        }
    }

    // MARK: - 推流

    /// 把流地址交给车机；返回即表示已被接收。抛错则整体失败。
    /// mime 决定 DIDL 里声明的 protocolInfo：HLS 用 application/vnd.apple.mpegurl，
    /// 连续流用 video/mp2t。带 metadata 失败会自动去掉 metadata 重试（部分车机不认 DIDL）。
    func startCast(url streamURL: String, mime: String = "video/mp2t",
                   title: String = "CarPlay") async throws {
        guard let r = renderer, let ctl = URL(string: r.controlURL) else { throw DLError.noRenderer }
        let meta = DLNAController.didl(title: title, url: streamURL, mime: mime)

        do {
            _ = try await soap(url: ctl, service: r.serviceType, action: "SetAVTransportURI",
                               args: ["InstanceID": "0", "CurrentURI": streamURL,
                                      "CurrentURIMetaData": meta])
        } catch {
            lastError = "SetAVTransportURI(meta) -> \(error)"
            _ = try await soap(url: ctl, service: r.serviceType, action: "SetAVTransportURI",
                               args: ["InstanceID": "0", "CurrentURI": streamURL,
                                      "CurrentURIMetaData": ""])
        }

        var attempt = 0
        while true {
            do {
                _ = try await soap(url: ctl, service: r.serviceType, action: "Play",
                                   args: ["InstanceID": "0", "Speed": "1"])
                break
            } catch let DLError.soapFault(code, desc) where code == 701 && attempt < 3 {
                attempt += 1
                lastError = "Play 701 \(desc) retry \(attempt)"
                try? await Task.sleep(nanoseconds: 800_000_000)
            } catch {
                throw error
            }
        }
    }

    func stopCast() async {
        guard let r = renderer, let ctl = URL(string: r.controlURL) else { return }
        _ = try? await soap(url: ctl, service: r.serviceType, action: "Stop", args: ["InstanceID": "0"])
    }

    /// 把下一段排进播放队列（DLNA 的无缝衔接机制）。
    ///
    /// 车机是文件式播放器：一段播完它就是 STOPPED，画面会停。标准 DLNA 给了
    /// `SetNextAVTransportURI` —— 先把下一段挂上去，当前段放完车机自己切过去，
    /// 中间没有一次 SetAVTransportURI 的空档。比"定时重推"顺得多。
    ///
    /// 不支持这个 action 的机器会返回 401/501，由调用方退回定时重推。
    func queueNext(url streamURL: String, mime: String = "video/mp4",
                   title: String = "CarCast") async throws {
        guard let r = renderer, let ctl = URL(string: r.controlURL) else { throw DLError.noRenderer }
        let meta = DLNAController.didl(title: title, url: streamURL, mime: mime)
        do {
            _ = try await soap(url: ctl, service: r.serviceType, action: "SetNextAVTransportURI",
                               args: ["InstanceID": "0", "NextURI": streamURL,
                                      "NextURIMetaData": meta])
        } catch {
            lastError = "SetNextAVTransportURI -> \(error)"
            _ = try await soap(url: ctl, service: r.serviceType, action: "SetNextAVTransportURI",
                               args: ["InstanceID": "0", "NextURI": streamURL,
                                      "NextURIMetaData": ""])
        }
    }

    /// 当前正在播的 URI。用来判断车机到底播到第几段了——不能靠猜。
    func currentTrackURI() async -> String? {
        guard let r = renderer, let ctl = URL(string: r.controlURL) else { return nil }
        guard let xml = try? await soap(url: ctl, service: r.serviceType,
                                       action: "GetPositionInfo", args: ["InstanceID": "0"]) else { return nil }
        return DLNAController.tagValue(xml, "TrackURI")
            ?? DLNAController.tagValue(xml, "AbsTime")
    }

    /// 部分车机播到一半会自己停，用这个探活
    func transportState() async -> String? {
        guard let r = renderer, let ctl = URL(string: r.controlURL) else { return nil }
        guard let xml = try? await soap(url: ctl, service: r.serviceType,
                                       action: "GetTransportInfo", args: ["InstanceID": "0"]) else { return nil }
        guard let range = xml.range(of: "<CurrentTransportState>") else { return nil }
        let tail = xml[range.upperBound...]
        return String(tail.prefix(while: { $0 != "<" }))
    }

    var errorDescription: String { lastError }

    // MARK: - SOAP

    private func soap(url: URL, service: String, action: String,
                      args: [String: String]) async throws -> String {
        let params = args.map { "<\($0.key)>\(DLNAController.escape($0.value))</\($0.key)>" }.joined()
        let body = "<?xml version=\"1.0\" encoding=\"utf-8\"?>" +
            "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" " +
            "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body>" +
            "<u:\(action) xmlns:u=\"\(service)\">\(params)</u:\(action)>" +
            "</s:Body></s:Envelope>"

        // 串行化 + 瞬时错误重试
        await gate.acquire()
        defer { gate.release() }

        var attempt = 0
        while true {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
            req.setValue("\"\(service)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
            // keep-alive 而不是 Close：车机的单连接服务对反复建连更敏感，
            // 但每条连接只用一次也会让它进入一个"连接已断但会话还在"的状态。
            req.setValue("keep-alive", forHTTPHeaderField: "Connection")
            req.httpBody = body.data(using: .utf8)

            do {
                let (data, resp) = try await send(req)
                let text = String(data: data, encoding: .utf8) ?? ""
                guard let http = resp as? HTTPURLResponse else {
                    throw DLError.soapFailed(text)
                }
                if http.statusCode == 500 || text.contains("<UPnPError") {
                    let code = DLNAController.tagValue(text, "errorCode").flatMap { Int($0) } ?? -1
                    let desc = DLNAController.tagValue(text, "errorDescription") ?? ""
                    throw DLError.soapFault(code, desc.isEmpty ? text : desc)
                }
                guard (200..<300).contains(http.statusCode) else {
                    throw DLError.soapFailed(text)
                }
                return text
            } catch let e as URLError where Self.isTransient(e.code) && attempt < 2 {
                // -1005 连接中断 / -1001 超时 / -1009 无网络：车机把我们这条连接掐了。
                // 换一条新连接重试——实测这类错误下一次就来。
                attempt += 1
                soapFailures += 1
                lastSoapNote = "\(action) 传输层 \(e.code.rawValue) 重试 \(attempt)"
                try? await Task.sleep(nanoseconds: UInt64(300_000_000 * attempt))
                continue
            } catch {
                soapFailures += 1
                lastSoapNote = "\(action) 失败：\(error)"
                throw error
            }
        }
    }

    /// URLSession 包装成 async，并且每类错误都带上原始码
    private func send(_ req: URLRequest) async throws -> (Data, URLResponse) {
        try await withCheckedThrowingContinuation {
            (cont: CheckedContinuation<(Data, URLResponse), Error>) in
            session.dataTask(with: req) { data, resp, err in
                if let err = err { cont.resume(throwing: err) }
                else if let data = data, let resp = resp { cont.resume(returning: (data, resp)) }
                else {
                    cont.resume(throwing: URLError(
                        .cannotParseResponse,
                        userInfo: [NSLocalizedDescriptionKey: "空响应"]))
                }
            }.resume()
        }
    }

    /// 传输层瞬时错误：重连有意义的
    private static func isTransient(_ code: URLError.Code) -> Bool {
        switch code {
        case .networkConnectionLost, .timedOut, .notConnectedToInternet,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    private static func tagValue(_ xml: String, _ tag: String) -> String? {
        guard let open = xml.range(of: "<\(tag)>") else { return nil }
        let tail = xml[open.upperBound...]
        guard let close = tail.range(of: "</\(tag)>") else { return nil }
        return String(tail[..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// DIDL-Lite 元数据：告诉车机这是一路 HTTP 流
    static func didl(title: String, url: String, mime: String = "video/mp2t") -> String {
        let features = "DLNA.ORG_OP=00;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
        let cls = mime.contains("mpegurl") ? "object.item.videoItem" : "object.item.videoItem"
        return "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" " +
            "xmlns:dc=\"http://purl.org/dc/elements/1.1/\" " +
            "xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\">" +
            "<item id=\"carcast-0\" parentID=\"-1\" restricted=\"1\">" +
            "<dc:title>\(escape(title))</dc:title>" +
            "<upnp:class>\(cls)</upnp:class>" +
            "<res protocolInfo=\"http-get:*:\(mime):\(features)\">\(escape(url))</res>" +
            "</item></DIDL-Lite>"
    }

    enum DLError: Error, CustomStringConvertible {
        case noRenderer
        case soapFailed(String)
        case soapFault(Int, String)

        var description: String {
            switch self {
            case .noRenderer: return "未选择车机"
            case .soapFailed(let s): return "SOAP 失败: \(s.prefix(160))"
            case .soapFault(let c, let d): return "UPnP \(c): \(d)"
            }
        }
    }
}

private final class DescriptionDelegate: NSObject, XMLParserDelegate {
    struct Desc { var friendlyName = ""; var services: [String] = [] }
    let baseURL: URL?
    var result: Desc?
    var controlURLs: [String: String] = [:]
    private var currentServiceType = ""
    private var pendingControl = ""
    private var text = ""
    init(baseURL: URL?) { self.baseURL = baseURL }

    func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        text = ""
        if e == "device" && result == nil { result = Desc() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "friendlyName":
            if (result?.friendlyName ?? "").isEmpty { result?.friendlyName = value }
        case "serviceType":
            currentServiceType = value
        case "controlURL":
            pendingControl = value
        case "service":
            if !currentServiceType.isEmpty, !pendingControl.isEmpty {
                if let base = baseURL, let u = URL(string: pendingControl, relativeTo: base) {
                    controlURLs[currentServiceType] = u.absoluteString
                }
                result?.services.append(currentServiceType)
            }
            currentServiceType = ""; pendingControl = ""
        default: break
        }
    }
}
