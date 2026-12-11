import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo
import Accelerate

/// VT 输出回调（C 函数指针），通过 refcon 转回 Swift 实例
private let vtSinkCallback: VTCompressionOutputCallback = { refcon, _, status, flags, sampleBuffer in
    guard let refcon = refcon else { return }
    let enc = Unmanaged<ScreenEncoder>.fromRefcon(refcon)
    enc.handleOutput(status: status, flags: flags, sampleBuffer: sampleBuffer)
}

private extension Unmanaged where Instance: AnyObject {
    static func fromRefcon(_ p: UnsafeMutableRawPointer) -> ScreenEncoder {
        Unmanaged<ScreenEncoder>.fromOpaque(p).takeUnretainedValue()
    }
}

/// 屏幕帧编码器：吃 ReplayKit 的 CVPixelBuffer，合成到固定画布上再编码。
///
/// 为什么一定要固定画布，而不是"按原尺寸缩一下"：
///  用户的测试片是 1280×720 / Main / Level 3.1 的普通 MP4，车机放得很好。
///  直播流如果按 iPhone 原尺寸（1290×2796 竖屏）走，就是 886×1920、Level 4.x、
///  竖屏宽高比——这三点里任何一点都可能让车机的硬解器直接拒绝，
///  表现恰好就是"拉到了数据但播放失败"。
///
///  所以这里统一输出 **1280×720 横屏黑底画布**：把捕获到的手机画面等比缩放进画布中央，
///  两侧留黑。这样直播流的分辨率、宽高比、Level 和能播的测试片完全一致，
///  把"格式"这个变量彻底消掉。
final class ScreenEncoder {
    private var session: VTCompressionSession?
    /// 输出（画布）尺寸
    private let width: Int
    private let height: Int
    private let sourceWidth: Int
    private let sourceHeight: Int
    private let fps: Int
    var onNALU: ((Data, Bool) -> Void)?

    private var sps: Data?
    private var pps: Data?
    private let lock = NSLock()
    private var needsKeyframe = true
    private var lastPTS: CMTime = .invalid

    /// 画布缓冲池
    private var canvasPool: CVPixelBufferPool?
    /// 缩放中间缓冲池（尺寸 = 等比缩放后的内容尺寸）
    private var contentPool: CVPixelBufferPool?
    private var contentWidth = 0
    private var contentHeight = 0

    /// 车机能稳解的画布尺寸。1280×720 = Level 3.1，几乎所有硬解器都吃。
    /// 画布尺寸不再写死成 1280×720。
    ///
    /// 之前固定横屏画布，竖屏手机（1290×2796）等比塞进去只有 332×720 那么窄一条，
    /// 左右各有 474px 纯黑。实测推出去的段是 1280×720、亮度 0.06——
    /// 也就是「画面确实在里面，但被压成了中间 26% 宽的一条，其余全是黑」。
    /// 车机把它铺满屏幕，看到的自然不像手机画面。
    ///
    /// 现在画布直接跟源同宽高比：短边 720，长边不超过 1600，全部铺满，没有黑边。
    /// 车机会自己按屏幕比例做 letterbox，那是它的事，我们至少交出去的是一整帧画面。
    static let canvasShortSide = 720
    static let canvasLongSideMax = 1600

    /// 兼容旧引用（PipeTestMovie / 默认参数用），实际编码尺寸由源决定
    static let canvasWidth = 1280
    static let canvasHeight = 720

    /// 按源宽高比算出铺满的画布尺寸
    static func canvas(forSource w: Int, _ h: Int) -> (Int, Int) {
        guard w > 0, h > 0 else { return (canvasWidth, canvasHeight) }
        let shortSide = Double(Self.canvasShortSide)
        let longSideCap = Double(Self.canvasLongSideMax)
        let scale: Double
        if w >= h {
            // 横屏源：宽是长边
            scale = min(shortSide / Double(h), longSideCap / Double(w))
        } else {
            scale = min(shortSide / Double(w), longSideCap / Double(h))
        }
        var nw = Int((Double(w) * scale).rounded())
        var nh = Int((Double(h) * scale).rounded())
        nw -= nw % 2; nh -= nh % 2
        return (max(2, nw), max(2, nh))
    }

