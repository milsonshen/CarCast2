import AVFoundation
import UIKit

/// 把一段已经写好的 mp4 拆开看，只回答一个问题：
/// **这段文件里到底装着什么画面？**
///
/// 之前所有排查都在外面绕——传输通不通、标题对不对、车机报什么错。
/// 但真正要确认的是「我们推过去的字节，解码出来是不是手机屏幕」。这个工具
/// 就在手机本地把同一份字节解出来，直接给人看。
///
/// 判读方式：
///   · 缩略图是你的屏幕，亮度正常 → 文件没问题，问题在车机侧解码或显示比例
///   · 缩略图全黑、亮度 ≈ 0.00   → 编码器根本没拿到画面，采集那条路断了
///   · 解不出任何一帧           → 文件本身坏了，连 AVFoundation 都读不动
///
/// 只在片头解一帧是不够的：编码器刚起步那几帧可能还是空画布。所以按 10% /
/// 50% / 90% 各解一帧，三处都黑才算真黑。
enum SegmentInspector {

    struct Probe {
        /// 中间那一帧，用作缩略图
        var image: UIImage
        /// 视频自身分辨率（不是缩略图尺寸）——能直接看出画布是不是竖屏
        var pixelWidth: Int
        var pixelHeight: Int
        /// (秒, 平均亮度 0…1)，按时间顺序
        var points: [(at: Double, luma: Double)]
        /// 时长（秒）
        var seconds: Double

        var midLuma: Double {
            points.first(where: { $0.at >= seconds / 2 })?.luma
                ?? points.last?.luma ?? -1
        }

        var readings: String {
            points.map { String(format: "%.2f", $0.luma) }.joined(separator: "/")
        }
    }

    /// 解 10% / 50% / 90% 三处，返回中间帧与三处亮度。
    static func probe(_ data: Data) -> Probe? {
        guard !data.isEmpty else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("carcast-inspect-\(UUID().uuidString).mp4")
        guard (try? data.write(to: url)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: url) }

        let asset = AVURLAsset(url: url,
                               options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let keys = ["tracks", "duration"]
        let ready = DispatchSemaphore(value: 0)
        asset.loadValuesAsynchronously(forKeys: keys) { ready.signal() }
        guard ready.wait(timeout: .now() + 6) == .success else { return nil }
        for key in keys where asset.statusOfValue(forKey: key, error: nil) != .loaded {
            return nil
        }

        let seconds = CMTimeGetSeconds(asset.duration)
        guard seconds.isFinite, seconds > 0 else { return nil }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(value: 2, timescale: 30)
        // 缩略图用不上原尺寸，缩到 480 长边既快又够看
        generator.maximumSize = CGSize(width: 480, height: 480)

        var points: [(at: Double, luma: Double)] = []
        var middle: (image: UIImage, w: Int, h: Int)?
        for fraction in [0.1, 0.5, 0.9] {
            let at = min(max(0, seconds * fraction), max(0, seconds - 0.05))
            let stamp = CMTime(seconds: at, preferredTimescale: 600)
            guard let cg = try? generator.copyCGImage(at: stamp, actualTime: nil) else {
                continue
            }
            points.append((at: at, luma: luma(cg)))
            if fraction == 0.5 || middle == nil {
                let full = fullSize(of: asset)
                middle = (UIImage(cgImage: cg),
                          full?.width ?? cg.width,
                          full?.height ?? cg.height)
            }
        }
        guard let picked = middle else { return nil }
        return Probe(image: picked.image,
                     pixelWidth: picked.w,
                     pixelHeight: picked.h,
                     points: points,
                     seconds: seconds)
    }

    /// 轨道真实分辨率。generator 输出被 `maximumSize` 缩过，不能拿它的宽高冒充。
    private static func fullSize(of asset: AVAsset) -> (width: Int, height: Int)? {
        guard let track = asset.tracks(withMediaType: .video).first else { return nil }
        let size = track.naturalSize.applying(track.preferredTransform)
        let w = Int(abs(size.width).rounded())
        let h = Int(abs(size.height).rounded())
        guard w > 0, h > 0 else { return nil }
        return (w, h)
    }

    /// 用 16×16 灰度重绘一次求平均。比遍历原图快得多，也够判断黑屏。
    private static func luma(_ cg: CGImage) -> Double {
        let side = 16
        var bytes = [UInt8](repeating: 0, count: side * side)
        guard let space = CGColorSpaceCreateDeviceGray() as CGColorSpace? else { return -1 }
        let ok: Bool = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base,
                                      width: side, height: side,
                                      bitsPerComponent: 8,
                                      bytesPerRow: side,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard ok else { return -1 }
        let sum = bytes.reduce(0) { $0 + Int($1) }
        return Double(sum) / Double(side * side) / 255.0
    }
}
