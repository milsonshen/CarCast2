import Foundation

/// 把连续 TS 切成 1 秒左右的分片，并维护一份滚动 m3u8 播放列表。
/// 为什么要有它：车机 DLNA 接收端对"无长度直播 TS"支持参差不齐，但对 HLS 几乎都认
/// ——优酷、夸克投屏走的就是这条路。所以两条都给，先试 HLS，不行退连续 TS。
final class HLSSegmenter {
    private struct Seg {
        let index: Int
        let data: Data
        let duration: Double
    }

    private let lock = NSLock()
    private var segments: [Seg] = []
    private var current = Data()
    private var framesInCurrent = 0
    private var nextIndex = 0
    private let fps: Int
    private let keepSegments: Int

    init(fps: Int = 30, maxSegments: Int = 8) {
        self.fps = max(1, fps)
        self.keepSegments = max(3, maxSegments)
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        segments.removeAll()
        current.removeAll(keepingCapacity: true)
        framesInCurrent = 0
        nextIndex = 0
    }

    /// 每来一段 TS 调一次；keyframe 为真时切断分片（保证每片都从 IDR 起）
    func push(_ ts: Data, keyframe: Bool) {
        guard !ts.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }

        if keyframe && !current.isEmpty {
            let dur = Double(framesInCurrent) / Double(fps)
            segments.append(Seg(index: nextIndex, data: current, duration: max(dur, 0.2)))
            nextIndex += 1
            current.removeAll(keepingCapacity: true)
            framesInCurrent = 0
            while segments.count > keepSegments { segments.removeFirst() }
        }
        current.append(ts)
        framesInCurrent += 1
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
