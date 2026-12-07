import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// iOS 侧 SSDP 组播发现（POSIX socket 实现）。
/// 用 BSD socket 而不是 NWConnection：iOS 上 NWConnection 发组播经常因为接口未绑定而静默失败，
/// 直接 setsockopt(IP_MULTICAST_IF) + sendto 最可靠。每个本地 IPv4 网卡各开一个 socket，
/// 同时发 MediaRenderer / AVTransport / rootdevice 三种 ST，共 3 轮。
final class UDPDiscovery {
    private var cancelled = false

    /// 同步阻塞调用，务必在后台队列执行。
    /// unicastTargets：手动指定的车机 IP，会额外单播一份 M-SEARCH（部分车机不响应组播）。
    func discover(timeout: TimeInterval = 5,
                  unicastTargets: [String] = [],
                  completion: @escaping ([String]) -> Void) {
        cancelled = false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = self?.run(timeout: timeout, unicast: unicastTargets) ?? []
            completion(result)
        }
    }

    func stop() { cancelled = true }

    // MARK: - 核心

    private func run(timeout: TimeInterval, unicast: [String] = []) -> [String] {
        let targets = [
            "urn:schemas-upnp-org:device:MediaRenderer:1",
            "urn:schemas-upnp-org:service:AVTransport:1",
            "upnp:rootdevice",
        ]
        let ifaces = Self.localIPv4Addresses()
        var socks: [Int32] = []
        var locations = Set<String>()

        for ip in ifaces {
            guard let s = Self.openMulticastSocket(localIP: ip) else { continue }
            socks.append(s)
        }
        if socks.isEmpty {
            if let s = Self.openMulticastSocket(localIP: nil) { socks.append(s) }
        }
        guard !socks.isEmpty else { return [] }

        var dest = sockaddr_in()
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = in_port_t(1900).bigEndian
        dest.sin_addr.s_addr = inet_addr("239.255.255.250")
        let destLen = socklen_t(MemoryLayout<sockaddr_in>.size)

        // 单播目标
        var unicastDests: [(String, sockaddr_in)] = []
        for ip in unicast where !ip.isEmpty {
            var d = sockaddr_in()
            d.sin_family = sa_family_t(AF_INET)
            d.sin_port = in_port_t(1900).bigEndian
            inet_pton(AF_INET, ip, &d.sin_addr)
            unicastDests.append((ip, d))
        }

        let start = Date()
        var round = 0
        var buffer = [UInt8](repeating: 0, count: 16384)

        while !cancelled, Date().timeIntervalSince(start) < timeout {
            // 每 600ms 发一轮，共 3 轮
            if round < 3, Date().timeIntervalSince(start) >= Double(round) * 0.6 {
                for s in socks {
                    for st in targets {
                        let msg = "M-SEARCH * HTTP/1.1\r\n" +
                            "HOST: 239.255.255.250:1900\r\n" +
                            "MAN: \"ssdp:discover\"\r\n" +
                            "MX: 2\r\n" +
                            "USER-AGENT: CarCast/1.0 UPnP/1.1\r\n" +
                            "ST: \(st)\r\n\r\n"
                        let bytes = Array(msg.utf8)
                        _ = withUnsafePointer(to: dest) { p in
                            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                sendto(s, bytes, bytes.count, 0, sa, destLen)
                            }
                        }
                    }
                    // 单播探测：部分车机只回单播
                    for (ip, d) in unicastDests {
                        var dd = d
                        let msg = "M-SEARCH * HTTP/1.1\r\n" +
                            "HOST: \(ip):1900\r\n" +
                            "MAN: \"ssdp:discover\"\r\nMX: 2\r\n" +
                            "USER-AGENT: CarCast/1.0 UPnP/1.1\r\n" +
                            "ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n"
                        let bytes = Array(msg.utf8)
                        _ = withUnsafePointer(to: &dd) { p in
                            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                sendto(s, bytes, bytes.count, 0, sa, destLen)
                            }
                        }
                    }
                }
                round += 1
            }

            // poll 100ms 收包
            var fds = socks.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            let remainMs = Int32(max(1, min(100, (timeout - Date().timeIntervalSince(start)) * 1000)))
            let ready = fds.withUnsafeMutableBufferPointer { buf in
                poll(buf.baseAddress, nfds_t(buf.count), remainMs)
            }
            if ready > 0 {
                for i in 0..<socks.count where (fds[i].revents & Int16(POLLIN)) != 0 {
                    let n = recv(socks[i], &buffer, buffer.count, 0)
                    if n > 0 {
                        let text = String(decoding: buffer[0..<n], as: UTF8.self)
                        for line in text.components(separatedBy: "\r\n") {
                            let lower = line.lowercased()
                            if lower.hasPrefix("location:") {
                                let v = line.dropFirst(9).trimmingCharacters(in: .whitespaces)
                                if !v.isEmpty { locations.insert(v) }
                            }
                        }
                    }
                }
            }
        }

        socks.forEach { close($0) }
        return Array(locations)
    }

    private static func openMulticastSocket(localIP: String?) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var ttl: UInt8 = 2
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        // 关闭组播回环对我们没影响
        var loop: UInt8 = 1
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt8>.size))

        if let ip = localIP {
            var addr = in_addr()
            inet_pton(AF_INET, ip, &addr)
            setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &addr, socklen_t(MemoryLayout<in_addr>.size))
        }

        // 绑定到临时端口（不能绑 1900，会和系统 SSDP 冲突）
        var local = sockaddr_in()
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = 0
        if let ip = localIP { inet_pton(AF_INET, ip, &local.sin_addr) } else { local.sin_addr.s_addr = INADDR_ANY }
        let bindResult = withUnsafePointer(to: local) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindResult != 0 { close(fd); return nil }
        return fd
    }

    // MARK: - 本地 IPv4

    static func localIPv4Addresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            if (flags & IFF_UP) == 0 || (flags & IFF_LOOPBACK) != 0 { continue }
            if name.hasPrefix("pdp_ip") || name.hasPrefix("utun") { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if ip != "0.0.0.0" && !result.contains(ip) {
                    // 个人热点场景下 iPhone 自己就是网关（bridge100 / 172.20.10.1），
                    // 这个地址必须排在前面，否则推流 URL 会指到别的网卡上
                    if name == "bridge100" || ip.hasPrefix("172.20.10.1") {
                        result.insert(ip, at: 0)
                    } else if name == "en0" {
                        result.insert(ip, at: 0)
                    } else {
                        result.append(ip)
                    }
                }
            }
        }
        return result
    }

    /// 用于生成推流 URL 的地址（WiFi 优先）
    static func preferredIPv4() -> String {
        localIPv4Addresses().first ?? "127.0.0.1"
    }
}
