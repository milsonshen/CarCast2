import Foundation

/// 滚动分段录制器：把连续访问单元切成一段段**完整、独立的 MP4 文件**。
///
/// 这是整套方案的转折点。此前的假设是"车机不认 TS，那就把直播包成 MP4"，
/// 于是做了 fMP4 + chunked。但实测推翻了这个假设：
///
///   `/sample.mp4`（完整文件、有 Content-Length、moov 在 mdat 前）→ 车机播放正常
///   `/live.ts`、`/live.mp4`（chunked、无总长）→ 车机报"视频文件播放出错"
///
/// 关键在于车机说的是"文件"。这类车机 DLNA 接收端是**先取总长、再按索引播放**的
/// 文件式播放器：它用 Content-Length 建时间轴、判断能不能 seek。喂给它一个
/// 没有总长的无限流，它的结论不是"这是直播"，而是"这个文件是坏的"。
///
/// 所以改成：录一小段（默认 5 秒）→ 封成合法的完整 MP4 → 给它一个带 Content-Length
/// 的普通 URL → 播完这段立刻推下一段。牺牲换段时的一次短暂停顿，换回"能被解码"。
///
/// 分段边界永远落在 IDR 上：每段都以关键帧开头，才能独立解码、独立播放。
///
/// ## 出厂前自检
///
/// 每段在发布之前都会被 `SegmentVerifier` 在本机真解一遍，并且核对
/// moov 里声明的时长和实际录了多久。不通过就**不发出去**，把原因交给 UI。
/// 车机对坏文件的反馈只有一句话，与其上车猜一次，不如在手机上先拦住。
final class SegmentRecorder {
    /// 一段的目标时长（秒）
    let segmentSeconds: Double
    /// 每段最长时长，防止关键帧迟迟不来导致一段无限长
    let maxSeconds: Double
    /// 保留最近多少段可被车机访问（车机可能重连、拖动、重复拉）
    let keepSegments: Int
    /// 画布尺寸，与编码器一致
    let width: Int
    let height: Int
    /// 名义帧率。必须和 ScreenEncoder 的 fps 一致——MP4SegmentWriter 靠它把
    /// 变帧率补成恒定帧率，两边不一致整段的时间轴就全错。
    let fps: Int

    private var writer: MP4SegmentWriter
    /// 跨段保留的参数集（VideoToolbox 只在第一个 IDR 上带 SPS/PPS）
    private var knownSPS: [UInt8]?
    private var knownPPS: [UInt8]?

    private var segStart: Double = -1
    private var segIndex = 0
    private var lastFedSeconds: Double = -1

    /// 段号 → 字节。只留最近 keepSegments 段，其余释放。
    private(set) var segments: [Int: Data] = [:]
    /// 段号 → 时长（秒，取自实测墙钟，用于投放节奏）
    private(set) var durations: [Int: Double] = [:]
    /// 段号 → 被拦下的原因（自检不通过的段不会进 segments）
    private(set) var rejects: [Int: String] = [:]
    private let lock = NSLock()

    /// 新段完成回调（段号、字节、时长）——**自检通过后**才回调
    var onSegment: ((Int, Data, Double) -> Void)?
    /// 段被拦下（段号、原因）
    var onReject: ((Int, String) -> Void)?

    /// 已产出的段数（含已被淘汰的）
    var produced: Int {
        lock.lock(); defer { lock.unlock() }
        return segIndex
    }

    /// 自检拦截是否开启。关掉只用于对照实验。
    var verifyBeforePublish = true

    /// 是否把每段用“测试片那条编码路径”重写后再发布。
    ///
    /// 打开的原因见 SegmentMovieBuilder：直通封装的段本机能解、车机拒播，
    /// 而 /sample.mp4 能播。重写一遍 = 让推出去的每个字节都由同一套 writer 产出。
    /// 关掉只用于对照实验（对比两种文件车机各是什么反应）。
    var rewrapForPlayer = true

