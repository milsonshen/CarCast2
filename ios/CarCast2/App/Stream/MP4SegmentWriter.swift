import Foundation
import AVFoundation
import CoreMedia

/// Annex-B H.264 → **一段完整、可寻址的普通 MP4 文件**（ftyp+moov+mdat，moov 在前）。
///
/// 为什么不再用 chunked 直播流：
///  用户实测这台车 **放 /sample.mp4 没问题**，而放 `/live.ts`、`/live.mp4`（chunked）
///  都报「视频文件播放出错」。注意它说的是"文件"——这台车机的 DLNA 播放器是
///  **文件式**的：它靠 Content-Length 建时间轴、判断能不能 seek。喂给它一个
///  没有总长的无限流，它的结论不是"这是直播"，而是"这个文件是坏的"。
///
///  所以正确的做法不是把直播包得更像 MP4，而是**干脆给它真文件**：
///  录一小段（默认 5 秒）→ 封装成合法的完整 MP4 → 给它一个带 Content-Length 的 URL →
///  播完这段再推下一段。滚动推进，体验上接近连续播放。
///
/// 封装用 **AVAssetWriter 直通（passthrough）**，不手写盒子。
/// 理由很硬：车机能播的 `/sample.mp4` 就是 AVAssetWriter 写出来的，
/// 用同一个封装器就能保证 moov/stbl 的每个字节都是它认得的形状；
/// 手写 stsc/stco 只要有一处不合规，车机给的就是"文件损坏"。
final class MP4SegmentWriter {
    private let timescale: UInt32 = 90_000
    private let width: Int
    private let height: Int

    private(set) var sps: [UInt8]?
    private(set) var pps: [UInt8]?

    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var formatDesc: CMVideoFormatDescription?
    private let outputURL: URL

    private var lastPts: Double = -1
    /// 这段的起始广播时间，用于日志
    private(set) var startSeconds: Double = -1
    private(set) var sampleCount = 0
    /// 收到过 IDR 才说明这段能独立解码
    private(set) var hasKeyframe = false
    /// 首帧 PTS（段内时间从 0 开始，车机不会以为这是从别处续下来的流）
    private var firstPts: Double = -1

    init(width: Int = 1280, height: Int = 720) {
        self.width = width - width % 2
        self.height = height - height % 2
        let name = "carcast-seg-\(UUID().uuidString).mp4"
        self.outputURL = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    }

    /// 用新段继承上一段的 SPS/PPS。
    ///
    /// VideoToolbox 只在整条流的**第一个** IDR 上附 SPS/PPS，之后的关键帧里没有。
    /// 每段都是新 writer，不继承的话第 2 段起就建不出 format description，
    /// 整段静默作废——车机只会看到"第 0 段循环播放"。这是分段方案最容易踩的坑。
    func seedParameterSets(sps s: [UInt8]?, pps p: [UInt8]?) {
        if let s = s, sps == nil { sps = s }
        if let p = p, pps == nil { pps = p }
    }

    deinit {
        try? FileManager.default.removeItem(at: outputURL)
    }

    /// 喂一个 Annex-B 访问单元。返回 false 表示这段还没法用（缺 IDR 或缺参数集）。
    @discardableResult
    func append(_ au: Data, keyframe: Bool, seconds: Double) -> Bool {
        let raw = MP4SegmentWriter.splitNALs(au)
        guard !raw.isEmpty else { return false }

        // 抽出参数集（SPS/PPS 不进 sample，进 avcC / format description）
        var payload = Data()
        for nal in raw {
            guard let first = nal.first else { continue }
            switch first & 0x1F {
            case 7: sps = nal; continue                 // SPS
            case 8: pps = nal; continue                 // PPS
            case 9: continue                            // AUD：MP4 靠 sample 边界，不需要
            default: break
            }
            payload.append(contentsOf: MP4SegmentWriter.be32(UInt32(nal.count)))
            payload.append(contentsOf: nal)
        }
        guard !payload.isEmpty else { return false }

        if keyframe { hasKeyframe = true }
        // 没有 IDR 的段开头是 P 帧，单独拿出来播不了——等 IDR 再开始记
        if !hasKeyframe { return false }

        guard let s = sps, let p = pps else { return false }
        if formatDesc == nil {
            guard startWriter(sps: s, pps: p) else { return false }
        }
        guard let input = input, let fd = formatDesc else { return false }
        // writer 消费得比我们喂得慢时会短暂 false；这里最多等 60ms，
        // 直接丢帧会导致关键帧丢失、整段作废
        var waits = 0
        while !input.isReadyForMoreMediaData && waits < 60 {
            Thread.sleep(forTimeInterval: 0.001)
            waits += 1
        }
        guard input.isReadyForMoreMediaData else { return false }

        if firstPts < 0 { firstPts = seconds }
        if startSeconds < 0 { startSeconds = seconds }

        // 段内相对时间：第一帧永远是 0
        let rel = max(0, seconds - firstPts)
        var pts = CMTime(value: CMTimeValue((rel * Double(timescale)).rounded()),
                         timescale: CMTimeScale(timescale))
        // 严格单调，否则 AVAssetWriter 会丢帧
        if lastPts >= 0, pts.seconds <= lastPts {
            pts = CMTime(value: CMTimeValue(((lastPts + 1.0 / 60.0) * Double(timescale)).rounded()),
                         timescale: CMTimeScale(timescale))
        }
        lastPts = pts.seconds

        // 每帧时长必须显式给：给 .invalid 的话，AVAssetWriter 只能拿相邻 PTS 去推，
        // 最后一帧没有"下一帧"可参考，stts 末尾会写成 0 时长。时长 0 的尾样本让
        // moov 里的 mvhd/tkhd 总时长和实际样本对不上，严格的播放器（这台车机就是）
        // 会判文件损坏。这里直接按帧率给固定时长。
        let frameDur = CMTime(value: CMTimeValue(timescale / 30), timescale: CMTimeScale(timescale))
        guard let sample = MP4SegmentWriter.makeSampleBuffer(
            payload: payload, format: fd, pts: pts, duration: frameDur,
            keyframe: keyframe) else { return false }
        if input.append(sample) {
            sampleCount += 1
            return true
        }
        return false
    }

