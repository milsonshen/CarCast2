import Foundation

/// Annex-B H.264 → 分片 MP4（fMP4 / CMAF）。
///
/// 为什么要多这一路：用户实测 **推测试片能播**（普通 `video/mp4`，带 moov、带 Content-Length），
/// 说明车机那套播放器的 MP4 解封装是好的；而同一台车播 TS/HLS 报「播放失败」。
/// 优酷、夸克网盘投给这台车的也都是 MP4 文件。
///
/// 换句话说：这台车极可能**只会放 MP4 文件**，不吃 MPEG-TS。
/// 所以最靠谱的做法不是继续修 TS，而是把直播流也包成 MP4 的样子——
/// 用 fMP4（init segment + moof/mdat 分片）经由 chunked 推给车机，
/// 走的就是它已经验证能播的那条解封装路径。
///
/// 结构：
///   ftyp + moov（含 avcC，参数集一次性写在里面，和普通 MP4 一样）
///   之后每帧一个 moof+mdat 分片，baseMediaDecodeTime 持续推进
final class FMP4Muxer {
    /// init segment（ftyp+moov）。车机后到时必须先补发这一段，否则解不出画面。
    private(set) var initSegment: Data?
    /// 新分片回调
    var onFragment: ((Data) -> Void)?
    /// init 生成回调
    var onInit: ((Data) -> Void)?

    private let trackID: UInt32 = 1
    /// 媒体时间刻度。buildInit 是静态构造器，所以这里必须是静态常量，
    /// 否则静态方法里引用会报 "instance member cannot be used on type"。
    private static let timescale: UInt32 = 90_000
    private var baseDecodeTime: UInt64 = 0
    private var lastPts: Double = -1
    private var sps: [UInt8]?
    private var pps: [UInt8]?

    private static let width = 1280
    private static let height = 720

    func reset() {
        initSegment = nil
        baseDecodeTime = 0
        lastPts = -1
        sps = nil
        pps = nil
    }

    /// 喂一个 Annex-B 访问单元。
    /// - Parameters:
    ///   - keyframe: 是否 IDR（决定 sample flags）
    ///   - seconds: 广播内真实时间，用来算 sample duration
    func feed(_ au: Data, keyframe: Bool, seconds: Double) {
        let nals = FMP4Muxer.splitNALs(au)
        guard !nals.isEmpty else { return }

        var sample: [UInt8] = []
        for nal in nals {
            guard let first = nal.first else { continue }
            let t = first & 0x1F
            if t == 7 { sps = nal; continue }
            if t == 8 { pps = nal; continue }
            if t == 9 { continue }              // AUD 不需要，MP4 里靠 sample 边界
            sample += FMP4Muxer.be32(UInt32(nal.count))
            sample += nal
        }
        guard !sample.isEmpty else { return }

        if initSegment == nil {
            guard keyframe, let s = sps, let p = pps else { return }
            let initBytes = FMP4Muxer.buildInit(sps: s, pps: p)
            initSegment = initBytes
            onInit?(initBytes)
        }

        // sample duration（90kHz）
        var dur: UInt32 = 3000                     // 默认 30fps
        if lastPts >= 0, seconds > lastPts {
            let d = (seconds - lastPts) * Double(FMP4Muxer.timescale)
            // 屏幕捕获是变帧率的：夹在 10fps~2fps 之间，避免一帧几百毫秒把时间轴拉飞
            dur = UInt32(max(4500, min(d, 45000)))
        }
        lastPts = max(lastPts, seconds)

        let fragment = FMP4Muxer.buildFragment(
            trackID: trackID,
            data: sample,
            duration: dur,
            decodeTime: baseDecodeTime,
            keyframe: keyframe)
        baseDecodeTime += UInt64(dur)
        onFragment?(fragment)
    }

    // MARK: - NAL 解析

