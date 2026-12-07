import Foundation
import UIKit
import CoreMedia
import Combine
import ReplayKit
#if canImport(Darwin)
import Darwin
#endif

/// 引擎：接收广播扩展送来的 H.264 → MPEG-TS → 本地 HTTP → DLNA 推给车机。
/// 屏幕内容是 iPhone 真实画面（ReplayKit 全屏捕获），不是自绘 UI。
final class StreamEngine: ObservableObject {
    @Published var status = "未启动"
    @Published var detail = ""
    @Published var devices: [String] = []
    @Published var connectedRenderer = ""
    @Published var running = false
    @Published var broadcasting = false
    @Published var manualIP = ""
    @Published var fps: Double = 0
    @Published var mode = "TS"
    @Published var frames: Int64 = 0

    private let muxer = TSMuxer(fps: 30)
    private let segmenter = HLSSegmenter(fps: 30)
    private let streamServer = LiveStreamServer(port: 8080)
    private let frameServer = FrameLinkServer()
    private let dlna = DLNAController()
    private let discovery = UDPDiscovery()

    private var transportWatch: Timer?
    private var ticker: Timer?
    private var lastFrameAt = CFAbsoluteTimeGetCurrent()
    private var framesThisSecond = 0
    private var frameTotal: Int64 = 0
    private var hlsURL = ""
    private var liveURL = ""
    private var sampleURL = ""

    /// 30fps 是上限：扩展已经节流过，这里只补一次关键帧节拍
    private var keyframeTick = 0

    init() {
        streamServer.segmenter = segmenter
    }

    private func ui(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    // MARK: - 生命周期

    func start() {
        guard !running else { return }
        running = true
        ui { self.status = "启动中…" }
        UIApplication.shared.isIdleTimerDisabled = true

        let ip = UDPDiscovery.preferredIPv4()
        liveURL = "http://\(ip):8080/live.ts"
        hlsURL = "http://\(ip):8080/live.m3u8"
        sampleURL = "http://\(ip):8080/sample.mp4"
        ui { self.detail = "推流地址 \(self.liveURL)" }

        // 测试片：让车机先能播一段普通 MP4，把“链路”和“直播流格式”两个变量拆开
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            if let f = try? SampleMovie.build() {
                self.streamServer.sampleFile = f
            }
        }

        frameServer.onFrame = { [weak self] annexB, isKey in
            guard let self = self else { return }
            let ts = self.muxer.feed(annexB, keyframe: isKey)
            self.segmenter.push(ts, keyframe: isKey)
            self.streamServer.push(ts)

            if isKey { self.keyframeTick = 0 }
            self.frameTotal += 1
            self.framesThisSecond += 1
            let now = CFAbsoluteTimeGetCurrent()
            if now - self.lastFrameAt >= 1.0 {
                let v = Double(self.framesThisSecond) / (now - self.lastFrameAt)
                let total = self.frameTotal
                self.framesThisSecond = 0
                self.lastFrameAt = now
                self.ui {
                    self.fps = (v * 10).rounded() / 10
                    self.frames = total
                }
            }
        }

        frameServer.onClientCount = { [weak self] n in
            guard let self = self else { return }
            self.ui { self.broadcasting = n > 0 }
            if n > 0 {
                self.ui { self.status = "屏幕捕获已接入，等待车机…" }
            }
        }

        do {
            try frameServer.start()
        } catch {
            ui {
                self.status = "接收端口启动失败"
                self.detail = "\(error)（19999 被占用）"
                self.running = false
            }
            return
        }

        do {
            try streamServer.start()
        } catch {
            frameServer.stop()
            ui {
                self.status = "HTTP 服务启动失败"
                self.detail = "\(error)（8080 被占用）"
                self.running = false
            }
            return
        }

        ui { self.status = "服务已就绪，请开始屏幕广播" }
        discoverAndCast()
        startKeyframeTicker()
    }

    func stop() {
        running = false
        transportWatch?.invalidate(); transportWatch = nil
        ticker?.invalidate(); ticker = nil
        frameServer.stop()
        streamServer.stop()
        discovery.stop()
        segmenter.reset()
        Task { await dlna.stopCast() }
        UIApplication.shared.isIdleTimerDisabled = false
        ui {
            self.status = "已停止"
            self.detail = ""
            self.connectedRenderer = ""
            self.fps = 0
            self.broadcasting = false
            self.frames = 0
        }
    }

