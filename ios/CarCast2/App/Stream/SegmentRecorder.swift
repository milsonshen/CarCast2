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

    private var writer: MP4SegmentWriter
    /// 跨段保留的参数集（VideoToolbox 只在第一个 IDR 上带 SPS/PPS）
    private var knownSPS: [UInt8]?
    private var knownPPS: [UInt8]?

    private var segStart: Double = -1
    private var segIndex = 0
    private var lastFedSeconds: Double = -1

    /// 段号 → 字节。只留最近 keepSegments 段，其余释放。
    private(set) var segments: [Int: Data] = [:]
    /// 段号 → 时长（秒），投送时用来算"快播完了"
    private(set) var durations: [Int: Double] = [:]
    private let lock = NSLock()

    /// 新段完成回调（段号、字节、时长）
    var onSegment: ((Int, Data, Double) -> Void)?

    /// 已产出的段数（含已被淘汰的）
    var produced: Int {
        lock.lock(); defer { lock.unlock() }
        return segIndex
    }

    init(segmentSeconds: Double = 5.0,
         maxSeconds: Double = 12.0,
         keepSegments: Int = 12,
         width: Int = 1280,
         height: Int = 720) {
        self.segmentSeconds = max(2.0, segmentSeconds)
        self.maxSeconds = max(self.segmentSeconds, maxSeconds)
        self.keepSegments = max(2, keepSegments)
        self.width = width
        self.height = height
        let w = MP4SegmentWriter(width: width, height: height)
        self.writer = w
    }

    /// 换新 writer，并把上一段的 SPS/PPS 带过去。
    ///
    /// VideoToolbox 只在整条流的第一个 IDR 上带参数集，后续关键帧里没有。
    /// 每段都是独立文件，参数集必须继承，否则第 2 段起建不出 format description，
    /// 整段静默作废（表现为车机一直在放第 0 段）。
    private func newWriter() -> MP4SegmentWriter {
        let w = MP4SegmentWriter(width: width, height: height)
        w.seedParameterSets(sps: knownSPS, pps: knownPPS)
        return w
    }

    /// 记住见过的参数集（跨段共享）
    private func rememberParameterSets(from w: MP4SegmentWriter) {
        if let s = w.sps { knownSPS = s }
        if let p = w.pps { knownPPS = p }
    }

    /// 清空所有状态（重启推流时调用）
    func reset() {
        lock.lock()
        segments.removeAll()
        durations.removeAll()
        knownSPS = nil
        knownPPS = nil
        writer = MP4SegmentWriter(width: width, height: height)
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
        writer = newWriter()
        guard old.sampleCount > 0 else { return }
        let duration = max(elapsed, 0.1)
        // 段号在**切段时**就分配好。异步封装的完成顺序不保证，如果在回调里
        // 才编号，两个几乎同时完成的段可能拿到反序的号，播放顺序就乱了。
        let n = segIndex
        segIndex += 1

        old.finish { [weak self] data in
            guard let self = self, let data = data else { return }
            // 发出去之前先自检一遍盒子结构。车机只会说"视频文件播放出错"，
            // 有这条日志才知道到底是哪一段、哪种畸形。
            if let problem = MP4SegmentWriter.validate(data) {
                print("[SegmentRecorder] 段 #\(n) 结构异常：\(problem)  大小 \(data.count)B")
            } else if n < 3 {
                print("[SegmentRecorder] 段 #\(n) 自检通过 \(data.count)B")
            }
            self.lock.lock()
            self.segments[n] = data
            self.durations[n] = duration
            let cutoff = self.segIndex - self.keepSegments
            if cutoff > 0 {
                let stale = self.segments.keys.filter { $0 < cutoff }
                for key in stale {
                    self.segments.removeValue(forKey: key)
                    self.durations.removeValue(forKey: key)
                }
            }
            self.lock.unlock()

            DispatchQueue.main.async {
                self.onSegment?(n, data, duration)
            }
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
