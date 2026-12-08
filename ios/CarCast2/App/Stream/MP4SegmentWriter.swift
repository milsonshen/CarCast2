import Foundation
import AVFoundation
import CoreMedia

/// Annex-B H.264 → **一段完整、可寻址的普通 MP4 文件**（ftyp+moov+mdat，moov 在前）。
///
/// ## 为什么不再用 chunked 直播流
///
/// 实测：车机放 `/sample.mp4`（完整文件）正常，放 `/live.ts`、`/live.mp4`（chunked）
/// 都报「视频文件播放出错」。它说的是"文件"——这类车机的 DLNA 接收端是
/// **文件式**播放器：靠 Content-Length 建时间轴、判断能不能 seek。喂它一个
/// 没有总长的无限流，它的结论不是"这是直播"，而是"这个文件是坏的"。
///
/// 所以给它的必须是真文件：录一段（默认 6 秒）→ 封成合法完整 MP4 →
/// 带 Content-Length 发出去 → 播完再推下一段。
///
/// ## 为什么要让分段的每一个字节都像那支能播的测试片
///
/// 测试片是 `AVAssetWriterInputPixelBufferAdaptor` 按 `i/30` 精确构造的
/// **恒定帧率**文件。如果分段只在"能用"这个标准上过关，仍可能被车机拒——
/// 廉价解码器大量假设 stts 是均匀的（CFR）。而 ReplayKit 送帧是**变帧率**的：
/// 屏幕静止时靠保活每 200ms 才一帧。
///
/// 两个坑叠在一起就是"盒子全对、画面就是不出来"：
///
///  1. 每帧按固定 1/30 写 stts → 25 帧的段声明 0.83 秒，mdat 里却是 5 秒内容，
///     时间轴和实际长度对不上，车机算"播完了"和解封装器冲突。
///  2. 按真实间隔写 stts → 时长对了，但 stts 变成不均匀的 VFR 表，
///     只吃 CFR 的解码器又倒了。
///
/// 解法是**补帧**：按名义帧率（30fps）走帧号，真实时间过去了 N 个名义帧，
/// 就把当前这帧重复写 N 次。于是：
///   - stts 每项时长都等于 1/30 → 严格 CFR，和测试片同构
///   - 总时长 = 段内真实墙钟长度 → mvhd/tkhd 对得上
///   - 重复的是同一份 NALU，语义就是"画面没变"，解码器重解一遍得到同一张图
///
/// 封装本身用 **AVAssetWriter 直通（passthrough）**，不手写盒子：
/// 测试片就是 AVAssetWriter 写的，用同一个封装器，moov/stbl 的每个字节都是它认得的形状。
/// 手写 stsc/stco 只要有一处不合规，车机给的就是"文件损坏"。
final class MP4SegmentWriter {
    private let timescale: UInt32 = 90_000
    private let width: Int
    private let height: Int
    /// 名义帧率。必须和 ScreenEncoder 的 fps 一致。
    private let fps: Int

    private(set) var sps: [UInt8]?
    private(set) var pps: [UInt8]?

    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var formatDesc: CMVideoFormatDescription?
    private let outputURL: URL

    /// 已写出的样本数（= 段内名义帧号）
    private(set) var sampleCount = 0
    /// 这段在时间轴上的实际时长（秒）= 样本数 / 名义帧率。
    /// 和墙钟不是一回事：补帧时两者相等，被 maxFill 截断时它更短。
    var encodedSeconds: Double { Double(sampleCount) * nominalDuration }
    /// 收到过 IDR 才说明这段能独立解码
    private(set) var hasKeyframe = false
    /// 首帧的广播时刻（段内时间从这里归零）
    private var firstPts: Double = -1
    /// 这段的起始广播时刻，供日志/时长核对
    private(set) var startSeconds: Double = -1

    /// 待写的这一帧（等下一帧到达才知道该补几遍）
    private var pendingPayload: Data?
    private var pendingKey: Bool = false

    /// 一次最多补多少帧。保活路径最长间隔 200ms，30fps 下是 6 帧；
    /// 留到 20 是给"卡死两秒后突然来一帧"兜底，再多就说明该切段了。
    private static let maxFill = 20

    /// 名义帧时长（秒）
    private var nominalDuration: Double { 1.0 / Double(max(fps, 1)) }

    init(width: Int = 1280, height: Int = 720, fps: Int = 30) {
        self.width = width - width % 2
        self.height = height - height % 2
        self.fps = max(1, min(fps, 60))
        let name = "carcast-seg-\(UUID().uuidString).mp4"
        self.outputURL = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    }

