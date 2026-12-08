import Foundation

/// 把连续 TS 切成 1 秒左右的分片，并维护一份滚动 m3u8 播放列表。
/// 为什么要有它：部分车机 DLNA 接收端对「无长度直播 TS」支持参差不齐，但对 HLS 几乎都认
/// ——优酷、夸克投屏走的就是这条路。所以两条都给，先试 TS，不行退 HLS。
///
/// 分片时长用真实时钟算（来自帧时间戳），不按帧数推算：
/// 屏幕捕获是变帧率的，按帧数算会把 1 秒的片标成 5 秒，播放器按错误时长调度会卡顿。
final class HLSSegmenter {
    private struct Seg {
        let index: Int
        let data: Data
        let duration: Double
    }

    private let lock = NSLock()
    private var segments: [Seg] = []
    private var current = Data()
    private var currentStart: Double = -1
    private var currentEnd: Double = -1
    private var nextIndex = 0
    private let keepSegments: Int
    /// 单片目标长度：普通 HLS 建议 2s，但车机起播要等更久，1s 更跟手
    private let targetDuration: Double = 1.0

    init(maxSegments: Int = 8) {
        self.keepSegments = max(3, maxSegments)
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        segments.removeAll()
        current.removeAll(keepingCapacity: true)
        currentStart = -1
        currentEnd = -1
        nextIndex = 0
    }

    /// 每来一段 TS 调一次。
    /// - Parameters:
    ///   - keyframe: 该段是否从 IDR 起（IDR 处才切断，保证每片能独立解码）
    ///   - seconds: 该帧的广播内时间（秒）
    func push(_ ts: Data, keyframe: Bool, seconds: Double = -1) {
        guard !ts.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }

        if current.isEmpty {
            currentStart = seconds
        }
        currentEnd = seconds

        // 只在新关键帧到达、且当前片已经够长时切断
        let len = seconds >= 0 && currentStart >= 0 ? seconds - currentStart : 0
        if keyframe && !current.isEmpty && len >= targetDuration * 0.8 {
            let dur = max(seconds >= 0 && currentStart >= 0 ? len : 0.2, 0.2)
            segments.append(Seg(index: nextIndex, data: current, duration: dur))
            nextIndex += 1
            current.removeAll(keepingCapacity: true)
            currentStart = seconds
            while segments.count > keepSegments { segments.removeFirst() }
        }
        current.append(ts)
    }

    /// 尚未收尾的分片不进播放列表，否则车机会去拉半截数据
    var playlist: String {
        lock.lock(); defer { lock.unlock() }
        guard let first = segments.first else {
            return "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n" +
                "#EXT-X-MEDIA-SEQUENCE:0\n"
        }
        let target = max(1, Int(ceil(segments.map { $0.duration }.max() ?? 1.0)))
        var out = "#EXTM3U\n#EXT-X-VERSION:3\n"
        out += "#EXT-X-TARGETDURATION:\(target)\n"
        out += "#EXT-X-MEDIA-SEQUENCE:\(first.index)\n"
        out += "#EXT-X-DISCONTINUITY-SEQUENCE:0\n"
        for s in segments {
            out += String(format: "#EXTINF:%.3f,\n", s.duration)
            out += "seg\(s.index).ts\n"
        }
        return out
    }

    func segment(_ index: Int) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return segments.first(where: { $0.index == index })?.data
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return segments.count
    }
}
