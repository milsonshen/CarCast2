import Foundation
import AVFoundation
import UIKit
import CoreVideo

/// 生成一段 6 秒的测试片（H.264 in MP4）。
///
/// 用途：把“DLNA 推流”与“直播流格式”两个变量拆开。
/// 车机若能播这个文件，说明发现 / SOAP / HTTP 全链路正常，问题只在直播 TS；
/// 若连这个都播不了，说明车机根本不接受第三方推送，得换打法。
enum SampleMovie {
    static let width = 1280
    static let height = 720
    static let fps: Int32 = 30
    static let seconds = 6

    static func build() throws -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = dir.appendingPathComponent("carcast-sample.mp4")
        try? FileManager.default.removeItem(at: url)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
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

        guard writer.canAdd(input) else {
            throw NSError(domain: "SampleMovie", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "无法添加视频轨道"])
        }
        writer.add(input)

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "SampleMovie", code: 2)
        }
        writer.startSession(atSourceTime: .zero)

        let total = Int(fps) * seconds
        var pool: CVPixelBufferPool?

        for i in 0..<total {
            var guardCount = 0
            while !input.isReadyForMoreMediaData && guardCount < 200 {
                Thread.sleep(forTimeInterval: 0.005)
                guardCount += 1
            }
            if pool == nil { pool = adaptor.pixelBufferPool }
            guard let p = pool else { break }

            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, p, &pb)
            guard let buffer = pb else { break }

            draw(into: buffer, frame: i, total: total)
            let pts = CMTime(value: CMTimeValue(i), timescale: fps)
            if !adaptor.append(buffer, withPresentationTime: pts) { break }
        }

        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        _ = sem.wait(timeout: .now() + 30)

        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "SampleMovie", code: 3,
                                          userInfo: [NSLocalizedDescriptionKey:
                                                     "写入失败 status=\(writer.status.rawValue)"])
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        print("[SampleMovie] built \(size ?? 0) bytes")
        return url
    }

    private static func draw(into buffer: CVPixelBuffer, frame: Int, total: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }

        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        let bpr = CVPixelBufferGetBytesPerRow(buffer)

        guard let ctx = CGContext(
            data: base, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: bpr,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue) else { return }

        // 彩条
        let colors: [(CGFloat, CGFloat, CGFloat)] = [
            (0.85, 0.15, 0.15), (0.90, 0.75, 0.10), (0.15, 0.70, 0.30),
            (0.10, 0.60, 0.85), (0.35, 0.30, 0.80), (0.85, 0.85, 0.85),
            (0.12, 0.12, 0.14)
        ]
        let bw = CGFloat(w) / CGFloat(colors.count)
        for (i, c) in colors.enumerated() {
            ctx.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
            ctx.fill(CGRect(x: CGFloat(i) * bw, y: 0, width: bw + 1, height: CGFloat(h)))
        }

        // 横向移动的方块：肉眼可判断画面是否真的在动
        let t = Double(frame) / Double(max(total - 1, 1))
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: CGFloat(t) * (CGFloat(w) - 180),
                        y: CGFloat(h) * 0.44, width: 180, height: 140))

        // 文字（需要翻转坐标系，否则上下颠倒）
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)
        let text = String(format: "CarCast 测试片   %02d / %02d", frame + 1, total)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 56, weight: .bold),
            .foregroundColor: UIColor.black
        ]
        (text as NSString).draw(at: CGPoint(x: 56, y: 48), withAttributes: attrs)
        UIGraphicsPopContext()
        ctx.restoreGState()
    }
}
