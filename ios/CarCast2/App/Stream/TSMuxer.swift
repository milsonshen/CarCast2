import Foundation

/// Annex-B H.264 → MPEG-TS 封装器（单路视频）。
///
/// 结构：PAT(0x0000) / PMT(0x1000) / Video(0x1001, H.264)
///
/// 三个必须踩准的点，任何一条错车机都只会报“播放失败”：
///  1. **PSI 节必须以 pointer_field 开头**。PAT/PMT 的 TS 负载第一个字节是 pointer_field=0x00，
///     不是 table_id。少这一个字节，车机把 0xB0（section_length 高位）当 table_id，
///     解析失败 → 拿不到节目表 → 根本找不到视频流。
///  2. **SPS/PPS 必须内联在码流里**（由 ScreenEncoder 在每个 IDR 前插入），
///     裸 TS 没有 moov，参数集只能从码流来。
///  3. **PTS 走真实时钟**，不能按帧序号 × 1/fps 推算，屏幕捕获是变帧率的。
///
/// 另外刻意不发音频：手工拼的静音 AAC 帧一旦不被解码器接受，整条流会被判无效，
/// 而屏幕投影本身也不需要音轨。
final class TSMuxer {
    private let patPID: UInt16 = 0x0000
    private let pmtPID: UInt16 = 0x1000
    private let videoPID: UInt16 = 0x1001
    private let ptsHz: Int64 = 90_000
    private let fps: Int

    /// 是否携带静音音轨。默认关闭：见类注释第 3 条。
    private let includeAudio = false
    private let audioPID: UInt16 = 0x1002
    private let audioRate: Int64 = 48_000
    private let samplesPerFrame: Int64 = 1024
    private var audioSamples: Int64 = 0

    private var cc: [UInt16: UInt8] = [:]
    private var videoIndex: Int64 = 0
    private let pat: [UInt8]
    private let pmt: [UInt8]
    private var needTables = true
    /// 时间轴起点（秒）
    private var clockStart: Double = -1
    /// 上一帧 PTS（90kHz），保证严格单调
    private var lastVideoPts: Int64 = -1

    private static let silentAACPayload: [UInt8] = [0x21, 0x10, 0x04, 0x60, 0x8C, 0x1C]
    private static let silentADTSHeader: [UInt8] = [0xFF, 0xF1, 0x4C, 0x80, 0x01, 0xBF, 0xFC]

    init(fps: Int = 30) {
        self.fps = max(1, fps)
        cc[patPID] = 0
        cc[pmtPID] = 0
        cc[videoPID] = 0
        cc[audioPID] = 0
        pat = TSMuxer.makePAT(programMapPID: pmtPID)
        pmt = TSMuxer.makePMT(videoPID: videoPID,
                              audioPID: includeAudio ? audioPID : nil)
    }

    // MARK: - 表

    private static func crc32(_ data: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in data {
            crc ^= UInt32(b) << 24
            for _ in 0..<8 {
                crc = (crc & 0x8000_0000) != 0 ? ((crc << 1) ^ 0x04C1_1DB7) : (crc << 1)
            }
        }
        return crc
    }

    private static func appendCRC(_ sec: inout [UInt8]) {
        let c = crc32(sec)
        sec += [UInt8((c >> 24) & 0xFF), UInt8((c >> 16) & 0xFF),
                UInt8((c >> 8) & 0xFF), UInt8(c & 0xFF)]
    }

    private static func makePAT(programMapPID: UInt16) -> [UInt8] {
        var payload: [UInt8] = [0x00, 0x01, 0xC1, 0x00, 0x00]
        payload += [0x00, 0x01,
                    UInt8(0xE0 | UInt8((programMapPID >> 8) & 0x1F)),
                    UInt8(programMapPID & 0xFF)]
        let secLen = payload.count + 4
        var sec: [UInt8] = [0x00, UInt8(0xB0 | UInt8((secLen >> 8) & 0x0F)), UInt8(secLen & 0xFF)]
        sec += payload
        appendCRC(&sec)
        return sec
    }

