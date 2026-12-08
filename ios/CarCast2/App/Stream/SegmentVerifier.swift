import Foundation
import AVFoundation
import CoreMedia

/// 段自检：把要推给车机的 MP4 在本机**真的解一遍**再决定发不发。
///
/// 为什么需要它：车机对坏文件的反馈只有一句「视频文件播放出错」，
/// 没有行列号、没有盒子名、没有错误码。继续靠猜只会浪费一次次上车的时间。
///
/// 这里走的是和车机同构的流程：打开文件 → 读视频轨 → 拿时长/尺寸/编码 →
/// 用 AVAssetReader **强制解码**出几帧真实像素。区别只在于解码器是 iPhone 的
/// 而不是车机的：如果连 iPhone 都解不出像素，文件本身就坏了（封装问题）；
/// 如果 iPhone 解得干净而车机报错，那就是解码器能力差异或投送时序问题。
/// 两种情况的责任方分得干干净净。
///
/// 实现是**同步**的，调用方必须在后台队列上跑（真解码要几十到几百毫秒）。
/// 不用 async/await 是因为调用点持有 NSLock、又在 VT 回调链上：
/// 一旦在锁里挂起等 await，就是给自己埋死锁。
enum SegmentVerifier {

    struct Report {
        let ok: Bool
        let width: Int
        let height: Int
        let seconds: Double
        let message: String?
    }

    static func inspect(_ data: Data) -> Report {
        func fail(_ msg: String) -> Report {
            Report(ok: false, width: 0, height: 0, seconds: 0, message: msg)
        }
        guard data.count > 1024 else { return fail("文件太小 \(data.count)B") }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("verify-\(UUID().uuidString).mp4")
        do {
            try data.write(to: url)
        } catch {
            return fail("写临时文件失败 \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: url) }

        let asset = AVURLAsset(url: url)
        let tracks = asset.tracks(withMediaType: .video)
        guard let track = tracks.first else { return fail("没有视频轨") }

        let secs = CMTimeGetSeconds(asset.duration)
        guard secs.isFinite, secs > 0.05 else {
            return fail(String(format: "时长异常 %.3fs", secs))
        }

        let fmts = (track.formatDescriptions as? [CMFormatDescription]) ?? []
        guard let fmt = fmts.first else { return fail("没有 format description") }
        let codec = CMFormatDescriptionGetMediaSubType(fmt)
        guard codec == kCMVideoCodecType_H264 else {
            return fail("编码不是 H.264（\(fourCC(codec))）")
        }

        let dims = CMVideoFormatDescriptionGetDimensions(fmt)
        guard dims.width >= 16, dims.height >= 16 else {
            return fail("尺寸异常 \(dims.width)x\(dims.height)")
        }

        // 关键一步：outputSettings 里给像素格式 = 要求 reader 真的解码。
        // 传 nil 只会把压缩样本原样吐出来，测不出解码器能不能吃。
        guard let reader = try? AVAssetReader(asset: asset) else {
            return fail("AVAssetReader 创建失败")
        }
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String:
                                kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return fail("AVAssetReader 不接受这条轨") }
        reader.add(output)
        guard reader.startReading() else {
            return fail("reader 启动失败 \(reader.error?.localizedDescription ?? "")")
        }

        var decoded = 0
        var sawPixel = false
        while decoded < 3, let sb = output.copyNextSampleBuffer() {
            decoded += 1
            if CMSampleBufferGetImageBuffer(sb) != nil { sawPixel = true }
        }
        let status = reader.status
        let err = reader.error?.localizedDescription
        reader.cancelReading()

        guard decoded > 0, sawPixel else {
            return fail("解不出像素（reader=\(status.rawValue) \(err ?? "")）")
        }

        let w = Int(dims.width), h = Int(dims.height)
        print("[SegmentVerifier] ok \(w)x\(h) \(String(format: "%.2f", secs))s \(data.count)B")
        return Report(ok: true, width: w, height: h, seconds: secs, message: nil)
    }

    /// 便捷版：通过返回 nil，不通过返回原因
    static func problemSync(_ data: Data) -> String? {
        let r = inspect(data)
        return r.ok ? nil : (r.message ?? "未知原因")
    }

    private static func fourCC(_ v: FourCharCode) -> String {
        let bytes: [UInt8] = [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF),
                              UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        return String(bytes: bytes, encoding: .ascii) ?? "\(v)"
    }
}
