import ReplayKit
import VideoToolbox
import CoreMedia
import CoreVideo

/// ReplayKit 广播上传扩展：捕获整块 iPhone 屏幕 → H.264 → 推给主 App。
///
/// 这个进程只有 ~50MB 内存预算，所以只做最轻的一件事：
/// 编码 + 往 loopback 写 socket。TS 封装、HTTP、SSDP/SOAP 全在主 App 里。
///
/// 静态画面保活：ReplayKit 在屏幕完全不动时会停止送帧（可能几秒一帧甚至更久），
/// 编码器没输入就没有输出，车机那边表现为“拉到了流但一直不动 → 判定播放失败”。
/// 所以这里缓存最后一帧，闲置超过 250ms 就用它重编码一次，保证至少 4fps 的输出，
/// 并且每秒强制一个关键帧，新接入的车机随时能起播。
final class SampleHandler: RPBroadcastSampleHandler {

    private var encoder: ScreenEncoder?
    private let link = FrameLinkClient()
    private var started = false

    /// 广播开始时刻（宿主时钟秒），用来给每帧打真实时间戳
    private var startHost: Double = -1
    /// 最近一次真正送去编码的时刻
    private var lastEncodeAt: Double = -1
    /// 缓存的最后一帧，用于静态画面保活
    private var lastBuffer: CVPixelBuffer?
    private var keepAlive: DispatchSourceTimer?
    /// 距离上次强制关键帧过去的帧数
    private var framesSinceKey = 0

    private static let idleThreshold: Double = 0.25
    private static let keepAliveInterval: Double = 0.2

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        started = true
        startHost = -1
        lastEncodeAt = -1
        link.connect()
        startKeepAlive()
    }

    override func broadcastPaused() {
        // 暂停时不主动断链，恢复后继续
    }

    override func broadcastResumed() {
        encoder?.requestKeyframe()
    }

    override func broadcastFinished() {
        started = false
        stopKeepAlive()
        encoder?.stop()
        encoder = nil
        lastBuffer = nil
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
            let e = ScreenEncoder(sourceWidth: w, sourceHeight: h, fps: 30)
            e.onNALU = { [weak self] annexB, isKey in
                guard let self = self else { return }
                self.link.send(annexB, keyframe: isKey, seconds: self.elapsed())
            }
            encoder = e
        }

        lastBuffer = pb
        lastEncodeAt = now()
        framesSinceKey += 1

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        encoder?.encode(pb, pts: pts)
    }

    // MARK: - 静态画面保活

    private func startKeepAlive() {
        stopKeepAlive()
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        t.schedule(deadline: .now() + Self.keepAliveInterval,
                   repeating: Self.keepAliveInterval)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        keepAlive = t
    }

    private func stopKeepAlive() {
        keepAlive?.cancel()
        keepAlive = nil
    }

    private func tick() {
        guard started, let enc = encoder, let pb = lastBuffer else { return }
        let t = now()
        guard t - lastEncodeAt > Self.idleThreshold else { return }

        // 屏幕静止：拿最后一帧重编码。每秒插一个关键帧，保证任意时刻接入都能起播。
        framesSinceKey += 1
        if framesSinceKey >= 4 {
            enc.requestKeyframe()
            framesSinceKey = 0
        }
        lastEncodeAt = t

        let pts = CMTime(seconds: elapsed(), preferredTimescale: 600)
        enc.encode(pb, pts: pts, allowThrottle: false)
    }

    private func now() -> Double {
        CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
    }

    /// 广播开始后的真实秒数。用宿主时钟而不是帧序号：
    /// 屏幕捕获是变帧率的（静止时可能只有 1fps），按帧序号推时间会让时间轴严重偏离真实时长。
    private func elapsed() -> Double {
        let s = now()
        if startHost < 0 { startHost = s; return 0 }
        return s - startHost
    }
}