    /// 输出帧率上限，屏幕捕获是变帧率的，靠这个压平
    var targetInterval: Double { 1.0 / Double(fps) }

    /// 等比缩放到画布内（不裁切，长边不超画布）
    static func fit(_ w: Int, _ h: Int,
                    into cw: Int = canvasWidth, _ ch: Int = canvasHeight) -> (Int, Int) {
        guard w > 0, h > 0, cw > 0, ch > 0 else { return (2, 2) }
        let scale = min(Double(cw) / Double(w), Double(ch) / Double(h))
        var nw = Int((Double(w) * scale).rounded())
        var nh = Int((Double(h) * scale).rounded())
        nw -= nw % 2; nh -= nh % 2          // VT 要偶数
        return (max(2, min(nw, cw)), max(2, min(nh, ch)))
    }

    init(sourceWidth: Int, sourceHeight: Int, fps: Int = 30,
         canvasWidth: Int = 0,
         canvasHeight: Int = 0) {
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        // 0 表示“跟源同宽高比自动算”。显式传了就照传的来（PipeTestMovie 会传满幅）。
        let canvas: (Int, Int) = (canvasWidth > 0 && canvasHeight > 0)
            ? (canvasWidth, canvasHeight)
            : ScreenEncoder.canvas(forSource: sourceWidth, sourceHeight)
        self.width = canvas.0 - canvas.0 % 2
        self.height = canvas.1 - canvas.1 % 2
        self.fps = fps
        let fitted = ScreenEncoder.fit(sourceWidth, sourceHeight, into: width, height)
        self.contentWidth = fitted.0
        self.contentHeight = fitted.1

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var s: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA
            ] as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: vtSinkCallback, refcon: refcon,
            compressionSessionOut: &s
        )
        guard status == noErr, let session = s else {
            print("[ScreenEncoder] create failed: \(status) \(width)x\(height)")
            return
        }
        self.session = session
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        // Profile/Level 必须和"车机能播的测试片"逐字节同一档。
        //
        // 测试片走的是 AVVideoProfileLevelH264MainAutoLevel，由 AVFoundation
        // 自己挑 level（720p30 下通常落 3.1）。而这里之前显式写死 Main 4.0：
        // 码流本身没坏，但 SPS 里声明的 level_idc 比解码器支持的高，
        // 车机拿到 SPS 第一件事就是拒绝——它给的提示恰好就是
        // 「视频文件播放出错」。所以这里改成 AutoLevel，让 VT 自己算，
        // 和测试片用同一条判定路径。
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_Main_AutoLevel)
        // 720p 给 2.5Mbps 足够；再高车机 WiFi 抖动时容易卡
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: 2_500_000))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate,
                             value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering,
                             value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
                             value: NSNumber(value: 1.0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                             value: [NSNumber(value: 3_200_000 / 8), NSNumber(value: 1)] as CFArray)
        VTCompressionSessionPrepareToEncodeFrames(session)
        print("[ScreenEncoder] canvas \(width)x\(height) content \(contentWidth)x\(contentHeight) from \(sourceWidth)x\(sourceHeight) @\(fps)")
    }

    func requestKeyframe() {
        lock.lock(); needsKeyframe = true; lock.unlock()
    }

    /// 直接喂像素缓冲；时间戳由调用方给。
    ///
    /// - Parameter allowThrottle: true 时按帧率上限丢重复帧（正常取帧路径）；
    ///   false 用于静态画面保活重发——那时本来就没有新帧，必须无条件编码。
    @discardableResult
    func encode(_ pb: CVPixelBuffer, pts: CMTime, allowThrottle: Bool = true) -> Bool {
        guard let session = session else { return false }
        if allowThrottle, lastPTS.isValid {
            let delta = CMTimeGetSeconds(CMTimeSubtract(pts, lastPTS))
            if delta < targetInterval * 0.7 { return false }
        }
        lastPTS = pts

        lock.lock()
        let force = needsKeyframe
        if force { needsKeyframe = false }
        lock.unlock()

        guard let input = composite(pb) else { return false }

        let props: CFDictionary? = force
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil
        let st = VTCompressionSessionEncodeFrame(
            session, imageBuffer: input,
            presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: Int32(fps)),
            frameProperties: props, sourceFrameRefcon: nil, infoFlagsOut: nil
        )
        return st == noErr
    }

    // MARK: - 合成到画布

    /// 把源帧等比缩放到 contentWidth×contentHeight，居中贴到 1280×720 黑底画布上
    private func composite(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        guard let canvas = buffer(from: canvasPoolRef, width: width, height: height) else {
            return nil
        }
        guard let content = buffer(from: contentPoolRef,
                                   width: contentWidth, height: contentHeight) else {
            return nil
        }

        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(content, [])
        CVPixelBufferLockBaseAddress(canvas, [])

        defer {
            CVPixelBufferUnlockBaseAddress(canvas, [])
            CVPixelBufferUnlockBaseAddress(content, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }

        guard let sBase = CVPixelBufferGetBaseAddress(src),
              let cBase = CVPixelBufferGetBaseAddress(content),
              let dBase = CVPixelBufferGetBaseAddress(canvas) else { return nil }

        // 1) 缩放
        var s = vImage_Buffer(data: sBase,
                              height: vImagePixelCount(CVPixelBufferGetHeight(src)),
                              width: vImagePixelCount(CVPixelBufferGetWidth(src)),
                              rowBytes: CVPixelBufferGetBytesPerRow(src))
        var c = vImage_Buffer(data: cBase,
                              height: vImagePixelCount(contentHeight),
                              width: vImagePixelCount(contentWidth),
                              rowBytes: CVPixelBufferGetBytesPerRow(content))
        let err = vImageScale_ARGB8888(&s, &c, nil, vImage_Flags(kvImageHighQualityResampling))
        if err != kvImageNoError {
            print("[ScreenEncoder] scale failed \(err)")
            return nil
        }

        // 2) 画布清零（黑），再把内容逐行拷到中间
        let dBytes = CVPixelBufferGetBytesPerRow(canvas)
        let cBytes = CVPixelBufferGetBytesPerRow(content)
        memset(dBase, 0, dBytes * height)
        let x = (width - contentWidth) / 2
        let y = (height - contentHeight) / 2
        // 只拷有效像素，不能把 content 行的尾部对齐填充也搬过去
        let copyBytes = contentWidth * 4
        for row in 0..<contentHeight {
            let dst = dBase.advanced(by: (y + row) * dBytes + x * 4)
            let srcRow = cBase.advanced(by: row * cBytes)
            memcpy(dst, srcRow, copyBytes)
        }
        return canvas
    }

    private var canvasPoolRef: CVPixelBufferPool? {
        if canvasPool == nil {
            canvasPool = makePool(width: width, height: height)
        }
        return canvasPool
    }

    private var contentPoolRef: CVPixelBufferPool? {
        // 只在首次创建。早先的写法拿 content 尺寸和画布尺寸比较，两者本来就不等，
        // 结果每帧都重建一次池子——白白分配几 MB 并且拖慢编码。
        if contentPool == nil {
            contentPool = makePool(width: contentWidth, height: contentHeight)
        }
        return contentPool
    }

    private func makePool(width w: Int, height h: Int) -> CVPixelBufferPool? {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: false,
        ]
        var p: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p) == kCVReturnSuccess else {
            return nil
        }
        return p
    }

    private func buffer(from pool: CVPixelBufferPool?, width w: Int, height h: Int) -> CVPixelBuffer? {
        guard let pool = pool else { return nil }
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess else {
            return nil
        }
        return pb
    }

    func stop() {
        if let s = session {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .positiveInfinity)
            VTCompressionSessionInvalidate(s)
        }
        session = nil
    }

    fileprivate func handleOutput(status: OSStatus, flags: VTEncodeInfoFlags, sampleBuffer: CMSampleBuffer?) {
        guard status == noErr, let sb = sampleBuffer else { return }
        guard var data = Self.annexB(from: sb) else { return }
        let isKey = Self.containsIDR(data)

        if isKey || sps == nil {
            Self.cacheParameterSets(from: sb, sps: &sps, pps: &pps)
        }

        // 裸 TS / HLS 分片里没有容器头，解码器只能从码流里拿参数集。
        // 每个关键帧前内联 SPS + PPS，否则车机拿到 slice 也初始化不了，
        // 表现就是"能拉到数据但播放失败"。普通 MP4 之所以能播，是因为 moov 里自带参数集。
        var out = Data()
        if isKey {
            out.append(contentsOf: [0, 0, 0, 1, 0x09, 0xF0] as [UInt8])   // AUD
            if let s = sps {
                out.append(contentsOf: [0, 0, 0, 1] as [UInt8])
                out.append(s)
            }
            if let p = pps {
                out.append(contentsOf: [0, 0, 0, 1] as [UInt8])
                out.append(p)
            }
        }
        out.append(data)
        onNALU?(out, isKey)
    }

    private static func cacheParameterSets(from sb: CMSampleBuffer,
                                           sps: inout Data?, pps: inout Data?) {
        guard let fmt = CMSampleBufferGetFormatDescription(sb) else { return }
        var count = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        guard count >= 2 else { return }
        var ptr: UnsafePointer<UInt8>?
        var size = 0
        if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            fmt, parameterSetIndex: 0, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
           let p = ptr, size > 0 {
            sps = Data(bytes: p, count: size)
        }
        ptr = nil; size = 0
        if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            fmt, parameterSetIndex: 1, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
           let p = ptr, size > 0 {
            pps = Data(bytes: p, count: size)
        }
    }

    private static func containsIDR(_ data: Data) -> Bool {
        let b = [UInt8](data)
        var i = 0
        while i + 4 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 0, b[i + 3] == 1 {
                if (b[i + 4] & 0x1F) == 5 { return true }
                i += 4
            } else { i += 1 }
        }
        return false
    }

    /// CMSampleBuffer → Annex-B（VT 输出 AVCC 长度前缀，转 0x00000001 起始码）
    static func annexB(from sb: CMSampleBuffer) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(sb) else { return nil }
        var length: Int = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                    totalLengthOut: &length, dataPointerOut: &dataPtr)
        guard let p = dataPtr, length > 0 else { return nil }
        let raw = Data(bytes: p, count: length)
        let out = NSMutableData()
        let startCode: [UInt8] = [0, 0, 0, 1]
        var offset = 0
        while offset + 4 <= raw.count {
            let b0 = UInt32(raw[offset]); let b1 = UInt32(raw[offset + 1])
            let b2 = UInt32(raw[offset + 2]); let b3 = UInt32(raw[offset + 3])
            let n = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
            offset += 4
            guard n > 0, offset + n <= raw.count else { break }
            out.append(Data(startCode))
            out.append(raw.subdata(in: offset..<(offset + n)))
            offset += n
        }
        return out as Data
    }

    /// 已经是 Annex-B 的输入（ReplayKit 偶尔直接给带起始码的），原样透传
    static func isAnnexB(_ data: Data) -> Bool {
        let b = [UInt8](data.prefix(4))
        if b.count < 3 { return false }
        return b[0] == 0 && b[1] == 0 && (b[2] == 1 || (b.count > 3 && b[2] == 0 && b[3] == 1))
    }
}
