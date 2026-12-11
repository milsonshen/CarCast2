import Foundation
import AVFoundation
import CoreVideo
import CoreMedia

/// 把段内的裸访问单元重新做成**和 `/sample.mp4` 同一种文件**。
///
/// ## 为什么要多绕这一圈
///
/// 实测事实只有两条：
///
///   `/sample.mp4`（SampleMovie：像素缓冲 → AVAssetWriter 编码 → MP4）→ 车机正常播
///   `/segN.mp4`（本仓 MP4SegmentWriter：手工造 CMSampleBuffer → AVAssetWriter 直通）→ 车机报“播放出错”
///
/// 两个文件的盒子都是 AVAssetWriter 写的，尺寸/档位/帧率/关键帧间隔都一样。
/// 剩下的差别只有两处：
///
///   1. 样本是**我们手工造的**（CMBlockBufferCreateWithMemoryBlock + ReplaceDataBytes）
///   2. 打开过 `shouldOptimizeForNetworkUse`（moov 前置），而测试片是默认的 moov 在尾
///
/// 而 `/sample.mp4` 能播，恰恰证明这台车的播放器**会读文件尾拿 moov**——
/// 那第 2 条就不是它拒播的理由，只剩第 1 条。
///
/// 与其继续猜手工样本缓冲哪里不合它的胃口，不如把它整个绕开：
///
///   直通封装的段（本机 AVFoundation 可解，SegmentRecorder 已自检过）
///     → AVAssetReader 解回像素
///     → 用 SampleMovie **一字不差的那套 writer 设置**重新编码
///
/// 产出的文件在结构上是测试片的复制品，只是内容换成了屏幕画面。
/// 代价是每段多一次解 + 一次编（720p30 大约几百毫秒），跑在独立串行队列上，
/// 不占收帧链。
enum SegmentMovieBuilder {
    static let fps: Int32 = 30

    /// 重写一段 MP4。入参是直通封装出来的字节，返回同内容的“测试片同款”文件。
    ///
    /// 返回的时长按**实际写入的帧数**算（frames/fps），比入参声明的时长更可信：
    /// 换段节奏要跟车机真正拿到的长度对齐，差半秒就会打断还在播的那段。
    static func rewrap(_ raw: Data) -> (data: Data, seconds: Double)? {
        guard raw.count > 1024 else { return nil }

        let dir = FileManager.default.temporaryDirectory
        let tag = UUID().uuidString
        let inURL = dir.appendingPathComponent("carcast-rewrap-in-\(tag).mp4")
        let outURL = dir.appendingPathComponent("carcast-rewrap-out-\(tag).mp4")
        defer {
            try? FileManager.default.removeItem(at: inURL)
            try? FileManager.default.removeItem(at: outURL)
        }
        guard (try? raw.write(to: inURL)) != nil else {
            print("[SegmentMovieBuilder] 写临时入参失败")
            return nil
        }

        let asset = AVURLAsset(url: inURL,
                               options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        // 本地刚写完的文件，同步等一次 tracks 就绪最省事；异步回调里再碰 reader 会跨线程。
        //
        // 结果放在引用类型里而不是捕获一个 `var`：这个 completion 在别的线程跑，
        // 直接在闭包里改外部 var 在 Swift 6 语言模式下会被判成并发写入错误。
        final class TracksFlag { var ok = false }
        let flag = TracksFlag()
        let sem = DispatchSemaphore(value: 0)
        asset.loadValuesAsynchronously(forKeys: ["tracks"]) {
            var err: NSError?
            flag.ok = asset.statusOfValue(forKey: "tracks", error: &err) == .loaded
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5)
        guard flag.ok, let track = asset.tracks(withMediaType: .video).first else {
            print("[SegmentMovieBuilder] 入参里没有视频轨")
            return nil
        }

        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        // 尺寸必须取自入参轨道本身，不能再用写死的画布常量：
        // 编码器的画布现在跟着手机屏幕的宽高比走（竖屏就是竖屏），
        // 这里要是还按 1280×720 解，画面会被拉扁。
        let size = track.naturalSize
        let width = max(2, Int(size.width.rounded()) - Int(size.width.rounded()) % 2)
        let height = max(2, Int(size.height.rounded()) - Int(size.height.rounded()) % 2)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        // 必须让 reader 拷一份：池子里的缓冲在下次 copyNextSampleBuffer 之后可能被复用，
        // 而 adaptor 是异步消费的，不拷就会把后一帧的数据写进前一帧。
        output.alwaysCopiesSampleData = true
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else {
            print("[SegmentMovieBuilder] reader.startReading 失败 \(String(describing: reader.error))")
            return nil
        }

        // ↓↓↓ 从这里到 markAsFinished，和 SampleMovie.build() 的 writer 部分逐字对齐。
        //     任何一处不同都会让“车机能播测试片”这条已知事实不再适用。
        try? FileManager.default.removeItem(at: outURL)
        guard let writer = try? AVAssetWriter(outputURL: outURL, fileType: .mp4) else { return nil }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 3_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264MainAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: 30,
                AVVideoAllowFrameReorderingKey: false
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input, sourcePixelBufferAttributes: attrs)

        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        guard writer.startWriting() else {
            print("[SegmentMovieBuilder] startWriting 失败 \(String(describing: writer.error))")
            return nil
        }
        writer.startSession(atSourceTime: .zero)

        var written = 0
        while let sb = output.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            var waits = 0
            while !input.isReadyForMoreMediaData && waits < 400 {
                Thread.sleep(forTimeInterval: 0.002)
                waits += 1
            }
            guard input.isReadyForMoreMediaData else { break }
            // 时间轴按帧号重排：入参已经是严格 CFR（SegmentRecorder 补过帧），
            // 这里用 i/fps 就等于把它原样搬到新文件里，不引入任何漂移。
            let pts = CMTime(value: CMTimeValue(written), timescale: fps)
            if !adaptor.append(pb, withPresentationTime: pts) { break }
            written += 1
        }
        input.markAsFinished()

        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        _ = done.wait(timeout: .now() + 20)
        reader.cancelReading()

        guard writer.status == .completed else {
            print("[SegmentMovieBuilder] 重写失败 \(String(describing: writer.error))")
            return nil
        }
        guard let data = try? Data(contentsOf: outURL), data.count > 1024 else { return nil }
        let seconds = Double(written) / Double(fps)
        print("[SegmentMovieBuilder] 重写 \(written) 帧 → \(data.count / 1024)KB / \(String(format: "%.2f", seconds))s")
        return (data, seconds)
    }
}
