import SwiftUI

struct ContentView: View {
    @StateObject private var engine = StreamEngine()
    @State private var manual = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    statusCard
                    broadcastCard
                    deviceCard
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

                Button("推测试片") {
                    Task { await engine.playSample() }
                }
                .buttonStyle(.bordered)
                .disabled(!engine.running)
            }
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
