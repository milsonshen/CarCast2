import AVFoundation
import UIKit

/// 把一段已经写好的 mp4 拆开看，只回答一个问题：
/// **这段文件里到底装着什么画面？**
///
/// 之前所有排查都在外面绕——传输通不通、标题对不对、车机报什么错。
/// 但真正要确认的是「我们推过去的字节，解码出来是不是手机屏幕」。这个工具
/// 就在手机本地把同一份字节解一帧出来，直接给人看。
///
/// 判读方式：
///   · 缩略图是你的屏幕，亮度正常 → 文件没问题，问题在车机侧解码
///   · 缩略图全黑、亮度 ≈ 0.00   → 编码器根本没拿到画面，采集那条路断了
///   · 解不出首帧               → 文件本身坏了，连 AVFoundation 都读不动
enum SegmentInspector {

    struct Reading {
        var image: UIImage
        /// 0…1，16×16 灰度采样的平均值。≈0 就是纯黑。
        var luma: Double
        var pixelWidth: Int
        var pixelHeight: Int
        var atSeconds: Double
    }

    /// 解出 `seconds` 附近的帧。文件写临时目录，读完即删。
    static func frame(_ data: Data, at seconds: Double = 0) -> Reading? {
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

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
        // 缩略图用不上原尺寸，缩到 480 长边既快又够看
        generator.maximumSize = CGSize(width: 480, height: 480)

        let stamp = CMTime(seconds: seconds, preferredTimescale: 600)
        guard let cg = try? generator.copyCGImage(at: stamp, actualTime: nil) else {
            return nil
        }
        return Reading(image: UIImage(cgImage: cg),
                       luma: luma(cg),
                       pixelWidth: cg.width,
                       pixelHeight: cg.height,
                       atSeconds: seconds)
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
