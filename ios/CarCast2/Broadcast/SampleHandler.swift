import ReplayKit
import VideoToolbox
import CoreMedia
import CoreVideo

/// ReplayKit 广播上传扩展：捕获整块 iPhone 屏幕 → H.264 → 推给主 App。
///
/// 这个进程只有 ~50MB 内存预算，所以只做最轻的一件事：
/// 编码 + 往 loopback 写 socket。TS 封装、HTTP、SSDP/SOAP 全在主 App 里。
final class SampleHandler: RPBroadcastSampleHandler {

    private var encoder: ScreenEncoder?
    private let link = FrameLinkClient()
    private var started = false

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        started = true
        link.connect()
    }

    override func broadcastPaused() {
        // 暂停时不主动断链，恢复后继续
    }

    override func broadcastResumed() {
        encoder?.requestKeyframe()
    }

    override func broadcastFinished() {
        started = false
        encoder?.stop()
        encoder = nil
        link.disconnect()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        guard started, sampleBufferType == .video else { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w > 0, h > 0 else { return }

        if encoder == nil {
            let e = ScreenEncoder(width: w, height: h, fps: 30)
            e.onNALU = { [weak self] annexB, isKey in
                self?.link.send(annexB, keyframe: isKey)
            }
            encoder = e
        }

        // ReplayKit 给的时间戳是宿主时钟，直接沿用保证音画/PTS 单调
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        encoder?.encode(pb, pts: pts)
    }
}
