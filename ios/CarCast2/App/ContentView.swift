import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var engine = StreamEngine()
    @State private var manual = ""
    @AppStorage(StreamEngine.segmentSecondsKey) private var segmentSeconds: Double = 6.0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    statusCard
                    previewCard
                    broadcastCard
                    deviceCard
                    tuningCard
                    manualCard
                }
                .padding(16)
            }
            .background(Color(white: 0.06).ignoresSafeArea())
            .navigationTitle("CarCast 2")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - 状态

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Circle()
                    .fill(engine.running ? Color(red: 0.24, green: 0.78, blue: 0.64)
                                         : Color(white: 0.35))
                    .frame(width: 10, height: 10)
                Text(engine.status).font(.headline)
                Spacer()
                if engine.fps > 0 {
                    Text(String(format: "%.1f fps", engine.fps))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if !engine.detail.isEmpty {
                ScrollView {
                    Text(engine.detail)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
            }
            if engine.frames > 0 {
                Text("已转发 \(engine.frames) 帧 · \(engine.mode) 模式")
                    .font(.caption2)
                    .foregroundStyle(Color(white: 0.45))
            }
            HStack(spacing: 12) {
                Button(engine.running ? "停止" : "启动") {
                    engine.running ? engine.stop() : engine.start()
                }
                .buttonStyle(.borderedProminent)
                .tint(engine.running ? .red : Color(red: 0.24, green: 0.78, blue: 0.64))

                Button("重新发现") { engine.discover() }
                    .buttonStyle(.bordered)
                    .disabled(!engine.running)

                Button("诊断") {
                    Task { await engine.diagnose() }
                }
                .buttonStyle(.bordered)
            }
            // 两个投送按钮单独一行：并排放五个会挤成省略号
            HStack(spacing: 12) {
                Button("推测试片") {
                    Task { await engine.playSample() }
                }
                .buttonStyle(.bordered)
                .disabled(!engine.running)

                Button("推自检片") {
                    Task { await engine.playPipeTest() }
                }
                .buttonStyle(.bordered)
                .disabled(!engine.running)

                // 把测试片冒充成本地第 900 段：走真实的 /seg900.mp4 路径和真实段标题，
                // 但字节是车上确认能播的那份。一次点击就能把"文件坏"和
                // "路径/时序被打断"这两种原因分开。
                Button("伪装段") {
                    Task { await engine.playFakeSegment() }
                }
                .buttonStyle(.bordered)
                .disabled(!engine.running)

                // 和「伪装段」成对：同样路径、同样标题、同样只推一次，
                // 但字节换成真实录制的那段。两者一比就知道问题在文件还是在传输。
                Button("测真段") {
                    Task { await engine.playRealSegment() }
                }
                .buttonStyle(.bordered)
                .disabled(!engine.running)

                Spacer()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 正在推的画面

    /// 这一块是本轮排查的核心：把「我们推给车机的那份文件」在本地解一帧出来。
    ///
    /// 车机上显示成什么样，在车里只能靠肉眼描述；但文件里装的是什么，
    /// 在这里是确定的。两者一对照，问题就只剩一半的可能。
    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("正在推的画面").font(.headline)
                Spacer()
                Button {
                    UIPasteboard.general.string = engine.diagnosticText()
                } label: {
                    Label("复制诊断", systemImage: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(white: 0.04))
                if let thumb = engine.latestThumb {
                    Image(uiImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                } else {
                    Text("等第一段录出来")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(height: 148)

            Text(engine.thumbNote)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)

            Text("这是推给车机那份文件里解出来的中间一帧。亮度三个数对应片头/中间/片尾——都接近 0.00 说明根本没采到画面。分辨率那一栏高大于宽，说明画布已经按手机屏幕的比例铺满了。")
                .font(.caption2)
                .foregroundStyle(Color(white: 0.45))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 屏幕广播

    private var broadcastCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("屏幕广播").font(.headline)
                Spacer()
                Text(engine.broadcasting ? "已接入" : "未接入")
                    .font(.caption)
                    .foregroundStyle(engine.broadcasting
                                     ? Color(red: 0.24, green: 0.78, blue: 0.64)
                                     : Color(white: 0.5))
            }
            Text("点下面的按钮，在系统弹窗里选“CarCast 2”开始录制。录制期间 iPhone 上显示什么，车机就看到什么。")
                .font(.caption)
                .foregroundStyle(.secondary)

            // 没在录屏时最容易被误解的一点：车机那边还能播东西，
            // 但播的只能是测试图或者上一段存下来的画面，永远不可能是你现在的屏幕。
            if !engine.broadcasting {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                    Text("现在没在录屏。车机上看到的东西不可能是你的屏幕——只能是测试图或旧画面。先点下面这个按钮。")
                        .font(.caption2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(Color(red: 0.95, green: 0.62, blue: 0.28))
            }

            Button {
                engine.openBroadcastPicker()
            } label: {
                Label("开始屏幕广播", systemImage: "record.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 设备

    private var deviceCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("车机").font(.headline)
                Spacer()
                if !engine.connectedRenderer.isEmpty {
                    Text(engine.connectedRenderer)
                        .font(.caption)
                        .foregroundStyle(Color(red: 0.24, green: 0.78, blue: 0.64))
                }
            }
            if engine.devices.isEmpty {
                Text("还没发现设备")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(engine.devices, id: \.self) { loc in
                    Button {
                        engine.connect(to: loc)
                    } label: {
                        HStack {
                            Image(systemName: "tv")
                            Text(URL(string: loc)?.host ?? loc)
                                .font(.caption.monospaced())
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                        }
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 调参

    /// 段长是这套方案里唯一一个"车机敏感度"旋钮。
    ///
    /// 换段就是一次 SetAVTransportURI，车机在这一刻要重新打开一个 URI、重新建解码器。
    /// 5 秒一段 = 每分钟 12 次这种抖动。有的车机完全无感，有的每次都停半秒。
    /// 与其改代码重装，不如让它可调：卡就把段拉长，延迟敏感就缩短。
    private var tuningCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("段长").font(.headline)
                Spacer()
                Text(String(format: "%.1f s", segmentSeconds))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color(red: 0.24, green: 0.78, blue: 0.64))
            }
            Slider(value: $segmentSeconds, in: 3...15, step: 1)
                .disabled(engine.running)
            Text(engine.running
                 ? "改段长需要先停止，再启动"
                 : "换段越频繁，车机重新开始的次数越多。播放有停顿就拉长。")
                .font(.caption2)
                .foregroundStyle(Color(white: 0.45))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 手填 IP

    private var manualCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("手动指定车机").font(.headline)
            HStack {
                TextField("192.168.1.1", text: $manual)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.decimalPad)
                    .autocorrectionDisabled()
                Button("连接") {
                    engine.manualIP = manual
                    engine.discover()
                }
                .buttonStyle(.bordered)
            }
            Text("SSDP 被路由器挡住时用这个：填车机 IP，直接尝试连它的 80 端口取设备描述。")
                .font(.caption2)
                .foregroundStyle(Color(white: 0.45))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 16))
    }
}

#Preview {
    ContentView()
}