    private static func makePMT(videoPID: UInt16, audioPID: UInt16?) -> [UInt8] {
        var payload: [UInt8] = [0x00, 0x01, 0xC1, 0x00, 0x00]
        // PCR_PID = 视频 PID
        payload += [UInt8(0xE0 | UInt8((videoPID >> 8) & 0x1F)), UInt8(videoPID & 0xFF)]
        payload += [0xF0, 0x00]                              // program_info_length = 0
        payload += [0x1B,                                     // stream_type: H.264
                    UInt8(0xE0 | UInt8((videoPID >> 8) & 0x1F)),
                    UInt8(videoPID & 0xFF),
                    0xF0, 0x00]
        if let a = audioPID {
            payload += [0x0F,                                 // stream_type: AAC ADTS
                        UInt8(0xE0 | UInt8((a >> 8) & 0x1F)),
                        UInt8(a & 0xFF),
                        0xF0, 0x00]
        }
        let secLen = payload.count + 4
        var sec: [UInt8] = [0x02, UInt8(0xB0 | UInt8((secLen >> 8) & 0x0F)), UInt8(secLen & 0xFF)]
        sec += payload
        appendCRC(&sec)
        return sec
    }

    // MARK: - 字段编码

    private static func pcrBytes(_ pcr: Int64) -> [UInt8] {
        let v = max(0, pcr)
        let base: Int64 = v / 300
        let ext: Int64 = v % 300

        let b5: UInt8 = UInt8((base >> 25) & 0xFF)
        let b4: UInt8 = UInt8((base >> 17) & 0xFF)
        let b3: UInt8 = UInt8((base >> 9) & 0xFF)
        let b2: UInt8 = UInt8((base >> 1) & 0xFF)

        let lowBit: UInt8 = UInt8((base & 0x01) << 7)
        let reserved: UInt8 = 0x7E
        let extHigh: UInt8 = UInt8((ext >> 8) & 0x01)
        let b1: UInt8 = lowBit | reserved | extHigh
        let b0: UInt8 = UInt8(ext & 0xFF)

        return [b5, b4, b3, b2, b1, b0]
    }

    /// prefix 用 0x02（仅 PTS）或 0x03（PTS+DTS）
    private static func encodePTS(_ pts: Int64, prefix: UInt8) -> [UInt8] {
        let p: Int64 = pts & 0x1_FFFF_FFFF

        let top: UInt8 = UInt8((prefix << 4) | (UInt8((p >> 30) & 0x07) << 1) | 0x01)
        let b3: UInt8 = UInt8((p >> 22) & 0xFF)
        let b2: UInt8 = UInt8((((p >> 15) & 0x7F) << 1) | 0x01)
        let b1: UInt8 = UInt8((p >> 7) & 0xFF)
        let b0: UInt8 = UInt8(((p & 0x7F) << 1) | 0x01)

        return [top, b3, b2, b1, b0]
    }

    // MARK: - 单包写入

    private func writePacket(pid: UInt16,
                             pusi: Bool,
                             payload: ArraySlice<UInt8>,
                             pcr: Int64?,
                             randomAccess: Bool) -> ([UInt8], Int) {
        var afFlags: UInt8 = 0
        var afFields: [UInt8] = []
        if let pcr = pcr {
            afFlags |= 0x10
            afFields += TSMuxer.pcrBytes(pcr)
        }
        if randomAccess { afFlags |= 0x40 }

        let fixedAfLen: Int = afFlags == 0 ? 0 : (1 + afFields.count)
        var maxPayload = 184
        if fixedAfLen > 0 { maxPayload = 183 - fixedAfLen }

        var take = min(payload.count, maxPayload)
        var afLen = fixedAfLen

        if take < 184 {
            afLen = 183 - take
            if afLen == 0 {
                take = 182
                afLen = 1
            }
        }

        var afBody: [UInt8] = []
        if afLen > 0 {
            afBody.append(afFlags)
            if afLen > 1 {
                afBody += afFields
                let fill = afLen - 1 - afFields.count
                if fill > 0 { afBody += [UInt8](repeating: 0xFF, count: fill) }
                if afBody.count > afLen { afBody = Array(afBody.prefix(afLen)) }
            }
        }

        var pkt: [UInt8] = [0x47]
        pkt.append((pusi ? 0x40 : 0x00) | UInt8((pid >> 8) & 0x1F))
        pkt.append(UInt8(pid & 0xFF))

        let c = cc[pid] ?? 0
        cc[pid] = (c + 1) & 0x0F

        if afLen > 0 {
            pkt.append(0x30 | (c & 0x0F))
            pkt.append(UInt8(afLen))
            pkt += afBody
        } else {
            pkt.append(0x10 | (c & 0x0F))
        }
        pkt += payload.prefix(take)

        while pkt.count < 188 { pkt.append(0xFF) }
        if pkt.count > 188 { pkt = Array(pkt.prefix(188)) }
        return (pkt, max(1, take))
    }