    /// 吐一个完整 MP4。没有可用 sample 或参数集时回调 nil。
    ///
    /// **异步**：AVAssetWriter 的 finishWriting 要重排 moov、回写偏移，
    /// 同步等它会卡住调用线程。这里调用线程是广播的收帧串行队列，
    /// 卡它 200ms 就是丢帧、画面抖。所以回调在后台队列上给结果。
    func finish(completion: @escaping (Data?) -> Void) {
        guard let writer = writer, let input = input, sampleCount > 0 else {
            abortWriter()
            completion(nil)
            return
        }
        input.markAsFinished()
        let url = outputURL
        // 用强引用：如果 writer 先被释放，completion 就永远不会回调，段会永久卡住
        writer.finishWriting { [self] in
            let ok = writer.status == .completed
            let data = ok ? (try? Data(contentsOf: url)) : nil
            abortWriter()
            if let d = data, d.count > 1024 {
                completion(d)
            } else {
                completion(nil)
            }
        }
    }

    /// 丢掉当前 writer，准备接下一段
    private func abortWriter() {
        if let w = writer, w.status == .writing { w.cancelWriting() }
        try? FileManager.default.removeItem(at: outputURL)
        writer = nil
        input = nil
        formatDesc = nil
    }

    private func startWriter(sps s: [UInt8], pps p: [UInt8]) -> Bool {
        var fd: CMVideoFormatDescription?
        let status = s.withUnsafeBufferPointer { sb -> OSStatus in
            p.withUnsafeBufferPointer { pb -> OSStatus in
                let ptrs: [UnsafePointer<UInt8>] = [sb.baseAddress!, pb.baseAddress!]
                let sizes: [Int] = [s.count, p.count]
                return ptrs.withUnsafeBufferPointer { pp in
                    sizes.withUnsafeBufferPointer { ss in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: pp.baseAddress!,
                            parameterSetSizes: ss.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &fd)
                    }
                }
            }
        }
        guard status == noErr, let desc = fd else { return false }
        formatDesc = desc