    /// 每秒打一次节拍：若这秒完全没有关键帧，主动提示重连（广播流无法反向请求 IDR，
    /// 只能靠车机侧重连 / 重推 URI 来重新对齐）
    private func startKeyframeTicker() {
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, self.running else { return }
            self.keyframeTick += 1
            if self.keyframeTick == 6, self.broadcasting {
                // 6 秒没关键帧，说明广播可能卡住了
                self.ui { self.status = "画面停滞，尝试重新推流" }
                Task { await self.recast() }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    // MARK: - 广播控制

    func openBroadcastPicker() {
        DispatchQueue.main.async {
            let picker = RPSystemBroadcastPickerView(
                frame: CGRect(x: 0, y: 0, width: 44, height: 44))
            picker.preferredExtension = "dev.carmode.carcast2.broadcast"
            picker.showsMicrophoneButton = false
            for sub in picker.subviews {
                if let btn = sub as? UIButton {
                    btn.sendActions(for: .allTouchEvents)
                    break
                }
            }
        }
    }

    // MARK: - 发现与投送

    func discover() {
        discoverAndCast()
    }

    private func discoverAndCast() {
        let extra = manualIP.trimmingCharacters(in: .whitespaces)
        ui { self.status = "正在发现车机…" }
        discovery.discover(timeout: 5,
                           unicastTargets: extra.isEmpty ? [] : [extra]) { [weak self] locations in
            guard let self = self, self.running else { return }
            if !locations.isEmpty {
                self.ui { self.devices = locations }
                self.ui { self.status = "发现 \(locations.count) 台，正在连接…" }
                let ordered = self.sortByLikelihood(locations)
                self.cast(to: ordered[0], remaining: Array(ordered.dropFirst()))
                return
            }
            // SSDP 没回应（iOS 个人热点不转发组播）：改走网段扫描 / 手填 IP 直连
            self.ui {
                self.status = "组播未响应，改用网段扫描…"
                self.detail = "iOS 个人热点不转发 SSDP，这一步改按 IP 直探车机"
            }
            Task { await self.sweepAndCast(manual: extra) }
        }
    }

    /// 手填 IP 优先；否则扫本网段里最可能的车机地址，逐个拉设备描述
    private func sweepAndCast(manual: String) async {
        var hosts: [String] = []
        if !manual.isEmpty { hosts.append(manual) }

        if hosts.isEmpty {
            let myIP = UDPDiscovery.preferredIPv4()
            let parts = myIP.split(separator: ".")
            if parts.count == 4 {
                let prefix = "\(parts[0]).\(parts[1]).\(parts[2])"
                // 热点场景：iPhone 是 .1，客户端在 .2 起；
                // 车机常见还会自己占一个段，两边都扫
                for i in 2...30 { hosts.append("\(prefix).\(i)") }
                if prefix.hasPrefix("172.20.10") {
                    // iOS 热点固定段，客户端范围 2..14
                    hosts = (2...14).map { "172.20.10.\($0)" }
                }
            }
        }

        guard !hosts.isEmpty else {
            ui {
                self.status = "未发现车机"
                self.detail = "没有可扫的网段；请在下方手填车机 IP 后点连接"
            }
            return
        }

        ui { self.status = "直探 \(hosts.count) 个地址…" }

        var found: [DLNAController.Renderer] = []
        await withTaskGroup(of: DLNAController.Renderer?.self) { group in
            var iterator = hosts.makeIterator()
            // 并发 6 个，避免把车机打懵也避免太慢
            for _ in 0..<min(6, hosts.count) {
                if let h = iterator.next() {
                    group.addTask { [weak self] in
                        await self?.dlna.probeHost(h)
                    }
                }
            }
            for await r in group {
                if let r = r { found.append(r) }
                if let h = iterator.next() {
                    group.addTask { [weak self] in
                        await self?.dlna.probeHost(h)
                    }
                }
            }
        }

        guard let first = found.first else {
            ui {
                self.status = "没找到 DLNA 接收端"
                self.detail = "扫了 \(hosts.count) 个地址都没拿到 AVTransport 描述；请手填车机 IP，或在车机上先打开投屏界面"
            }
            return
        }

        ui {
            self.devices = found.map { $0.location }
            self.status = "直探到 \(found.count) 台，正在连接…"
        }
        dlna.renderer = first
        ui {
            self.connectedRenderer = first.friendlyName
            self.status = "正在连接 \(first.friendlyName)…"
        }
        await startStreaming(renderer: first, remaining: found.dropFirst().map { $0.location })
    }

    func connect(to location: String) {
        cast(to: location, remaining: [])
    }

    /// 只推测试片（普通 MP4，有 Content-Length）。
    /// 车机能播 → 发现/SOAP/HTTP 全通，问题只在直播流；
    /// 车机不能播 → 它不接受第三方推送，得换思路。
    func playSample() async {
        guard dlna.renderer != nil || !manualIP.isEmpty else {
            ui {
                self.status = "先点启动"
                self.detail = "需要先启动服务（占住 8080），再推测试片"
            }
            return
        }
        if streamServer.sampleFile == nil {
            ui { self.status = "正在生成测试片…" }
            for _ in 0..<40 where streamServer.sampleFile == nil {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if streamServer.sampleFile == nil {
                    if let f = try? SampleMovie.build() { streamServer.sampleFile = f }
                }
            }
        }
        guard streamServer.sampleFile != nil else {
            ui {
                self.status = "测试片生成失败"
                self.detail = "拿不到 /sample.mp4，见控制台日志"
            }
            return
        }
        let target = manualIP.trimmingCharacters(in: .whitespaces)
        if dlna.renderer == nil, !target.isEmpty {
            if let r = await dlna.probeHost(target) {
                dlna.renderer = r
                ui { self.connectedRenderer = r.friendlyName }
            }
        }
        guard let r = dlna.renderer else {
            ui {
                self.status = "还没连上车机"
                self.detail = "先在设备列表点一台，或手填车机 IP"
            }
            return
        }
        do {
            try await dlna.startCast(url: sampleURL, mime: "video/mp4", title: "CarCast 测试片")
            ui {
                self.mode = "测试片"
                self.status = "已推测试片给 \(r.friendlyName)"
                self.detail = self.sampleURL
            }
        } catch {
            ui {
                self.status = "测试片推送失败"
                self.detail = "\(error)"
            }
        }
    }

    /// 诊断：对着手填 IP 或本机网关跑一遍探测，把每个 URL 的状态码摊开
    func diagnose() async {
        let target = manualIP.trimmingCharacters(in: .whitespaces)
        let myIP = UDPDiscovery.preferredIPv4()
        let host = target.isEmpty ? myIP : target
        ui {
            self.status = "诊断 \(host)…"
            self.detail = "正在探测 80 / 49152 / 49153 的常见描述路径"
        }

        var lines: [String] = []
        lines.append("本机地址: \(myIP)")
        lines.append("全部网卡: " + UDPDiscovery.localIPv4Addresses().joined(separator: ", "))
        lines.append("HTTP 端口: 8080   帧端口: 19999")
        lines.append("——")

        // 先确认自己的服务活着
        if let u = URL(string: "http://127.0.0.1:8080/") {
            if let (d, _) = try? await URLSession.shared.data(from: u) {
                lines.append("OK  本机 HTTP 服务在线 (\(d.count)B)")
            } else {
                lines.append("ERR 本机 HTTP 服务不通，先点“启动”")
            }
        }
        lines.append("——")

        let notes = await dlna.diagnose(host)
        var denied = false
        for n in notes {
            let tag = n.status == 200 ? "OK " : (n.status == -2 ? "ERR" : "\(n.status)")
            lines.append("\(tag) \(n.url)  \(n.bytes)B")
            if !n.head.isEmpty { lines.append("     \(n.head.prefix(70))") }
            let low = n.head.lowercased()
            if low.contains("prohibited") || low.contains("offline")
                || low.contains("not permitted") || low.contains("-1009") {
                denied = true
            }
        }

        lines.append("——")
        if denied {
            lines.append("判定：本地网络权限被拒。去 设置 → 隐私与安全性 → 本地网络")
            lines.append("打开 CarCast 2 的开关，然后杀掉 App 重开。")
        } else if notes.contains(where: { $0.status == 200 }) {
            lines.append("判定：网络可达但没有 AVTransport 描述，")
            lines.append("可能是端口/路径不对，把上面 OK 那行的内容发我。")
        } else {
            lines.append("判定：目标地址完全不可达。若 \(host) 是网关，")
            lines.append("说明车机不在同一网段，请填车机的实际 IP。")
        }

        let text = lines.joined(separator: "\n")
        ui {
            self.status = "诊断完成"
            self.detail = text
        }
    }

    private func sortByLikelihood(_ locations: [String]) -> [String] {
        locations.sorted { a, b in
            score(URL(string: a)?.host ?? "") > score(URL(string: b)?.host ?? "")
        }
    }

    private func score(_ host: String) -> Int {
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return 0 }
        var s = 0
        if parts[3] == "1" { s += 10 }
        if host.hasPrefix("192.168.") { s += 5 }
        else if host.hasPrefix("10.") { s += 3 }
        else if host.hasPrefix("172.") { s += 1 }
        return s
    }

    private func cast(to location: String, remaining: [String]) {
        dlna.fetchRenderer(from: location) { [weak self] renderer in
            guard let self = self, self.running else { return }
            guard let r = renderer else {
                self.failOver(remaining, reason: "设备描述里没有 AVTransport 服务")
                return
            }
            self.dlna.renderer = r
            self.ui {
                self.connectedRenderer = r.friendlyName
                self.status = "正在连接 \(r.friendlyName)…"
            }
            Task { await self.startStreaming(renderer: r, remaining: remaining) }
        }
    }

    private func startStreaming(renderer: DLNAController.Renderer,
                                remaining: [String]) async {
        await dlna.probeSink()

        do {
            try await dlna.startCast(url: liveURL, mime: "video/mp2t", title: "iPhone")
            ui {
                self.mode = "TS"
                self.status = "已投屏：\(renderer.friendlyName)"
                self.detail = self.liveURL
            }
            startTransportWatch()
            return
        } catch {
            ui { self.detail = "连续 TS 失败，改试 HLS…" }
        }

        do {
            try await dlna.startCast(url: hlsURL,
                                     mime: "application/vnd.apple.mpegurl",
                                     title: "iPhone")
            ui {
                self.mode = "HLS"
                self.status = "已投屏：\(renderer.friendlyName)"
                self.detail = self.hlsURL
            }
            startTransportWatch()
        } catch {
            failOver(remaining, reason: "TS 与 HLS 都失败：\(error)")
        }
    }

    private func failOver(_ remaining: [String], reason: String) {
        if let next = remaining.first {
            ui {
                self.status = "换设备重试…"
                self.detail = reason
            }
            cast(to: next, remaining: Array(remaining.dropFirst()))
        } else {
            ui {
                self.status = "投屏失败"
                self.detail = reason
            }
        }
    }

    private func recast() async {
        guard let r = dlna.renderer else { return }
        let url = mode == "HLS" ? hlsURL : liveURL
        let mime = mode == "HLS" ? "application/vnd.apple.mpegurl" : "video/mp2t"
        try? await dlna.startCast(url: url, mime: mime, title: "iPhone")
        keyframeTick = 0
        _ = r
    }

    private func startTransportWatch() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.transportWatch?.invalidate()
            let t = Timer(timeInterval: 8, repeats: true) { [weak self] timer in
                guard let self = self, self.running else { timer.invalidate(); return }
                Task {
                    guard let state = await self.dlna.transportState() else { return }
                    if state == "STOPPED" || state == "NO_MEDIA_PRESENT" {
                        await self.recast()
                    }
                }
            }
            RunLoop.main.add(t, forMode: .common)
            self.transportWatch = t
        }
    }

    deinit {
        ticker?.invalidate()
        transportWatch?.invalidate()
        frameServer.stop()
        streamServer.stop()
    }
}
