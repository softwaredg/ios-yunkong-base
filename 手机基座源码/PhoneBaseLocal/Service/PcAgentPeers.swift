import Foundation

/// 记录连上来的 PC IP，供 tipa 检查更新时先问电脑「包下好了没」。
enum PcAgentPeers {
    private static let lock = NSLock()
    private static var ips: [String] = []
    private static let maxCount = 6

    static func note(_ raw: String) {
        let ip = normalize(raw)
        guard isUsableLanIp(ip) else { return }
        lock.lock()
        defer { lock.unlock() }
        ips.removeAll { $0 == ip }
        ips.insert(ip, at: 0)
        if ips.count > maxCount {
            ips = Array(ips.prefix(maxCount))
        }
    }

    static func candidates() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return ips
    }

    private static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("::ffff:") {
            s = String(s.dropFirst(7))
        }
        if s.hasPrefix("[") && s.hasSuffix("]") {
            s = String(s.dropFirst().dropLast())
        }
        if let colon = s.lastIndex(of: ":"), s.contains(".") {
            // host:port → host（仅 IPv4）
            let host = String(s[..<colon])
            if host.split(separator: ".").count == 4 {
                s = host
            }
        }
        return s
    }

    private static func isUsableLanIp(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        if parts[0] == 127 { return false }
        if parts[0] == 169 && parts[1] == 254 { return false }
        if parts[0] == 0 { return false }
        return true
    }
}