        try? FileManager.default.removeItem(at: outputURL)
        guard let w = try? AVAssetWriter(outputURL: outputURL, fileType: .mp4) else { return false }
        // moov 必须排在 mdat 之前（fast start）。
        //
        // AVAssetWriter 默认把 moov 写在文件末尾：播放器得先读到文件尾才能拿到
        // sample table，才能建时间轴。PC 上的播放器会 seek 到末尾去读，所以没问题；
        // 车机这个文件式播放器不 seek，它会顺着往后读——读到 mdat 里一堆 H.264
        // 裸数据却还没见过 moov，结论就是"视频文件播放出错"。
        // 打开这个开关后 finishWriting 会把 moov 搬到 ftyp 后面，顺序变成
        // ftyp + moov + mdat，和能播的测试片一致。
        w.shouldOptimizeForNetworkUse = true
        // outputSettings = nil → 直通，不重编码：我们喂的已经是 VT 编好的 H.264
        let inp = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: desc)
        // **必须 false**：这是写文件，不是推流。
        //
        // 标 true 等于告诉 AVAssetWriter「数据源是实时的，跟不上就丢」。
        // 它于是走实时路径：反压时静默丢样本、且不保证 endSession 之前把
        // mvhd/tkhd 的总时长算准。结果是文件盒子全对、stts 却和 tkhd 对不上，
        // 车机这种会校验时长的文件式播放器就判「视频文件播放出错」。
        // 测试片走的是 AVAssetWriterInputPixelBufferAdaptor 的默认值(false)，
        // 这就是两者唯一的封装层面差异。
        inp.expectsMediaDataInRealTime = false
        guard w.canAdd(inp) else { return false }
        w.add(inp)
        guard w.startWriting() else { return false }
        w.startSession(atSourceTime: .zero)
        writer = w
        input = inp
        return true
    }

    // MARK: - 工具

    /// 校验一段 MP4 的盒子结构，返回 nil 表示没问题。
    ///
    /// 车机的报错只有"视频文件播放出错"一句话，没有任何可用的定位信息。
    /// 所以在发出去之前先自己检查一遍：ftyp 必须在最前、moov 必须存在、
    /// 而且要排在 mdat 之前（moov 在后的话它得下完整个文件才能开播，
    /// 这些车机通常只等几秒就超时，表现同样是"播放出错"）。
    static func validate(_ data: Data) -> String? {
        guard data.count > 1024 else { return "文件太小 \(data.count)B" }
        let b = [UInt8](data)
        func fourCC(_ at: Int) -> String {
            guard at + 4 <= b.count else { return "" }
            return String(bytes: b[at..<(at + 4)], encoding: .ascii) ?? ""
        }
        func be32(_ at: Int) -> Int {
            guard at + 4 <= b.count else { return 0 }
            return (Int(b[at]) << 24) | (Int(b[at + 1]) << 16) | (Int(b[at + 2]) << 8) | Int(b[at + 3])
        }
        guard fourCC(4) == "ftyp" else { return "首盒不是 ftyp（是 \(fourCC(4))" }

        var i = 0
        var sawMoov = false
        var sawMdat = false
        var moovBeforeMdat = false
        var boxes: [String] = []
        while i + 8 <= b.count {
            var size = be32(i)
            let type = fourCC(i + 4)
            boxes.append(type)
            if size == 1 {                       // 64 位长度
                guard i + 16 <= b.count else { break }
                size = (be32(i + 8) << 32) | be32(i + 12)
            } else if size == 0 {                // 到文件尾
                size = b.count - i
            }
            guard size >= 8 else { return "盒子 \(type) 长度非法 \(size)" }
            if type == "moov" { sawMoov = true }
            if type == "mdat" {
                sawMdat = true
                if sawMoov { moovBeforeMdat = true }
            }
            if i + size > b.count { return "盒子 \(type) 越界（声明 \(size)，剩余 \(b.count - i)）" }
            i += size
        }
        guard sawMoov else { return "缺 moov（盒子序列 \(boxes.joined(separator: ","))）" }
        guard sawMdat else { return "缺 mdat" }
        guard moovBeforeMdat else { return "moov 在 mdat 之后" }
        return nil
    }

    private static func makeSampleBuffer(payload: Data, format: CMVideoFormatDescription,
                                         pts: CMTime, duration: CMTime,
                                         keyframe: Bool) -> CMSampleBuffer? {
        let size = payload.count
        var block: CMBlockBuffer?
        // memoryBlock: nil + blockAllocator 是"延迟分配"：CoreMedia 只记下长度，
        // 真正要写入时才向 allocator 要内存。flags 里必须带 AssureMemoryNow，
        // 否则后面的 ReplaceDataBytes 会在一段还没分配的缓冲上拷贝——返回值是
        // noErr，但字节没落地，mdat 里全是零。文件结构完全合法（盒子对得上、
        // 长度对得上），播放器却解不出任何一帧，报的就是"视频文件播放出错"。
        // 这条正是"测试片能播、直播段不能播"最可能的死角：测试片走
        // AVAssetWriterInputPixelBufferAdaptor，内存由 Apple 侧保证；
        // 这条 passthrough 路径是我们自己造的 block buffer。
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: size,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: size,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == noErr, let bb = block else { return nil }
        guard CMBlockBufferAssureBlockMemory(bb) == noErr else { return nil }

        let ok: Bool = payload.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: bb,
                offsetIntoDestination: 0, dataLength: size) == noErr
        }
        guard ok else { return nil }

        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts,
                                        decodeTimeStamp: .invalid)
        var sampleSize = size
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sb) == noErr, let out = sb else { return nil }

        // 标出非关键帧。不标的话 AVAssetWriter 认为这一段所有 sample 都是同步帧，
        // stss 会把每一帧都写进去，moov 里的 seek 信息随之失真——严格的播放器
        // 会认为索引坏了。这里只标"非关键帧"，关键帧保持默认（是同步帧）。
        if !keyframe,
           let arr = CMSampleBufferGetSampleAttachmentsArray(out, createIfNecessary: true),
           CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return out
    }

    private static func be32(_ v: UInt32) -> [UInt8] {
        [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF),
         UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    private static func splitNALs(_ data: Data) -> [[UInt8]] {
        let b = [UInt8](data)
        var out: [[UInt8]] = []
        var i = 0
        var start = -1
        while i + 2 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                if start >= 0 { out.append(Array(b[start..<i])) }
                i += 3
                start = i
            } else {
                i += 1
            }
        }
        if start >= 0, start < b.count { out.append(Array(b[start..<b.count])) }
        return out.compactMap { nal in
            var n = nal
            while let last = n.last, last == 0 { n.removeLast() }
            return n.isEmpty ? nil : n
        }
    }
}