    init(segmentSeconds: Double = 5.0,
         maxSeconds: Double = 12.0,
         keepSegments: Int = 12,
         width: Int = 1280,
         height: Int = 720,
         fps: Int = 30) {
        self.segmentSeconds = max(2.0, segmentSeconds)
        self.maxSeconds = max(self.segmentSeconds, maxSeconds)
        self.keepSegments = max(2, keepSegments)
        self.width = width
        self.height = height
        self.fps = max(1, min(fps, 60))
        self.writer = MP4SegmentWriter(width: width, height: height, fps: self.fps)
    }

    /// 换新 writer，并把上一段的 SPS/PPS 带过去。
    ///
    /// VideoToolbox 只在整条流的第一个 IDR 上带参数集，后续关键帧里没有。
    /// 每段都是独立文件，参数集必须继承，否则第 2 段起建不出 format description，
    /// 整段静默作废（表现为车机一直在放第 0 段）。
    private func newWriter() -> MP4SegmentWriter {
        let w = MP4SegmentWriter(width: width, height: height, fps: fps)
        w.seedParameterSets(sps: knownSPS, pps: knownPPS)
        return w
    }

    /// 记住见过的参数集（跨段共享）
    private func rememberParameterSets(from w: MP4SegmentWriter) {
        if let s = w.sps { knownSPS = s }
        if let p = w.pps { knownPPS = p }
    }

    /// 直接往段槽里塞一段现成文件（伪装测试用）。
    ///
    /// 用途：把 /sample.mp4（车机已确认能播的那份）冒充成本地录制的第 N 段，
    /// 让车机仍然从 `/segN.mp4` 这个真实段路径去拉。
    ///
    /// 这样就只剩一个变量在动：文件字节。所以一次测试就能定死方向——
    ///   · 冒充段能播   → URL / DIDL / 换段时序都没问题，问题在段文件里
    ///   · 冒充段也不播 → 车机不认这个 URI 形状，或者换段时序把它打断了
    /// 在此之前所有猜测都建立在这两者没分开的基础上，等于白猜。
    func injectSegment(_ n: Int, _ data: Data, seconds: Double) {
        lock.lock()
        segments[n] = data
        durations[n] = seconds
        // 同名段若先前被自检拦过，一并清掉，免得流水里对不上号
        rejects.removeValue(forKey: n)
        lock.unlock()
    }

    /// 移除某一段。
    ///
    /// 伪装段测完必须清掉：它编号大（900），会一直是最新段，
    /// 于是 latestIndex / nextSegmentIndex 反复把它推回车上，
    /// 表现就是"投屏能投，但画面一直是测试图"。
    func dropSegment(_ n: Int) {
        lock.lock()
        segments.removeValue(forKey: n)
        durations.removeValue(forKey: n)
        lock.unlock()
    }

    /// 清空所有状态（重启推流时调用）
    func reset() {
        lock.lock()
        segments.removeAll()
        durations.removeAll()
        rejects.removeAll()
        knownSPS = nil
        knownPPS = nil
        writer = MP4SegmentWriter(width: width, height: height, fps: fps)
        segStart = -1
        segIndex = 0
        lastFedSeconds = -1
        lock.unlock()
    }

