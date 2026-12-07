import Foundation

/// Annex-B H.264 + 静音 AAC → MPEG-TS 封装器。
///
/// 结构：PAT(0x0000) / PMT(0x1000) / Video(0x1001, H.264) / Audio(0x1002, AAC-ADTS)
/// 关键点：
///  - 视频 PES_packet_length 写 0，避免大帧 16 位溢出被车机丢弃
///  - 分片容量按 adaptation field 实际占用重算，绝不越界或补错字节
///  - 首个访问单元与每个关键帧都重发 PAT/PMT，车机中途接入也能起播
///  - 每个访问单元带 PCR，且补一路 48kHz 静音 AAC —— 很多车机 Sink 没有音轨就不播
final class TSMuxer {
    private let patPID: UInt16 = 0x0000
    private let pmtPID: UInt16 = 0x1000
    private let videoPID: UInt16 = 0x1001
    private let audioPID: UInt16 = 0x1002
    private let ptsHz: Int64 = 90_000
    private let audioRate: Int64 = 48_000
    private let samplesPerFrame: Int64 = 1024
    private let fps: Int

    private var cc: [UInt16: UInt8] = [:]
    private var videoIndex: Int64 = 0
    private var audioSamples: Int64 = 0
    private let pat: [UInt8]
    private let pmt: [UInt8]
    private var needTables = true

    /// AAC-LC 48kHz 立体声的一帧静音原始数据（6 字节）
    private static let silentAACPayload: [UInt8] = [0x21, 0x10, 0x04, 0x60, 0x8C, 0x1C]
    /// 对应 ADTS 头：AAC-LC / 48kHz / 双声道 / frame_length = 7 + 6 = 13
    private static let silentADTSHeader: [UInt8] = [0xFF, 0xF1, 0x4C, 0x80, 0x01, 0xBF, 0xFC]

    init(fps: Int = 30) {
        self.fps = max(1, fps)
        cc[patPID] = 0
        cc[pmtPID] = 0
        cc[videoPID] = 0
        cc[audioPID] = 0
        pat = TSMuxer.makePAT(programMapPID: pmtPID)
        pmt = TSMuxer.makePMT(videoPID: videoPID, audioPID: audioPID)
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

    private static func makePMT(videoPID: UInt16, audioPID: UInt16) -> [UInt8] {
        var payload: [UInt8] = [0x00, 0x01, 0xC1, 0x00, 0x00]
        // PCR_PID = 视频 PID
        payload += [UInt8(0xE0 | UInt8((videoPID >> 8) & 0x1F)), UInt8(videoPID & 0xFF)]
        payload += [0xF0, 0x00]                              // program_info_length = 0
        payload += [0x1B,                                     // H.264
                    UInt8(0xE0 | UInt8((videoPID >> 8) & 0x1F)),
                    UInt8(videoPID & 0xFF),
                    0xF0, 0x00]
        payload += [0x0F,                                     // AAC ADTS
                    UInt8(0xE0 | UInt8((audioPID >> 8) & 0x1F)),
                    UInt8(audioPID & 0xFF),
                    0xF0, 0x00]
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

    // MARK: - 对外接口

    /// 输入一个 Annex-B 访问单元，输出一段 TS（视频 + 对应的静音音频）
    func feed(_ au: Data, keyframe: Bool) -> Data {
        guard !au.isEmpty else { return Data() }

        var out: [UInt8] = []

        if needTables || keyframe {
            out += emit(payload: pat, pid: patPID, pcr: nil, randomAccess: false)
            out += emit(payload: pmt, pid: pmtPID, pcr: nil, randomAccess: false)
            needTables = false
        }

        // ---- 先补音频，覆盖到当前视频帧的起点 ----
        let videoPts = videoIndex * ptsHz / Int64(fps)
        videoIndex += 1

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

        // ---- 视频 ----
        var pes: [UInt8] = [0x00, 0x00, 0x01, 0xE0, 0x00, 0x00, 0x80, 0x80, 0x05]
        pes += TSMuxer.encodePTS(videoPts, prefix: 0x02)
        pes += [UInt8](au)

        out += emit(payload: pes, pid: videoPID, pcr: videoPts * 300, randomAccess: keyframe)
        return Data(out)
    }

    func invalidateTables() { needTables = true }
}