    /// 继承上一段的 SPS/PPS。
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

    /// 喂一个 Annex-B 访问单元。返回 false 表示这段还没法用（缺 IDR / 缺参数集 / 写入失败）。
    @discardableResult
    func append(_ au: Data, keyframe: Bool, seconds: Double) -> Bool {
        let raw = MP4SegmentWriter.splitNALs(au)
        guard !raw.isEmpty else { return false }

        // 抽出参数集（SPS/PPS 进 avcC / format description，不算 sample 数据）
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
        // 段首如果是 P 帧，单独拿出来放不了——等 IDR 再开始记
        if !hasKeyframe { return false }

        guard let s = sps, let p = pps else { return false }
        if formatDesc == nil {
            guard startWriter(sps: s, pps: p) else { return false }
        }

        if firstPts < 0 { firstPts = seconds; startSeconds = seconds }
        var rel = max(0, seconds - firstPts)
        // 时间倒退（时钟抖动/广播重启）：按名义帧往后挪，保证严格单调
        if sampleCount > 0, rel * Double(fps) < Double(sampleCount) {
            rel = Double(sampleCount) * nominalDuration
        }

        // 先把手上那帧按"真实经过了几个名义帧"补写出去。
        //
        // want = 这一帧到达时，时间轴上**应该已经填满**多少格（从 0 到 rel）。
        // 手上这帧覆盖的正是 [上一帧, 这一帧) 这段，grid 数就是 want - sampleCount。
        // 注意别写成 round(rel*fps)+1：那会把每一段都撑成两倍长，
        // 声明时长与实录对不上，自检直接判「时间轴错位」，一段都推不出去。
        if let prev = pendingPayload {
            let want = Int((rel * Double(fps)).rounded())
            // 帧来得比名义帧率还密时 want - sampleCount 会是 0 或负
            // 这时也必须写一格：宁可时长略偏，不能丢帧（丢的可能正是 IDR）
            let fill = min(max(want - sampleCount, 1), MP4SegmentWriter.maxFill)
            for k in 0..<fill {
                // 补写的重复帧只有第一格是真同步样本，其余按普通帧记。
                // stss 里挂一串连续 IDR 虽然合法，但 seek 表会失真；
                // 而内容本来就是同一张图，标成普通帧解码结果完全一样。
                if !emit(prev, keyframe: pendingKey && k == 0) {
                    // writer 反压或出错：整段已经不可信，别再继续往里塞
                    print("[MP4SegmentWriter] 样本写入失败 @\(sampleCount)，本段作废")
                    return false
                }
            }
        }
        pendingPayload = payload
        pendingKey = keyframe
        return true
    }

    /// 真正交给 AVAssetWriter 的一步：写一个样本，时长恒为 1/fps
    private func emit(_ payload: Data, keyframe: Bool) -> Bool {
        guard let input = input, let fd = formatDesc else { return false }
        // writer 消费得比我们喂得慢时会短暂 false。这里最多等 80ms；
        // 直接丢帧会丢关键帧、整段作废，宁可等一下。
        var waits = 0
        while !input.isReadyForMoreMediaData && waits < 80 {
            Thread.sleep(forTimeInterval: 0.001)
            waits += 1
        }
        guard input.isReadyForMoreMediaData else { return false }

        // 每个样本恰好占 timescale/fps 个 tick（90000/30 = 3000）。
        // 因为是整数，stts 每一项都完全相同 → 严格 CFR，和测试片同构。
        let tick = Int(timescale) / fps
        let pts = CMTime(value: CMTimeValue(sampleCount * tick),
                         timescale: CMTimeScale(timescale))
        let dur = CMTime(value: CMTimeValue(tick), timescale: CMTimeScale(timescale))
        guard let sample = MP4SegmentWriter.makeSampleBuffer(
            payload: payload, format: fd, pts: pts, duration: dur,
            keyframe: keyframe) else { return false }
        guard input.append(sample) else { return false }
        sampleCount += 1
        return true
    }