    /// 取某一段的字节
    func segment(_ n: Int) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return segments[n]
    }

    /// 取某一段的时长
    func duration(_ n: Int) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return durations[n]
    }

    /// 当前最新一段的段号（还没完成的那段不算）
    var latestIndex: Int? {
        lock.lock(); defer { lock.unlock() }
        return segments.keys.max()
    }

    var readyCount: Int {
        lock.lock(); defer { lock.unlock() }
        return segments.count
    }

    /// 最近一次被拦下的原因，UI 直接显示
    var lastRejectReason: String? {
        lock.lock(); defer { lock.unlock() }
        guard let k = rejects.keys.max() else { return nil }
        return rejects[k]
    }

    /// 诊断用：已就绪段的清单（段号、字节、实录时长）
    func inventory() -> [(index: Int, bytes: Int, seconds: Double)] {
        lock.lock(); defer { lock.unlock() }
        return segments.keys.sorted().map { ($0, segments[$0]?.count ?? 0, durations[$0] ?? 0) }
    }

    /// 诊断用：被拦下的段
    func rejectList() -> [(index: Int, reason: String)] {
        lock.lock(); defer { lock.unlock() }
        return rejects.keys.sorted().map { ($0, rejects[$0] ?? "") }
    }

    /// 喂一帧
    ///
    /// 分段策略：
    ///  - 本段还没开始（segStart < 0）：只在关键帧上开启新段，保证段首可解码
    ///  - 本段已够时长（>= segmentSeconds）且当前是关键帧：收尾这段，开新段
    ///  - 本段超过 maxSeconds（关键帧一直不来）：强行收尾，下段等下一个 IDR 再开
    func feed(_ au: Data, keyframe: Bool, seconds: Double) {
        lock.lock()
        defer { lock.unlock() }

        if lastFedSeconds >= 0, seconds < lastFedSeconds - 5.0 {
            // 时间回退（广播重启）：丢掉旧段，重新开始
            segments.removeAll()
            durations.removeAll()
            rejects.removeAll()
            writer = newWriter()
            segStart = -1
        }
        lastFedSeconds = seconds

        // 段还没开：只有关键帧才能开
        if segStart < 0 {
            guard keyframe else { return }
            segStart = seconds
        }

        let elapsed = seconds - segStart
        let longEnough = elapsed >= segmentSeconds
        let tooLong = elapsed >= maxSeconds

        // 到边界时，优先在关键帧处切；等不到关键帧就靠 maxSeconds 兜底强切
        if (longEnough && keyframe) || tooLong {
            flushLocked(elapsed: elapsed)
            if keyframe {
                segStart = seconds
            } else {
                segStart = -1          // 本段的下一帧还不是 IDR，等它来
                return
            }
        }

        if writer.append(au, keyframe: keyframe, seconds: seconds) == false {
            // 段首缺 IDR/参数集，退回去等
            if !writer.hasKeyframe, segStart >= 0 {
                segStart = -1
            }
        }
        rememberParameterSets(from: writer)
    }

    /// 收尾当前段并发布
    ///
    /// 封装是异步的（AVAssetWriter 要把 moov 重排回写），所以这里**立刻**换上新
    /// writer，让下一段继续收帧，旧的 writer 在后台收尾、完成后才发布。
    /// 同步等封装完成会卡住收帧队列，直接表现为画面卡顿。
    private func flushLocked(elapsed: Double) {
        let old = writer
        let encoded = old.encodedSeconds        // 时间轴上真正写了多长
        writer = newWriter()
        guard old.sampleCount > 0 else { return }
        let wall = max(elapsed, 0.1)
        // 段号在**切段时**就分配好。异步封装的完成顺序不保证，如果在回调里
        // 才编号，两个几乎同时完成的段可能拿到反序的号，播放顺序就乱了。
        let n = segIndex
        segIndex += 1

        old.finish { [weak self] data in
            guard let self = self, let data = data else { return }
            // 这里可能**同步**发生在 flushLocked 内（writer 不可用时 finish 直接回调 nil），
            // 而 flushLocked 正持着 self.lock。所以先跳到别的队列再碰锁，
            // 否则就是自己等自己，整条收帧链僵死。
            DispatchQueue.global(qos: .utility).async {
                self.handleFinished(n, data: data, wall: wall, expected: encoded)
            }
        }
    }

    private func handleFinished(_ n: Int, data: Data, wall: Double, expected: Double) {
        // 0) 现场留痕：车机只会说"播放出错"，这行盒子序列是唯一能对照的证据
        print("[SegmentRecorder] 段 #\(n) \(MP4SegmentWriter.summarize(data))")

        // 1) 结构自检
        if let problem = MP4SegmentWriter.validate(data) {
            print("[SegmentRecorder] 段 #\(n) 结构异常：\(problem)  \(data.count)B")
            reject(n, "结构异常：\(problem)", expected)
            return
        }

        // 2) 时长对账：moov 声明的时长必须和**写进去的样本时长**对得上。
        //
        //    基准用 expected（样本数/帧率）而不是墙钟 wall：补帧被 maxFill 截断时
        //    两者本来就会不等，拿 wall 去比会把正常段判成「时间轴错位」。
        //    真出问题（stts 算错）时 declared 会和 expected 差出一大截，照样拦得住。
        var reported = expected
        if let declared = MP4SegmentWriter.declaredDuration(data) {
            reported = declared
            let ratio = declared / max(expected, 0.1)
            if ratio < 0.6 || ratio > 1.8 {
                let msg = String(format: "时间轴错位：声明 %.2fs / 样本 %.2fs", declared, expected)
                print("[SegmentRecorder] 段 #\(n) \(msg)")
                reject(n, msg, expected)
                return
            }
        }

        // 3) 真解码自检
        verifyThenPublish(n, data: data, wall: wall, reported: reported)
    }

    private func verifyThenPublish(_ n: Int, data: Data, wall: Double, reported: Double) {
        guard verifyBeforePublish else {
            publish(n, data: data, duration: reported)
            return
        }
        // 真解码要几十到几百毫秒，绝不能占着收帧链。走全局队列而不是 Task：
        // 这里持有 NSLock、又是从 VT 回调链下来的，用 GCD 边界最简单也最不容易踩重入。
        DispatchQueue.global(qos: .utility).async {
            let problem = SegmentVerifier.problemSync(data)
            if let problem = problem {
                print("[SegmentRecorder] 段 #\(n) 解不出来：\(problem)")
                self.reject(n, "解不出来：\(problem)", reported)
                return
            }
            // 自检过了还不够：车机拒播的正是这种“本机解得开、它不认”的直通文件。
            // 再用测试片那条编码路径重写一遍，让它和 /sample.mp4 结构同源。
            var out = data
            var seconds = reported
            if self.rewrapForPlayer {
                if let r = SegmentMovieBuilder.rewrap(data) {
                    out = r.data
                    seconds = r.seconds
                    // 重写后的文件也要自己解一遍：换条路径可能带进新问题，
                    // 而车机那边的反馈仍然只有“播放出错”一句话。
                    if let problem = SegmentVerifier.problemSync(out) {
                        print("[SegmentRecorder] 段 #\(n) 重写后解不出来：\(problem)")
                        self.reject(n, "重写后解不出来：\(problem)", seconds)
                        return
                    }
                } else {
                    print("[SegmentRecorder] 段 #\(n) 重写失败，回退直通产物")
                }
            }
            if n < 3 {
                print(String(format: "[SegmentRecorder] 段 #%d 自检通过 %dB %.2fs",
                             n, out.count, seconds))
            }
            // 发布时用**时间轴时长**而不是墙钟：换段节奏要跟车机真正播放的长度对齐，
            // 否则补帧截断过的段会让下一次切换提前，打断还在播的那段。
            self.publish(n, data: out, duration: seconds)
        }
    }

    private func publish(_ n: Int, data: Data, duration: Double) {
        lock.lock()
        segments[n] = data
        durations[n] = duration
        let cutoff = segIndex - keepSegments
        if cutoff > 0 {
            let stale = segments.keys.filter { $0 < cutoff }
            for key in stale {
                segments.removeValue(forKey: key)
                durations.removeValue(forKey: key)
            }
        }
        lock.unlock()

        DispatchQueue.main.async {
            self.onSegment?(n, data, duration)
        }
    }

    private func reject(_ n: Int, _ reason: String, _ duration: Double) {        lock.lock()
        rejects[n] = reason
        // 只留最近 6 条，避免无限增长
        if rejects.count > 6 {
            for k in rejects.keys.sorted().prefix(rejects.count - 6) {
                rejects.removeValue(forKey: k)
            }
        }
        lock.unlock()
        DispatchQueue.main.async {
            self.onReject?(n, reason)
        }
    }

    /// 主动收尾（停止推流时把手上这段也发出去，别丢）
    func flush() {
        lock.lock()
        defer { lock.unlock() }
        let elapsed = lastFedSeconds >= 0 && segStart >= 0 ? lastFedSeconds - segStart : 0
        flushLocked(elapsed: elapsed)
        segStart = -1
    }
}
