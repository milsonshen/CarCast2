# CarCast 2 —— iPhone 屏幕实时投到车机（DLNA / UPnP）

把 iPhone 的真实屏幕画面，实时推到车机的 DLNA 接收端播放。车机不用装任何东西，只要它支持 DLNA 投屏（很多国产车机的「投屏」入口就是这个）。

和前一代 CarMode-DLNA 补丁版不同，这一版是**独立 App**，用 ReplayKit 抓真实屏幕，不再自己画一个假的 CarPlay 桌面。

## 链路

```
iPhone 屏幕
  └─ ReplayKit 屏幕广播（CarCast2Broadcast.appex）
       └─ VideoToolbox H.264 硬编码（Shared/ScreenEncoder.swift）
            └─ loopback TCP 127.0.0.1:19999（Shared/FrameLink.swift）
                 └─ 主 App（App/StreamEngine.swift）
                      ├─ MPEG-TS 封装 + 48kHz 静音 AAC（App/Stream/TSMuxer.swift）
                      ├─ HTTP 服务 :8080/live.ts（App/Stream/LiveStreamServer.swift）
                      ├─ SSDP 发现车机（App/Stream/UDPDiscovery.swift）
                      └─ SOAP SetAVTransportURI + Play（App/Stream/DLNAController.swift）
                           └─ 车机播放
```

扩展的内存预算是 50MB，所以编码放扩展、封装和推流放主 App，中间用 loopback TCP 过一道帧。

## 为什么这么设计

| 决定 | 原因 |
|---|---|
| 扩展不直接推 DLNA | 扩展随时可能被系统杀掉，且 50MB 内存放不下 HTTP 服务 + socket 池 |
| TS 优先、HLS 退路 | 多数车机吃 `video/mp2t` 直播流；不吃就退 HLS 分片 |
| 补一条静音 AAC 轨 | 大量 DLNA Sink 见到「只有视频轨」的 PMT 直接不播 |
| 每秒一个心跳、6 秒无关键帧重推 | 车机 UI 切走再回来会掉连接，靠这个自动恢复 |
| SSDP 对每个网卡各开 socket | iOS 上 NWConnection 发组播常因接口未绑定静默失败 |

## 目录

```
ios/CarCast2/
├── project.yml                  xcodegen 工程定义（两个 target）
├── App/
│   ├── CarCast2App.swift
│   ├── ContentView.swift        状态 / 屏幕广播 / 设备 / 手填 IP 四张卡
│   ├── StreamEngine.swift       总调度
│   ├── Info.plist
│   ├── CarCast2.entitlements
│   └── Stream/
│       ├── TSMuxer.swift        Annex-B H.264 + 静音 AAC → MPEG-TS
│       ├── LiveStreamServer.swift  HTTP :8080，/live.ts chunked、/live.m3u8、/segN.ts
│       ├── UDPDiscovery.swift   SSDP M-SEARCH（POSIX socket，多网卡）
│       ├── DLNAController.swift SOAP AVTransport / ConnectionManager
│       └── HLSSegmenter.swift   TS 切片兜底
├── Broadcast/
│   ├── SampleHandler.swift      RPBroadcastSampleHandler
│   ├── Info.plist
│   └── CarCast2Broadcast.entitlements
└── Shared/
    ├── ScreenEncoder.swift      VideoToolbox 编码 + Annex-B 转换
    └── FrameLink.swift          loopback 帧通道（Server / Client）
```

## 装法

1. 从 Release 下载 `CarCast2.ipa`
2. TrollStore 打开 → 安装
3. 手机与车机连同一个 Wi-Fi（或手机开热点给车机）
4. 打开 CarCast 2 → 点「启动」→ 等设备列表出现车机
5. 点「开始屏幕广播」→ 系统弹窗选「CarCast 2」→ 开始录制
6. 车机上如果没自动起播，手动在车机投屏里选一下

## 已知限制

- 需要 iOS 16.4+、arm64
- 车机必须是 DLNA/UPnP MediaRenderer；只支持私有投屏协议的（部分车型）不行
- 路由器开了 AP 隔离会直接失败，投屏前确认手机和车机互相能 ping 通
- 屏幕广播有系统级红点提示，无法去掉
- 音频目前是静音轨占位，屏幕声音转发在计划里

## License

AGPL-3.0。DLNA/UPnP 协议实现参考了 OpenXPlay-Stream 的 `kotlin/cast` 模块（AGPL-3.0-only）。
