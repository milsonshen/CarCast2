import Foundation
import AVFoundation
import UIKit
import CoreVideo

/// 管线自检片：用**直播那条一模一样的封装路径**造一段 MP4。
///
/// 它存在的唯一目的，是把「车机能播测试片、播不了投屏」这个现象拆成两种互斥的解释：
///
///   /sample.mp4      走 AVAssetWriterInputPixelBufferAdaptor —— 内存和时序都是 Apple 管的
///   /pipetest.mp4    走 ScreenEncoder → MP4SegmentWriter 的 passthrough ——
///                    CMSampleBuffer 是我们自己用 CMBlockBufferCreateWithMemoryBlock 造的
///
/// 两个文件都是 1280×720 / H.264 / Main / 30fps / moov 在前，唯一差别就是上面那条路径。
/// 所以：
///   车机能播自检片 → 封装链没问题，故障在**投送时序**（推下一段时打断了上一段）
///   车机不能播自检片 → 封装链产出的文件它就不认，得改封装，别再动时序
///
/// 这段视频内容是静态彩条 + 走方块 + 帧号，和测试片同款，方便肉眼确认它真的在动。
enum PipeTestMovie {
    static let seconds = 4
    static let fps = 30
    static let width = ScreenEncoder.canvasWidth
    static let height = ScreenEncoder.canvasHeight

    static func build() throws -> Data {
        let enc = ScreenEncoder(sourceWidth: width, sourceHeight: height, fps: fps)
        let writer = MP4SegmentWriter(width: width, height: height, fps: fps)

        // 时间戳必须自己按帧号给：这条路是离线造片，没有 ReplayKit 的宿主时钟，
        // 用墙钟会让 4 秒的片写成 4.0001 或 3.998，播放器算时间轴时又要多一层容错。
        var frameNo = 0
        enc.onNALU = { annexB, key in
            let t = Double(frameNo) / Double(fps)
            frameNo += 1
            _ = writer.append(annexB, keyframe: key, seconds: t)
        }
        enc.requestKeyframe()

        let pool = makePool()
        let total = seconds * fps
        for i in 0..<total {
            guard let pb = makeBuffer(pool) else { continue }
            draw(into: pb, frame: i, total: total)
            let pts = CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps))
            _ = enc.encode(pb, pts: pts)
            // 编码是异步的。VT 内部队列有限，一口气灌 120 帧会反压丢帧，
            // 丢的还可能是关键帧——每 30 帧让一次，稳定出满 4 秒。
            if i % 30 == 29 { Thread.sleep(forTimeInterval: 0.03) }
        }
        enc.stop()

        let sem = DispatchSemaphore(value: 0)
        var out: Data?
        writer.finish { data in
            out = data
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 20)

        guard let data = out, data.count > 1024 else {
            throw NSError(domain: "PipeTest", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "封装没产出数据（喂了 \(frameNo) 帧）"
            ])
        }
        print("[PipeTest] built \(data.count)B / fed \(frameNo) frames")
        return data
    }

    // MARK: - 画布

    private static func makePool() -> CVPixelBufferPool? {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        var p: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p) == kCVReturnSuccess else {
            return nil
        }
        return p
    }

    private static func makeBuffer(_ pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        guard let pool = pool else { return nil }
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess else {
            return nil
        }
        return pb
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

        let t = Double(frame) / Double(max(total - 1, 1))
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: CGFloat(t) * (CGFloat(w) - 200),
                        y: CGFloat(h) * 0.42, width: 200, height: 150))

        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)
        let text = String(format: "管线自检 passthrough  %02d / %02d", frame + 1, total)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 44, weight: .bold),
            .foregroundColor: UIColor.black
        ]
        (text as NSString).draw(at: CGPoint(x: 44, y: 40), withAttributes: attrs)
        UIGraphicsPopContext()
        ctx.restoreGState()
    }
}