    private func emit(payload: [UInt8], pid: UInt16, pcr: Int64?, randomAccess: Bool) -> [UInt8] {
        var out: [UInt8] = []
        var slice = payload[...]
        var first = true
        while !slice.isEmpty {
            let (pkt, used) = writePacket(pid: pid, pusi: first, payload: slice,
                                          pcr: first ? pcr : nil,
                                          randomAccess: first ? randomAccess : false)
            out += pkt
            slice = slice.dropFirst(used)
            first = false
        }
        return out
    }

    /// PSI 节：必须前置 pointer_field=0x00
    private func emitPSI(_ section: [UInt8], pid: UInt16) -> [UInt8] {
        emit(payload: [0x00] + section, pid: pid, pcr: nil, randomAccess: false)
    }

    // MARK: - 对外接口

    /// 输入一个 Annex-B 访问单元，输出一段 TS
    ///
    /// - Parameter hostSeconds: 该帧在广播内的实际时间（秒）。屏幕捕获是变帧率的，
    ///   按帧数 × (1/fps) 推 PTS 会让时间轴和真实时长脱节，车机解得慢时越拖越远，
    ///   最终表现为缓冲异常、音画错位，直至解码器放弃。
    func feed(_ au: Data, keyframe: Bool, hostSeconds: Double = -1) -> Data {
        guard !au.isEmpty else { return Data() }

        var out: [UInt8] = []

        if needTables || keyframe {
            out += emitPSI(pat, pid: patPID)
            out += emitPSI(pmt, pid: pmtPID)
            needTables = false
        }

        // ---- 视频时间戳 ----
        var videoPts: Int64
        if hostSeconds >= 0 {
            if clockStart < 0 { clockStart = hostSeconds }
            videoPts = Int64((hostSeconds - clockStart) * Double(ptsHz))
        } else {
            videoPts = videoIndex * ptsHz / Int64(fps)
        }
        videoIndex += 1

        // 严格单调：屏幕静止时 ReplayKit 会重复送同一时间戳，钳一下避免违反 PTS 单调
        if lastVideoPts >= 0 && videoPts <= lastVideoPts {
            videoPts = lastVideoPts + 1
        }
        lastVideoPts = videoPts

        if includeAudio {
            while audioSamples * ptsHz / audioRate <= videoPts {
                let apts = audioSamples * ptsHz / audioRate
                var adts = TSMuxer.silentADTSHeader
                adts += TSMuxer.silentAACPayload
                var pes: [UInt8] = [0x00, 0x00, 0x01, 0xC0,
                                    UInt8(((adts.count + 8) >> 8) & 0xFF),
                                    UInt8((adts.count + 8) & 0xFF),
                                    0x80, 0x80, 0x05]
                pes += TSMuxer.encodePTS(apts, prefix: 0x02)
                pes += adts
                out += emit(payload: pes, pid: audioPID, pcr: nil, randomAccess: false)
                audioSamples += samplesPerFrame
            }
        }

        // ---- 视频 ----
        var pes: [UInt8] = [0x00, 0x00, 0x01, 0xE0, 0x00, 0x00, 0x80, 0x80, 0x05]
        pes += TSMuxer.encodePTS(videoPts, prefix: 0x02)
        pes += [UInt8](au)

        out += emit(payload: pes, pid: videoPID, pcr: videoPts * 300, randomAccess: keyframe)
        return Data(out)
    }

    func invalidateTables() { needTables = true }
}