    /// 吐一个完整 MP4。没有可用样本时回调 nil。
    ///
    /// **异步**：AVAssetWriter 的 finishWriting 要重排 moov、回写偏移，
    /// 同步等它 200ms 就是丢帧、画面抖。回调在后台队列给结果。
    func finish(completion: @escaping (Data?) -> Void) {
        // 最后一帧没有"下一帧"来触发补写，补 1 帧收尾。
        // 绝不留 0 时长样本——那会让 mvhd/tkhd 和样本表对不上。
        if let last = pendingPayload {
            _ = emit(last, keyframe: pendingKey)
            pendingPayload = nil
        }

        guard let writer = writer, let input = input, sampleCount > 0 else {
            abortWriter()
            completion(nil)
            return
        }
        // 不调 endSession：让 AVAssetWriter 按"最后样本 PTS + 时长"收尾，
        // 和能播的 /sample.mp4 走完全同一条路径。
        input.markAsFinished()

        let url = outputURL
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
        pendingPayload = nil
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
        guard status == noErr, let desc = fd else {
            print("[MP4SegmentWriter] 建 format description 失败 \(status)")
            return false
        }
        formatDesc = desc

        try? FileManager.default.removeItem(at: outputURL)
        guard let w = try? AVAssetWriter(outputURL: outputURL, fileType: .mp4) else { return false }
        // moov 必须排在 mdat 之前（fast start）。
        //
        // AVAssetWriter 默认把 moov 写在文件末尾：播放器得先读到文件尾才能拿到
        // sample table、才能建时间轴。PC 播放器会 seek 过去，没问题；
        // 车机这个文件式播放器不 seek，它顺着往后读——读到 mdat 里一堆 H.264
        // 裸数据却还没见过 moov，结论就是"视频文件播放出错"。
        // 打开这个开关后 finishWriting 会把 moov 搬到 ftyp 后面。
        w.shouldOptimizeForNetworkUse = true
        // outputSettings = nil → 直通，不重编码：喂进去的已经是 VT 编好的 H.264
        let inp = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: desc)
        // 必须 false：这是写文件，不是推流。
        // 标 true 等于告诉 AVAssetWriter「数据源实时，跟不上就丢」，它会走实时路径，
        // 反压时静默丢样本。测试片用的是默认值(false)，这里保持一致。
        inp.expectsMediaDataInRealTime = false
        guard w.canAdd(inp) else { return false }
        w.add(inp)
        guard w.startWriting() else {
            print("[MP4SegmentWriter] startWriting 失败 \(String(describing: w.error))")
            return false
        }
        w.startSession(atSourceTime: .zero)
        writer = w
        input = inp
        return true
    }

    // MARK: - 盒子里程碑

    /// 校验一段 MP4 的盒子结构，返回 nil 表示没问题。
    ///
    /// 车机的报错只有"视频文件播放出错"一句话，所以在发出去之前先自己检查：
    /// ftyp 在最前、moov 和 mdat 都在、没有越界的盒子。
    ///
    /// **不检查 moov 是否在 mdat 之前**：这台车能播的 /sample.mp4 就是
    /// AVAssetWriter 默认输出（moov 在文件尾），说明它的播放器会 seek 到尾部取
    /// moov。把"moov 前置"当硬性条件会把自己产出的段全部拦下，反而什么都不推。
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
        guard fourCC(4) == "ftyp" else { return "首盒不是 ftyp（实际 \(fourCC(4))）" }

        var i = 0
        var sawMoov = false
        var sawMdat = false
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
            if type == "mdat" { sawMdat = true }
            if i + size > b.count {
                return "盒子 \(type) 越界（声明 \(size)，剩余 \(b.count - i)）"
            }
            i += size
        }
        guard sawMoov else { return "缺 moov（盒子序列 \(boxes.prefix(6).joined(separator: ","))）" }
        guard sawMdat else { return "缺 mdat" }
        return nil
    }

    /// 一行摘要，供 UI 流水显示。车机只会说"播放出错"，这行是唯一能对照的现场。
    static func summarize(_ data: Data) -> String {
        let b = [UInt8](data)
        func fourCC(_ at: Int) -> String {
            guard at + 4 <= b.count else { return "" }
            return String(bytes: b[at..<(at + 4)], encoding: .ascii) ?? ""
        }
        func be32(_ at: Int) -> Int {
            guard at + 4 <= b.count else { return 0 }
            return (Int(b[at]) << 24) | (Int(b[at + 1]) << 16)
                | (Int(b[at + 2]) << 8) | Int(b[at + 3])
        }
        var i = 0
        var seq: [String] = []
        var moovAt = -1
        while i + 8 <= b.count, seq.count < 8 {
            var size = be32(i)
            let type = fourCC(i + 4)
            if size == 1 {
                guard i + 16 <= b.count else { break }
                size = (be32(i + 8) << 32) | be32(i + 12)
            } else if size == 0 {
                size = b.count - i
            }
            guard size >= 8 else { break }
            seq.append(type)
            if type == "moov", moovAt < 0 { moovAt = i }
            i += size
        }
        let dur = declaredDuration(data).map { String(format: "%.2fs", $0) } ?? "?s"
        return "\(seq.joined(separator: "+")) moov@\(moovAt) \(dur) \(data.count / 1024)KB"
    }

    /// 从 moov/mvhd 读出声明的时长（秒），用来和实录墙钟对账。
    /// 声明 0.8 秒却录了 6 秒，就是 stts 时长算错，车机必挂。
    static func declaredDuration(_ data: Data) -> Double? {
        guard let moovPayload = payload(of: "moov", in: data),
              let mvhd = payload(of: "mvhd", in: moovPayload) else { return nil }
        let b = [UInt8](mvhd)
        guard b.count >= 24 else { return nil }
        func be32(_ at: Int) -> UInt32 {
            guard at + 4 <= b.count else { return 0 }
            return (UInt32(b[at]) << 24) | (UInt32(b[at + 1]) << 16)
                | (UInt32(b[at + 2]) << 8) | UInt32(b[at + 3])
        }
        let version = b[0]
        // payload 起始已跳过 size+type 8 字节：
        // v0: ver+flags(4) ctime(4) mtime(4) timescale(4) duration(4)
        // v1: ver+flags(4) ctime(8) mtime(8) timescale(4) duration(8)
        if version == 1 {
            guard b.count >= 32 else { return nil }
            let scale = be32(20)
            let hi = be32(24), lo = be32(28)
            guard scale > 0 else { return nil }
            return (Double(hi) * 4294967296.0 + Double(lo)) / Double(scale)
        } else {
            let scale = be32(12)
            let dur = be32(16)
            guard scale > 0 else { return nil }
            return Double(dur) / Double(scale)
        }
    }

    /// 在 data 的**顶层**找名为 name 的盒子，返回 payload（不含头）。
    /// 只查一层：mvhd 就在 moov 的 payload 顶层，往深处走会撞到 trak/tkhd 的时长。
    private static func payload(of name: String, in data: Data) -> Data? {
        let b = [UInt8](data)
        func fourCC(_ at: Int) -> String {
            guard at + 4 <= b.count else { return "" }
            return String(bytes: b[at..<(at + 4)], encoding: .ascii) ?? ""
        }
        func be32(_ at: Int) -> Int {
            guard at + 4 <= b.count else { return 0 }
            return (Int(b[at]) << 24) | (Int(b[at + 1]) << 16)
                | (Int(b[at + 2]) << 8) | Int(b[at + 3])
        }
        var i = 0
        while i + 8 <= b.count {
            var size = be32(i)
            var headerLen = 8
            if size == 1 {
                guard i + 16 <= b.count else { return nil }
                size = (be32(i + 8) << 32) | be32(i + 12)
                headerLen = 16
            } else if size == 0 {
                size = b.count - i
            }
            guard size >= headerLen, i + size <= b.count else { return nil }
            if fourCC(i + 4) == name {
                let lo = data.startIndex + i + headerLen
                let hi = data.startIndex + i + size
                return data.subdata(in: lo..<hi)
            }
            i += size
        }
        return nil
    }

    // MARK: - 造样本

    private static func makeSampleBuffer(payload: Data, format: CMVideoFormatDescription,
                                        pts: CMTime, duration: CMTime,
                                        keyframe: Bool) -> CMSampleBuffer? {
        let size = payload.count
        var block: CMBlockBuffer?
        // memoryBlock: nil + allocator 是"延迟分配"：CoreMedia 只记长度，真正要写时才要内存。
        // flags 必须带 AssureMemoryNow，否则 ReplaceDataBytes 会在一段还没分配的缓冲上拷贝——
        // 返回值是 noErr，但字节没落地，mdat 里全是零：盒子全合法、长度全对，
        // 播放器却解不出任何一帧，报的正是"视频文件播放出错"。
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

        let copied: Bool = payload.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: bb,
                offsetIntoDestination: 0, dataLength: size) == noErr
        }
        guard copied else { return nil }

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

        // 标出非关键帧。不标的话 AVAssetWriter 认为所有样本都是同步帧，
        // stss 里塞满每一帧，moov 的 seek 信息失真——严格播放器会判索引坏了。
        if !keyframe,
           let arr = CMSampleBufferGetSampleAttachmentsArray(out, createIfNecessary: true),
           CFArrayGetCount(arr) > 0,
           let raw = CFArrayGetValueAtIndex(arr, 0) {
            let dict = Unmanaged<CFMutableDictionary>.fromOpaque(raw).takeUnretainedValue()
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
