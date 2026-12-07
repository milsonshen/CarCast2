import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo
import UIKit

/// VT 输出回调（C 函数指针），通过 refcon 转回 Swift 实例
private let vtSinkCallback: VTCompressionOutputCallback = { refcon, _, status, flags, sampleBuffer in
    guard let refcon = refcon else { return }
    let enc = Unmanaged<ScreenEncoder>.fromOpaque(refcon).takeUnretainedValue()
    enc.handleOutput(status: status, flags: flags, sampleBuffer: sampleBuffer)
}

/// 屏幕帧编码器：直接吃 ReplayKit 给的 CVPixelBuffer，不再走 UIImage 中转。
/// 关键点与 CarCast 一致：无 B 帧、每关键帧内联 SPS/PPS、可主动请求 IDR。
final class ScreenEncoder {
    private var session: VTCompressionSession?
    private let width: Int
    private let height: Int
    private let fps: Int
    var onNALU: ((Data, Bool) -> Void)?

    private var sps: Data?
    private var pps: Data?
    private let lock = NSLock()
    private var needsKeyframe = true
    private var lastPTS: CMTime = .invalid

    /// 输出帧率上限，屏幕捕获是变帧率的，靠这个压平
    var targetInterval: Double { 1.0 / Double(fps) }

    init(width: Int, height: Int, fps: Int = 30) {
        self.width = width
        self.height = height
        self.fps = fps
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
            print("[ScreenEncoder] create failed: \(status)")
            return
        }
        self.session = session
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: 5_000_000))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate,
                             value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering,
                             value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
                             value: NSNumber(value: 1.0))
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    func requestKeyframe() {
        lock.lock(); needsKeyframe = true; lock.unlock()
    }

    /// 直接喂像素缓冲；时间戳由调用方给，重复帧会被这里按帧率节流掉
    @discardableResult
    func encode(_ pb: CVPixelBuffer, pts: CMTime) -> Bool {
        guard let session = session else { return false }
        if lastPTS.isValid {
            let delta = CMTimeGetSeconds(CMTimeSubtract(pts, lastPTS))
            if delta < targetInterval * 0.7 { return false }
        }
        lastPTS = pts

        lock.lock()
        let force = needsKeyframe
        if force { needsKeyframe = false }
        lock.unlock()

        let props: CFDictionary? = force
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil
        let st = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pb,
            presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: Int32(fps)),
            frameProperties: props, sourceFrameRefcon: nil, infoFlagsOut: nil
        )
        return st == noErr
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
        guard let data = Self.annexB(from: sb) else { return }
        let isKey = Self.containsIDR(data)
        if isKey {
            Self.cacheParameterSets(from: sb, sps: &sps, pps: &pps)
        }
        onNALU?(data, isKey)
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