    private static func splitNALs(_ data: Data) -> [[UInt8]] {
        let b = [UInt8](data)
        var out: [[UInt8]] = []
        var i = 0
        var start = -1
        while i + 2 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                if start >= 0 { out.append(Array(b[start..<i])) }
                i += 3
                start = i
            } else {
                i += 1
            }
        }
        if start >= 0, start < b.count { out.append(Array(b[start..<b.count])) }
        // 去掉尾部可能的 0 填充
        return out.compactMap { nal in
            var n = nal
            while let last = n.last, last == 0 { n.removeLast() }
            return n.isEmpty ? nil : n
        }
    }

    // MARK: - 盒子拼装

    private static func be32(_ v: UInt32) -> [UInt8] {
        [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF),
         UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    private static func be64(_ v: UInt64) -> [UInt8] {
        var out: [UInt8] = []
        for i in stride(from: 56, through: 0, by: -8) {
            out.append(UInt8((v >> UInt64(i)) & 0xFF))
        }
        return out
    }

    private static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        let size = UInt32(8 + payload.count)
        return be32(size) + Array(type.utf8) + payload
    }

    private static func fullBox(_ type: String, version: UInt8, flags: UInt32,
                                _ payload: [UInt8]) -> [UInt8] {
        let vf: [UInt8] = [version,
                          UInt8((flags >> 16) & 0xFF),
                          UInt8((flags >> 8) & 0xFF),
                          UInt8(flags & 0xFF)]
        return box(type, vf + payload)
    }

    /// ftyp + moov，参数集写进 avcC —— 和普通 MP4 完全一致
    private static func buildInit(sps: [UInt8], pps: [UInt8]) -> Data {
        var out: [UInt8] = []

        // ---- ftyp ----
        var ftypPayload: [UInt8] = Array("isom".utf8)
        ftypPayload += be32(512)
        ftypPayload += Array("isom".utf8)
        ftypPayload += Array("iso2".utf8)
        ftypPayload += Array("avc1".utf8)
        ftypPayload += Array("mp41".utf8)
        out += box("ftyp", ftypPayload)

        // ---- moov ----
        var moovPayload: [UInt8] = []

        // mvhd（v0）
        var mvhd: [UInt8] = be32(0)                 // creation
        mvhd += be32(0)                             // modification
        mvhd += be32(1000)                          // timescale
        mvhd += be32(0)                             // duration（直播留 0）
        mvhd += be32(0x0001_0000)                   // rate 1.0
        mvhd += [0x01, 0x00]                        // volume 1.0
        mvhd += [0x00, 0x00]                        // reserved
        mvhd += [UInt8](repeating: 0, count: 8)     // reserved
        // matrix
        mvhd += be32(0x0001_0000) + be32(0) + be32(0)
        mvhd += be32(0) + be32(0x0001_0000) + be32(0)
        mvhd += be32(0) + be32(0) + be32(0x4000_0000)
        mvhd += [UInt8](repeating: 0, count: 24)    // pre_defined
        mvhd += be32(2)                             // next_track_ID
        moovPayload += fullBox("mvhd", version: 0, flags: 0, mvhd)

        // trex（分片必需，播放器据此推 sample 默认值）
        var trex: [UInt8] = be32(1)                 // track_ID
        trex += be32(1)                             // default_sample_description_index
        trex += be32(3000)                          // default_sample_duration
        trex += be32(0)                             // default_sample_size
        trex += be32(0)                             // default_sample_flags

        // trak
        var trakPayload: [UInt8] = []

        // tkhd（v0）
        var tkhd: [UInt8] = be32(0) + be32(0)
        tkhd += be32(1)                             // track_ID
        tkhd += be32(0)                             // reserved
        tkhd += be32(0)                             // duration
        tkhd += [UInt8](repeating: 0, count: 8)     // reserved
        tkhd += [0, 0]                              // layer
        tkhd += [0, 0]                              // alternate_group
        tkhd += [0, 0]                              // volume（视频 0）
        tkhd += [UInt8](repeating: 0, count: 2)     // reserved
        tkhd += be32(0x0001_0000) + be32(0) + be32(0)
        tkhd += be32(0) + be32(0x0001_0000) + be32(0)
        tkhd += be32(0) + be32(0) + be32(0x4000_0000)
        tkhd += be32(UInt32(width) << 16)           // width 16.16
        tkhd += be32(UInt32(height) << 16)          // height 16.16
        trakPayload += fullBox("tkhd", version: 0, flags: 3, tkhd)

        // mdia
        var mdiaPayload: [UInt8] = []

        // mdhd（v0）
        var mdhd: [UInt8] = be32(0) + be32(0)
        mdhd += be32(FMP4Muxer.timescale)
        mdhd += be32(0)                             // duration 0（直播）
        mdhd += [0x55, 0xC4]                        // language 'und'
        mdhd += [0, 0]
        mdiaPayload += fullBox("mdhd", version: 0, flags: 0, mdhd)

        // hdlr='vide'
        var hdlr: [UInt8] = be32(0)
        hdlr += Array("vide".utf8)
        hdlr += [UInt8](repeating: 0, count: 12)
        hdlr += Array("VideoHandler".utf8) + [0]
        mdiaPayload += fullBox("hdlr", version: 0, flags: 0, hdlr)

        // minf
        var minfPayload: [UInt8] = []
        var vmhd: [UInt8] = [0x00, 0x00]            // graphicsmode = 0 (copy)
        vmhd += [0x00, 0x00, 0x00, 0x00, 0x00, 0x00] // opcolor RGB = 0,0,0
        minfPayload += fullBox("vmhd", version: 0, flags: 1, vmhd)

        // dinf → dref → url
        let urlBox = fullBox("url ", version: 0, flags: 1, [])
        let dref = fullBox("dref", version: 0, flags: 0, be32(1) + urlBox)
        minfPayload += box("dinf", dref)

        // stbl
        var stblPayload: [UInt8] = []

        // avcC
        var avcC: [UInt8] = [1]                     // configurationVersion
        avcC += [sps.count > 3 ? sps[1] : 0x42]     // AVCProfileIndication
        avcC += [sps.count > 3 ? sps[2] : 0x00]     // profile_compatibility
        avcC += [sps.count > 3 ? sps[3] : 0x1F]     // AVCLevelIndication
        avcC += [0xFF]                              // lengthSizeMinusOne = 3
        avcC += [0xE1]                              // numOfSPS = 1
        avcC += [UInt8((sps.count >> 8) & 0xFF), UInt8(sps.count & 0xFF)] + sps
        avcC += [0x01]                              // numOfPPS
        avcC += [UInt8((pps.count >> 8) & 0xFF), UInt8(pps.count & 0xFF)] + pps

        var avc1: [UInt8] = [UInt8](repeating: 0, count: 6)
        avc1 += [0x00, 0x01]                        // data_reference_index
        avc1 += [UInt8](repeating: 0, count: 16)    // pre_defined / reserved
        avc1 += [UInt8((width >> 8) & 0xFF), UInt8(width & 0xFF)]
        avc1 += [UInt8((height >> 8) & 0xFF), UInt8(height & 0xFF)]
        avc1 += be32(0x0048_0000)                   // horizresolution 72dpi
        avc1 += be32(0x0048_0000)                   // vertresolution
        avc1 += be32(0)                             // reserved
        avc1 += [0x00, 0x01]                        // frame_count
        avc1 += [UInt8](repeating: 0, count: 32)    // compressorname
        avc1 += [0x00, 0x18]                        // depth 24
        avc1 += [0xFF, 0xFF]                        // pre_defined = -1
        avc1 += box("avcC", avcC)
        stblPayload += box("stsd", be32(1) + box("avc1", avc1))

        // 分片流里这些表都是空的，但盒子必须在，否则严格解析器会报错
        stblPayload += fullBox("stts", version: 0, flags: 0, be32(0))
        stblPayload += fullBox("stsc", version: 0, flags: 0, be32(0))
        stblPayload += fullBox("stsz", version: 0, flags: 0, be32(0) + be32(0))
        stblPayload += fullBox("stco", version: 0, flags: 0, be32(0))

        minfPayload += box("stbl", stblPayload)
        mdiaPayload += box("minf", minfPayload)
        trakPayload += box("mdia", mdiaPayload)
        moovPayload += box("trak", trakPayload)
        moovPayload += box("mvex", fullBox("trex", version: 0, flags: 0, trex))

        out += box("moov", moovPayload)
        return Data(out)
    }

    /// 一个 sample 的分片：moof + mdat
    ///
    /// trun 里的 data_offset 必须等于 moof 的字节长度（相对 moof 起点指向 mdat 负载）。
    /// 这个值依赖 moof 自身长度，属于自指，所以这里拼两遍：
    /// 先用 0 占位量出长度，再按真实长度重建一次。硬编码下标极易随盒子增删失效。
    private static func buildFragment(trackID: UInt32, data: [UInt8],
                                      duration: UInt32, decodeTime: UInt64,
                                      keyframe: Bool) -> Data {
        let sampleFlags: UInt32 = keyframe ? 0x0200_0000 : 0x0101_0000

        func makeMoof(dataOffset: UInt32) -> [UInt8] {
            // tfhd flags: 0x020000 default-base-is-moof
            let tfhd = fullBox("tfhd", version: 0, flags: 0x020000, be32(trackID))
            let tfdt = fullBox("tfdt", version: 1, flags: 0, be64(decodeTime))

            // trun flags: 0x000001 data_offset | 0x000100 sample_duration
            //            | 0x000200 sample_size | 0x000400 sample_flags
            let trunFlags: UInt32 = 0x000001 | 0x000100 | 0x000200 | 0x000400
            var trunPayload: [UInt8] = be32(1)              // sample_count
            trunPayload += be32(dataOffset)
            trunPayload += be32(duration)
            trunPayload += be32(UInt32(data.count))
            trunPayload += be32(sampleFlags)
            let trun = fullBox("trun", version: 0, flags: trunFlags, trunPayload)

            let mfhd = fullBox("mfhd", version: 0, flags: 0, be32(1))
            let traf = box("traf", tfhd + tfdt + trun)
            return box("moof", mfhd + traf)
        }

        let probe = makeMoof(dataOffset: 0)
        // 关键：tfhd 用了 default-base-is-moof，base 是 moof 起点，
        // 而 sample 数据在 mdat 负载处 —— 也就是 moof 结尾再跳过 mdat 的 8 字节头。
        // 少算这 8 字节，播放器会从 mdat 头里读数据，解出来是花屏或直接报错。
        let dataOffset = UInt32(probe.count) + 8
        let moof = makeMoof(dataOffset: dataOffset)
        return Data(moof + box("mdat", data))
    }
}
