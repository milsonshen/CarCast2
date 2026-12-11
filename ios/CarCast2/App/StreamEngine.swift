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
    @Published var mode = "SEG"
    @Published var frames: Int64 = 0

    /// 本地解出来的「最新一段的首帧」，也就是我们要推给车机的那份字节的真实画面。
    /// 这是唯一能直接看出「推过去的到底是不是手机屏幕」的证据。
    @Published var latestThumb: UIImage?
    @Published var thumbNote = "还没有段"
    /// 缩略图刷新序号：解码是异步的，只让最后一次结果写回 UI，避免旧段覆盖新段
    private var thumbSeq = 0

    private let muxer = TSMuxer(fps: 30)
    private let fmp4 = FMP4Muxer()
    private let segmenter = HLSSegmenter(maxSegments: 8)
    /// 段长由设置页决定：换段越频繁，「一次 SetAVTransportURI 的空档」就越多。
    /// 车机如果对换段敏感，把它调长（6→10）比改代码更快见效。
    /// 用 var 而不是 let：段长是启动时读 UserDefaults 的，必须在 start() 里重建，
    /// 否则改了滑杆得杀 App 才生效。
    private var recorder = SegmentRecorder(segmentSeconds: StreamEngine.segmentSeconds,
                                           maxSeconds: StreamEngine.segmentSeconds * 2,
                                           keepSegments: 12,
                                           width: ScreenEncoder.canvasWidth,
                                           height: ScreenEncoder.canvasHeight,
                                           fps: StreamEngine.fps)
    private let streamServer = LiveStreamServer(port: 8080)
    private let frameServer = FrameLinkServer()
    private let dlna = DLNAController()
    private let discovery = UDPDiscovery()

    /// 存储键，和 ContentView 里的 @AppStorage 同一个
    static let segmentSecondsKey = "segmentSeconds"

    static var segmentSeconds: Double {
        let v = UserDefaults.standard.double(forKey: segmentSecondsKey)
        if v <= 0 { return 6.0 }
        return min(max(v, 3.0), 15.0)
    }

    /// 名义帧率。ScreenEncoder、SegmentRecorder、MP4SegmentWriter 三处必须一致：
    /// 分段封装靠它把 ReplayKit 的变帧率补成恒定帧率，任何一处对不上，
    /// moov 里的 stts 就整体错位，车机判文件坏。
    static let fps = 30

    /// 伪装段用的段号：大到不可能和真实录制段撞上。
    /// 真段编号从 0 开始，一次会话里不会到三位数，所以用它做哨兵是安全的。
    static let fakeSegmentIndex = 900

    /// 单段测试（伪装段 / 测真段）的自动退场计时器。
    ///
    /// 这两个按钮会把播放定格在一段上，方便看车机反应。但定格本身是**诊断态**，
    /// 不是正常状态：留在里面车机就一直播那一小段循环，永远接不上正在录的新画面。
    /// 所以放完给它一段时间，自动退回正常轮播。
    private var autoRearmTimer: Timer?

    private func scheduleAutoRearm(after seconds: Double = 12) {
        autoRearmTimer?.invalidate()
        autoRearmTimer = Timer.scheduledTimer(withTimeInterval: seconds,
                                             repeats: false) { [weak self] _ in
            guard let self, self.running, self.singleShot else { return }
            self.rearm()
        }
    }

    private var transportWatch: Timer?
    private var ticker: Timer?
    private var lastFrameAt = CFAbsoluteTimeGetCurrent()
    private var framesThisSecond = 0
    private var frameTotal: Int64 = 0
    private var hlsURL = ""
    private var liveURL = ""
    private var mp4URL = ""
    private var sampleURL = ""
    private var pipeTestURL = ""
    private var segmentBaseURL = ""

    // MARK: - 分段轮播状态
    //
    // 车机是文件式播放器：给它一段完整 MP4 它能放，放完就停。
    // 所以整条链路是"一段接一段地推"：段 N 就绪 → 推 URI → 车机拉完 → 推段 N+1。
    // 这中间只有一次 SetAVTransportURI 的空档（约 0.3~1s），比整条流不能播好得多。
    private var baseURL = ""
    /// 当前正在让车机播的段号
    private var currentSegment = -1
    /// 已经推给车机的最高段号（避免重复推同一段）
    private var pushedSegment = -1
    /// 已就绪但还没推出去的最新段
    private var pendingSegment = -1
    /// 已经用 SetNextAVTransportURI 排进队列、还没确认播放的段
    private var nextQueued = -1
    /// 本次段开始播放的时刻，用来判断什么时候该排下一段
    private var segPlayStart: CFAbsoluteTime = 0
    /// 段推送的串行锁，防止两段同时 SetAVTransportURI
    private var segmentCastBusy = false
    /// 单段定格：只推一次，不排下一段、不轮询传输状态。
    ///
    /// 分段轮播每一步都依赖"车机好好放完这一段"这个前提。这个前提一旦不成立，
    /// 换段时序本身就会变成干扰项——车机还在开文件，我们就把 URI 换掉了，
    /// 它报的是「播放失败」，而我们无从判断到底是文件坏还是被打断。
    /// 所以排查时先用这个开关把时序固定住，一次只看一个文件。
    private var singleShot = false
    /// 每段时长（由录制器回填，用来定时提前切下一段）
    private var lastSegmentDuration: Double = 5.0
    private var segmentTimer: Timer?

    /// 30fps 是上限：扩展已经节流过，这里只补一次关键帧节拍
    private var keyframeTick = 0

    /// 暂存的投送目标：等分片攒够再真正发 SetAVTransportURI。
    ///
    /// 之前是「发现车机 → 立刻推 URI」，但点“启动”时屏幕广播往往还没开始录
    /// —— 车机拿到 /live.ts 时流里一个字节都没有，它打开、等、超时，
    /// 直接报「播放失败 / 视频文件播放出错」。等广播起来数据再流过去时，
    /// 车机那边早已把这个 URI 判死了，不会再重试。
    /// 现在改成：先记下目标，等真正有 2 个完整分片再推 URI。
    private var pendingRenderer: DLNAController.Renderer?
    private var pendingRemaining: [String] = []
    /// 已经成功推过 URI 并进入播放态
    private var casted = false

    init() {
        streamServer.segmenter = segmenter
        streamServer.fmp4 = fmp4
        streamServer.recorder = recorder
        fmp4.onFragment = { [weak self] frag in
            self?.streamServer.pushMP4(frag)
        }
        fmp4.onInit = { [weak self] _ in
            // init 一变（新 IDR 重新出参数集），已在拉 MP4 的车机需要重连才能拿到新 moov，
            // 这里只记录，不主动踢——避免画面正常时把车机踢掉
            self?.streamServer.note("info fMP4 init segment 已生成 \(self?.fmp4.initSegment?.count ?? 0)B")
        }
        recorder.onSegment = { [weak self] index, data, duration in
            guard let self = self else { return }
            // 车机只会说"视频文件播放出错"。这行把盒子的真实形状打在 UI 上，
            // 和"能播的测试片"逐项对照就知道差在哪：盒子顺序、moov 位置、声明时长。
            self.streamServer.note(
                String(format: "段 #%d 就绪 %.2fs %.1fKB | %@",
                       index, duration, Double(data.count) / 1024,
                       MP4SegmentWriter.summarize(data)))
            self.onSegmentReady(index: index, duration: duration)
        }
        // 自检拦下的段：不推给车机，但必须在 UI 上露出来。
        // 车机只会说"视频文件播放出错"，这句话没有任何信息量；
        // 真正的原因在这里，而且是在手机本地测出来的，不用上车就能看到。
        recorder.onReject = { [weak self] index, reason in
            guard let self = self else { return }
            self.streamServer.note("拦下 段#\(index) \(reason)")
            self.ui {
                self.status = "段 #\(index) 自检未通过，已拦下"
                self.detail = reason + "\n\n这段不会推给车机。连续出现说明封装有问题，"
                    + "把这段截图发我。"
            }
        }
    }

    /// 重建录制器：段长是从 UserDefaults 读的，改了滑杆必须重建才生效。
    /// 回调也要重新绑——旧的 recorder 被换掉后，它的事件不会再有人收。
    private func rebuildRecorder() {
        let secs = StreamEngine.segmentSeconds
        let r = SegmentRecorder(segmentSeconds: secs, maxSeconds: secs * 2, keepSegments: 12,
                                width: ScreenEncoder.canvasWidth,
                                height: ScreenEncoder.canvasHeight,
                                fps: StreamEngine.fps)
        r.onSegment = { [weak self] index, data, duration in
            guard let self = self else { return }
            self.streamServer.note(
                String(format: "段 #%d 就绪 %.2fs %.1fKB | %@",
                       index, duration, Double(data.count) / 1024,
                       MP4SegmentWriter.summarize(data)))
            self.onSegmentReady(index: index, duration: duration)
        }
        r.onReject = { [weak self] index, reason in
            guard let self = self else { return }
            self.streamServer.note("拦下 段#\(index) \(reason)")
            self.ui {
                self.status = "段 #\(index) 自检未通过，已拦下"
                self.detail = reason + "\n\n这段不会推给车机。连续出现说明封装有问题，"
                    + "把这段截图发我。"
            }
        }
        recorder = r
        streamServer.recorder = r
        streamServer.note(String(format: "段长 %.1fs", secs))
    }

    private func ui(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    // MARK: - 生命周期

    func start() {
        // 已经在跑时不要直接 return。
        //
        // 之前这里是 `guard !running else { return }`，而「伪装段」会把 singleShot 置真。
        // 于是"先点伪装段 → 再点启动"这条路什么都不做：singleShot 卡在真，
        // 新录出来的真段全被 onSegmentReady 丢掉，车机就一直停在伪装段那个
        // 测试画面上循环——看起来像"投屏成功但画面不对"。
        if running {
            rearm()
            return
        }
        running = true
        // 每次启动都回到正常轮播：上一次若是伪装段测试，singleShot 还留着，
        // 不清掉的话新一轮会把所有段都当成"不换段"，表现成一放完就停。
        singleShot = false
        ui { self.status = "启动中…" }
        UIApplication.shared.isIdleTimerDisabled = true
        rebuildRecorder()

        let ip = UDPDiscovery.preferredIPv4()
        baseURL = "http://\(ip):8080"
        liveURL = "http://\(ip):8080/live.ts"
        hlsURL = "http://\(ip):8080/live.m3u8"
        mp4URL = "http://\(ip):8080/live.mp4"
        sampleURL = "http://\(ip):8080/sample.mp4"
        pipeTestURL = "http://\(ip):8080/pipetest.mp4"
        segmentBaseURL = "http://\(ip):8080/seg"
        ui { self.detail = "推流地址 \(self.segmentBaseURL)0.mp4" }

        // 测试片：让车机先能播一段普通 MP4，把“链路”和“直播流格式”两个变量拆开
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            if let f = try? SampleMovie.build() {
                self.streamServer.sampleFile = f
            }
            // 管线自检片：走和直播完全一样的封装路径（ScreenEncoder → MP4SegmentWriter）。
            // 车机能不能播它，直接判定故障是在封装链还是在投送时序。
            if let d = try? PipeTestMovie.build() {
                self.streamServer.pipeTestData = d
                self.streamServer.note("自检片就绪 \(d.count / 1024)KB")
            } else {
                self.streamServer.note("自检片生成失败")
            }
        }

        frameServer.onFrame = { [weak self] annexB, isKey, seconds in
            guard let self = self else { return }
            let ts = self.muxer.feed(annexB, keyframe: isKey, hostSeconds: seconds)
            self.segmenter.push(ts, keyframe: isKey, seconds: seconds)
            self.streamServer.push(ts)
            self.fmp4.feed(annexB, keyframe: isKey, seconds: seconds)
            // 主力：切段录完整 MP4，段就绪时由 onSegment 推给车机
            self.recorder.feed(annexB, keyframe: isKey, seconds: seconds)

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

            // 这条路现在由 recorder.onSegment → onSegmentReady 驱动，
            // 不再在收帧回调里直接推 URI：必须等一整段成品才推。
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

    /// 把投送状态机复位回"正常轮播"，但不动已经起好的服务（8080 / 19999 不重开）。
    ///
    /// 从「伪装段」这种一次性排查状态里退出来时走这里。关键动作有两个：
    /// 清掉注入的伪装段、把 singleShot 关掉——否则真段全被丢掉，车机永远
    /// 停在那个测试画面上循环，看起来却像投屏成功了。
    private func rearm() {
        autoRearmTimer?.invalidate(); autoRearmTimer = nil
        singleShot = false
        segmentTimer?.invalidate(); segmentTimer = nil
        transportWatch?.invalidate(); transportWatch = nil
        recorder.dropSegment(StreamEngine.fakeSegmentIndex)
        nextQueued = -1
        pendingSegment = -1
        pushedSegment = -1
        segmentCastBusy = false

        guard let renderer = dlna.renderer else {
            ui {
                self.mode = "SEG"
                self.status = "已在运行，但还没找到车机"
                self.detail = "点“重新发现”，或在上面的框里手填车机 IP"
            }
            return
        }
        casted = false
        currentSegment = -1
        pendingRenderer = renderer
        if let latest = recorder.latestIndex {
            ui {
                self.mode = "SEG"
                self.status = "已回到正常轮播"
                self.detail = "从第 \(latest) 段重新开始投送"
            }
            pushSegment(latest)
        } else {
            ui {
                self.mode = "SEG"
                self.status = "已回到正常轮播，等真段"
                self.detail = "点「开始屏幕广播」，录满第一段就会自动投送"
            }
        }
    }

    func stop() {
        running = false
        transportWatch?.invalidate(); transportWatch = nil
        segmentTimer?.invalidate(); segmentTimer = nil
        autoRearmTimer?.invalidate(); autoRearmTimer = nil
        singleShot = false
        ticker?.invalidate(); ticker = nil
        frameServer.stop()
        streamServer.stop()
        discovery.stop()
        segmenter.reset()
        fmp4.reset()
        recorder.flush()
        recorder.reset()
        pendingRenderer = nil
        pendingRemaining = []
        casted = false
        currentSegment = -1
        pushedSegment = -1
        pendingSegment = -1
        nextQueued = -1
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

    /// 每秒打一次节拍：分段模式靠关键帧活着，长时间没有 IDR 说明广播卡住了。
    /// 广播流无法反向请求 IDR，只能靠重推 URI 让车机重新对齐。
    private func startKeyframeTicker() {
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, self.running else { return }
            self.keyframeTick += 1
            if self.keyframeTick == 5, self.casted {
                // 5 秒没关键帧：不重推（重推也拿不到新 IDR），只提示
                self.ui { self.status = "画面停滞：广播可能已断开" }
                self.ui { self.detail = "上滑控制中心，在录屏控件里重新开始广播" }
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

    /// 只推"管线自检片"：走和直播**完全相同**的封装路径造出来的 MP4。
    ///
    /// 这是把故障范围砍一半的那一刀：
    ///   能播 → 封装链没问题，问题在投送时序（换段打断）或码流实时性
    ///   不能播 → 封装链产出的文件车机就不认，去改封装，别再动时序
    /// 它和 /sample.mp4 的差别只有一处：样本缓冲是我们自己造的（passthrough），
    /// 而测试片是 Apple 的 PixelBufferAdaptor 造的。
    func playPipeTest() async {
        guard dlna.renderer != nil || !manualIP.isEmpty else {
            ui {
                self.status = "先点启动"
                self.detail = "需要先启动服务（占住 8080），再推自检片"
            }
            return
        }
        if streamServer.pipeTestData == nil {
            ui { self.status = "正在生成自检片…" }
            for _ in 0..<80 where streamServer.pipeTestData == nil {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if streamServer.pipeTestData == nil {
                    if let d = try? PipeTestMovie.build() { streamServer.pipeTestData = d }
                }
            }
        }
        guard let data = streamServer.pipeTestData else {
            ui {
                self.status = "自检片生成失败"
                self.detail = "拿不到 /pipetest.mp4，见日志"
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
            try await dlna.startCast(url: pipeTestURL, mime: "video/mp4", title: "CarCast 自检片")
            ui {
                self.mode = "自检片"
                self.status = "已推自检片给 \(r.friendlyName)"
                self.detail = "\(self.pipeTestURL)  \(data.count / 1024)KB"
            }
        } catch {
            ui {
                self.status = "自检片推送失败"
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

        // 车机到底来没来拉流，以及拉了多少字节才断——这是分清"SOAP 没被接受"
        // 和"码流解不了"的唯一证据
        lines.append("—— 车机请求流水")
        let reqLog = streamServer.requestLog
        if reqLog.isEmpty {
            lines.append("(空) 车机没有向本机 8080 发起任何请求")
            lines.append("→ 问题在 SetAVTransportURI：车机没接受这个 URI，")
            lines.append("  或它拉流的地址不是 \(myIP)")
        } else {
            lines.append(contentsOf: reqLog)
            lines.append("→ 看到 /live.mp4 且字节数在涨 = 车机在吃 MP4 流；")
            lines.append("→ 只看到 /live.m3u8 没看到 /segN.ts = 车机不认播放列表；")
            lines.append("→ 看到请求但字节数很小就断 = 码流解不了（格式/Level/时间戳）。")
        }
        lines.append("——")
        lines.append("分段录制: 已产出 \(recorder.produced) 段，可访问 \(recorder.readyCount) 段")
        let inv = recorder.inventory()
        if inv.isEmpty {
            lines.append("(没有通过自检的段)")
        } else {
            for s in inv.suffix(5) {
                lines.append(String(format: "  #%d  %.2fs  %.0fKB",
                                    s.index, s.seconds, Double(s.bytes) / 1024))
            }
        }
        let rej = recorder.rejectList()
        if !rej.isEmpty {
            lines.append("—— 被自检拦下的段")
            for r in rej.suffix(4) { lines.append("  #\(r.index)  \(r.reason)") }
            lines.append("→ 这些段本来会直接推给车机，车机只会说「视频文件播放出错」。")
        }
        lines.append("fMP4 init: \(fmp4.initSegment?.count ?? 0)B   HLS 分片: \(segmenter.count)")
        lines.append("自检片: \(streamServer.pipeTestData.map { "\($0.count / 1024)KB" } ?? "未生成")")
        if dlna.soapFailures > 0 {
            lines.append("SOAP 失败 \(dlna.soapFailures) 次，最近：\(dlna.lastSoapNote)")
            lines.append("→ 若出现 -1005（连接中断），是车机单连接被我们并发打爆，")
            lines.append("  已改为串行 + 重试；仍失败说明它连一次都不给。")
        }

        let text = lines.joined(separator: "\n")
        ui {
            self.status = "诊断完成"
            self.detail = text
        }
    }

    /// 伪装段测试：把车机已确认能播的测试片，冒充成本地录制的第 900 段推过去。
    ///
    /// `/sample.mp4` 能播、`/segN.mp4` 报「视频文件播放出错」，而两者共用同一套
    /// SOAP / DIDL / HTTP 发送代码。剩下的差异只有三样：URL 路径、DIDL 标题、
    /// 文件字节。这个测试把第三样换成已知能播的那份，于是只剩两种可能，
    /// 一次就能定死方向，不用再靠猜。
    func playFakeSegment() async {
        guard running else {
            ui { self.status = "先点“启动”"; self.detail = "服务起来之后才能投送" }
            return
        }
        guard let renderer = pendingRenderer ?? dlna.renderer else {
            ui {
                self.status = "还没找到车机"
                self.detail = "先点“启动”，等设备列表里出现车机再点这个"
            }
            return
        }
        guard let url0 = streamServer.sampleFile,
              let data = try? Data(contentsOf: url0), data.count > 1024 else {
            ui { self.status = "测试片还没生成"; self.detail = "等两秒再点一次" }
            return
        }

        // 固定时序：不换段、不轮询，只让车机安静地把这一个文件放完
        singleShot = true
        segmentTimer?.invalidate(); segmentTimer = nil
        transportWatch?.invalidate(); transportWatch = nil
        nextQueued = -1
        pendingSegment = -1
        // 900 是个不可能和真实段号撞上的编号
        recorder.injectSegment(StreamEngine.fakeSegmentIndex, data, seconds: 6.0)

        let url = "\(segmentBaseURL)\(StreamEngine.fakeSegmentIndex).mp4"
        ui {
            self.mode = "伪装段"
            self.status = "正在用测试片冒充第 \(StreamEngine.fakeSegmentIndex) 段…"
            self.detail = "\(data.count / 1024)KB，走 \(url)"
        }
        do {
            try await dlna.startCast(url: url, mime: "video/mp4",
                                     title: "iPhone 第\(StreamEngine.fakeSegmentIndex)段")
            casted = true
            currentSegment = StreamEngine.fakeSegmentIndex
            pushedSegment = StreamEngine.fakeSegmentIndex
            segPlayStart = CFAbsoluteTimeGetCurrent()
            ui {
                self.status = "伪装段已投送，看车机反应"
                self.detail = """
                    这段的字节就是 /sample.mp4（你车上能播的那份），\
                    但走的是 /seg900.mp4 这个真实段路径、真实段标题。

                    注意：播出来的是**测试图**，它永远不可能是你的屏幕——\
                    这就是那段测试视频本身。

                    · 车机能播 → URL/标题/时序都没问题，问题在段文件字节里
                    · 车机仍报播放出错 → 问题在路径/标题/时序，不在文件

                    12 秒后自动退回正常投屏。
                    """
            }
            scheduleAutoRearm()
        } catch {
            ui { self.status = "伪装段投送失败"; self.detail = "\(error)" }
        }
    }

    /// 测真段：把**本机真实录制**的最近一段单独推一次，同样固定时序、只推一次。
    ///
    /// 和「伪装段」是一对对照。两者走同一个 `/segN.mp4` 路径、同样的 DIDL 标题、
    /// 都只推一次不换段，唯一差别是文件字节从哪来：
    ///
    ///   · 伪装段能播 + 真段也能播 → 整条链路通了，回去正常投屏
    ///   · 伪装段能播 + 真段播不出 → 问题百分之百在段文件的字节里，与传输无关
    func playRealSegment() async {
        guard running else {
            ui { self.status = "先点“启动”"; self.detail = "服务起来之后才能投送" }
            return
        }
        guard let renderer = pendingRenderer ?? dlna.renderer else {
            ui { self.status = "还没找到车机"; self.detail = "先点“启动”，等设备列表出现车机" }
            return
        }
        guard let n = recorder.latestIndex, n != StreamEngine.fakeSegmentIndex,
              let data = recorder.segment(n) else {
            ui {
                self.status = "还没有真段"
                self.detail = "先点「开始屏幕广播」，录满一段（默认 6 秒）再点这个"
            }
            return
        }

        singleShot = true
        segmentTimer?.invalidate(); segmentTimer = nil
        transportWatch?.invalidate(); transportWatch = nil
        nextQueued = -1
        pendingSegment = -1

        let url = "\(segmentBaseURL)\(n).mp4"
        ui {
            self.mode = "真段"
            self.status = "正在推真段 #\(n)…"
            self.detail = "\(data.count / 1024)KB  \(MP4SegmentWriter.summarize(data))\n\(url)"
        }
        do {
            try await dlna.startCast(url: url, mime: "video/mp4", title: "iPhone 第\(n)段")
            casted = true
            currentSegment = n
            pushedSegment = n
            segPlayStart = CFAbsoluteTimeGetCurrent()
            ui {
                self.status = "真段 #\(n) 已投送，看车机"
                self.detail = """
                    \(MP4SegmentWriter.summarize(data))

                    · 能播 → 段文件没问题，链路通了
                    · 报播放出错 → 问题在段文件字节里，传输层无辜

                    12 秒后自动退回正常投屏；屏幕广播在录的话，\
                    车机就会接着播到你的实时画面。
                    """
            }
            scheduleAutoRearm()
        } catch {
            ui { self.status = "真段投送失败"; self.detail = "\(error)" }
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

        // 关键：先记下目标，等真正有**完整的一段**再发 SetAVTransportURI。
        //
        // 之前是「发现车机 → 立刻推 URI」，但点"启动"时屏幕广播往往还没开始录，
        // 车机拿到 URI 时服务端还没有任何段，它请求到 404 或空内容，
        // 直接报「播放失败 / 视频文件播放出错」，之后再也不会重试。
        // 现在改成：等录制器吐出第一段成品再推。
        pendingRenderer = renderer
        pendingRemaining = remaining
        dlna.renderer = renderer
        casted = false
        currentSegment = -1
        pushedSegment = -1
        ui { self.connectedRenderer = renderer.friendlyName }

        if let first = recorder.latestIndex {
            pushSegment(first)
        } else {
            ui {
                self.status = "已找到 \(renderer.friendlyName)"
                self.detail = "等待屏幕广播开始（点“开始屏幕广播”，录满第一段就会自动投送）"
            }
        }
    }

    /// 录制器吐出一段成品时调用：把这段推给车机，并排好下一段
    private func onSegmentReady(index: Int, duration: Double) {
        guard running else { return }
        lastSegmentDuration = max(0.5, duration)
        // 缩略图不受 singleShot 影响：不管推不推，都让人看到最新这一段的真实画面
        refreshThumb(index)
        // 单段定格期间不接新段：抢着推只会把正在放的那段打断
        guard !singleShot else { return }
        guard pendingRenderer != nil || casted else { return }

        // 第一段（或当前没在播）立刻推
        if !casted || currentSegment < 0 {
            pushSegment(index)
            return
        }
        // 否则只记下最新段，等定时器在"快播完"时切过去
        if index > pushedSegment {
            pendingSegment = index
        }
        // 段长变了就重排一次，否则节奏会一直按第一段的长度走
        if casted, segmentTimer != nil { scheduleNextSegment(after: lastSegmentDuration) }
    }

    /// 在后台把第 index 段的首帧解出来，写回 `latestThumb` / `thumbNote`。
    ///
    /// 这是排查的核心证据：它解的就是我们推给车机的那份字节。黑屏、花屏、
    /// 或者根本不是当前屏幕，在这里一眼就能看出，不用再猜车机在想什么。
    private func refreshThumb(_ index: Int) {
        guard let data = recorder.segment(index) else { return }
        thumbSeq += 1
        let seq = thumbSeq
        let bytes = data.count
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let probe = SegmentInspector.probe(data)
            DispatchQueue.main.async {
                guard let self, seq == self.thumbSeq else { return }
                guard let probe else {
                    self.latestThumb = nil
                    self.thumbNote = "#\(index) 解不出任何一帧 · \(bytes / 1024)KB"
                    return
                }
                self.latestThumb = probe.image
                self.thumbNote = "#\(index) \(probe.pixelWidth)×\(probe.pixelHeight) "
                    + "\(String(format: "%.1f", probe.seconds))s "
                    + "亮度 \(probe.readings) · \(bytes / 1024)KB"
            }
        }
    }

    /// 把当前所有关键状态拼成一段可复制的文本，方便发回来。
    ///
    /// 车机上发生了什么我看不见，但这几行能还原出「推了什么、多重、什么画面」。
    func diagnosticText() -> String {
        var lines: [String] = []
        lines.append("CarCast 2 诊断")
        lines.append("时间 \(Date())")
        lines.append("运行中 \(running) · 屏幕广播 \(broadcasting) · 模式 \(mode)")
        lines.append("帧总数 \(frames) · 实时 \(String(format: "%.1f", fps))fps · 段时长 "
                     + "\(String(format: "%.2f", lastSegmentDuration))s")
        lines.append("车机 \(connectedRenderer.isEmpty ? "未连接" : connectedRenderer)")
        if let r = pendingRenderer ?? dlna.renderer {
            lines.append("目标 \(r.friendlyName) @ \(r.controlURL)")
        }
        lines.append("分段总数 \(recorder.latestIndex.map { $0 + 1 } ?? 0) · 服务 \(segmentBaseURL)")
        if let n = recorder.latestIndex, let d = recorder.segment(n) {
            lines.append("最新段 #\(n) \(d.count) 字节 \(MP4SegmentWriter.summarize(d))")
        }
        lines.append("缩略图 \(thumbNote)")
        if !detail.isEmpty {
            lines.append("--- 状态详情 ---")
            lines.append(detail)
        }
        return lines.joined(separator: "\n")
    }

    /// 把第 index 段推给车机
    private func pushSegment(_ index: Int) {
        guard let renderer = pendingRenderer ?? dlna.renderer else { return }
        guard recorder.segment(index) != nil else { return }
        // 上一次 SetAVTransportURI 还没回来：别丢这次请求，300ms 后重试
        guard !segmentCastBusy else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self = self, self.running else { return }
                self.pushSegment(index)
            }
            return
        }
        guard let data = recorder.segment(index) else { return }
        segmentCastBusy = true
        let url = "\(segmentBaseURL)\(index).mp4"
        Task { [weak self] in
            guard let self = self else { return }
            defer { self.segmentCastBusy = false }
            do {
                try await self.dlna.startCast(url: url, mime: "video/mp4",
                                              title: "iPhone 第\(index)段")
                self.pendingRenderer = nil
                self.casted = true
                self.keyframeTick = 0
                self.currentSegment = index
                self.pushedSegment = max(self.pushedSegment, index)
                self.pendingSegment = -1
                self.nextQueued = -1
                self.segPlayStart = CFAbsoluteTimeGetCurrent()
                self.ui {
                    self.mode = "SEG"
                    self.status = "投屏中：\(renderer.friendlyName)"
                    self.detail = "\(url)  \(data.count / 1024)KB / \(String(format: "%.1f", self.lastSegmentDuration))s"
                }
                if !self.singleShot {
                    if self.transportWatch == nil { self.startTransportWatch() }
                    self.scheduleNextSegment(after: self.lastSegmentDuration)
                }
            } catch {
                self.ui {
                    self.status = "推送第\(index)段失败"
                    self.detail = "\(error)"
                }
            }
        }
    }

    /// 按本段时长排一次切换。
    ///
    /// 优先用 DLNA 的 SetNextAVTransportURI 把下一段**预先挂进播放队列**：
    /// 车机放完当前段自己切过去，中间没有空档。
    ///
    /// 车机不支持这个 action 时**不能再"快到点时强推"**：那次强推会打断
    /// 正在播的段，车机看到 URI 在一段还没播完时被换掉，报的就是「播放失败」。
    /// 支持不了排队就老实等它自然播完（transportWatch 会看到 STOPPED），再推下一段。
    private func scheduleNextSegment(after seconds: Double) {
        guard !singleShot else { return }
        // 调用点可能来自 Task（全局并发执行器）而不是主线程。
        // RunLoop.main.add 必须在主线程做，否则定时器挂不上、换段就永远不发生，
        // 表现是"第一段播完就停住"。
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.scheduleNextSegment(after: seconds)
            }
            return
        }
        segmentTimer?.invalidate()
        let delay = max(1.0, seconds - 0.3)
        let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self = self, self.running else { return }
            Task { await self.queueOrAdvance() }
        }
        RunLoop.main.add(t, forMode: .common)
        segmentTimer = t
    }

    /// 到点：只尝试"排队"，排不上就交给 transportWatch 等自然结束
    private func queueOrAdvance() async {
        guard running, casted else { return }
        // 已经排进去了，只是车机还没播到：别重复排同一个 URI
        if nextQueued > currentSegment, recorder.segment(nextQueued) != nil {
            scheduleNextSegment(after: 1.5)
            return
        }
        guard let next = nextSegmentIndex() else {
            scheduleNextSegment(after: 1.5)
            return
        }
        let url = "\(segmentBaseURL)\(next).mp4"
        do {
            try await dlna.queueNext(url: url, mime: "video/mp4", title: "iPhone 第\(next)段")
            nextQueued = next
            streamServer.note("段#\(next) 已排队（车机放完当前段自动接）")
            scheduleNextSegment(after: lastSegmentDuration)
        } catch {
            // 不支持排队：什么都不做，等当前段真的播完
            streamServer.note("段#\(next) 排队不受支持，等当前段播完再推")
            scheduleNextSegment(after: 1.5)
        }
    }

    /// 找一段还没播过的、且比当前新的段
    private func nextSegmentIndex() -> Int? {
        // 已排队但没被采纳的优先——它本来就是下一段
        if nextQueued > currentSegment, recorder.segment(nextQueued) != nil {
            return nextQueued
        }
        if pendingSegment > currentSegment, recorder.segment(pendingSegment) != nil {
            return pendingSegment
        }
        guard let latest = recorder.latestIndex, latest > currentSegment else { return nil }
        return latest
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

    /// 车机停在 STOPPED，说明它这段播完了（或从来没起来）：把下一段推上去。
    ///
    /// 这套逻辑是分段模式的主驱动，不是兜底：车机是文件式播放器，
    /// 一段放完就是 STOPPED，必须有人推下一段。支持 SetNextAVTransportURI 的车机
    /// 会自己切过去，这时轮询到的是 PLAYING，不会误触发。
    ///
    /// 判停条件用"距上次推流已过 1.5 秒"，而不是"连续两次 STOPPED"：
    /// 5 秒的段等 6 秒才确认，下一段会明显迟到，中间黑屏。
    private func startTransportWatch() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.transportWatch?.invalidate()
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] timer in
                guard let self = self, self.running else { timer.invalidate(); return }
                guard !self.singleShot else { timer.invalidate(); return }
                Task {
                    guard let state = await self.dlna.transportState() else { return }
                    let idle = CFAbsoluteTimeGetCurrent() - self.segPlayStart
                    guard idle > 1.5 else { return }
                    if state == "STOPPED" || state == "NO_MEDIA_PRESENT" {
                        // 排队成功但车机没接：清掉这个标记，让 nextSegmentIndex 重新给段
                        if self.nextQueued > self.currentSegment {
                            self.streamServer.note(
                                "段#\(self.nextQueued) 排队未被采纳，改直推")
                            self.nextQueued = -1
                        }
                        if let next = self.nextSegmentIndex() {
                            self.pushSegment(next)
                        } else if let latest = self.recorder.latestIndex,
                                  latest != self.currentSegment {
                            self.pushSegment(latest)
                        }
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
