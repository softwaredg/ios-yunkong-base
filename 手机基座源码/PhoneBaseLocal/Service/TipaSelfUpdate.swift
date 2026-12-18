import Foundation
import UIKit

/// 官方清单决定更新版本，电脑仅提供同版本的下载地址。
enum TipaSelfUpdate {
    static let manifestURL = URL(string: "https://touping.facaishu.vip/api/tipa/update")!

    struct Manifest {
        let version: String
        let url: String
        let notes: String
        var sha256: String = ""
    }

    enum CheckResult {
        case upToDate(local: String, remote: String)
        case available(local: String, manifest: Manifest)
        case failed(String)
    }

    static var localVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    static func cmpVer(_ a: String, _ b: String) -> Int {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let d = (i < pa.count ? pa[i] : 0) - (i < pb.count ? pb[i] : 0)
            if d != 0 { return d }
        }
        return 0
    }

    static func trollInstallURL(tipaHttpsURL: String) -> URL? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        let encoded = tipaHttpsURL.addingPercentEncoding(withAllowedCharacters: allowed) ?? tipaHttpsURL
        return URL(string: "apple-magnifier://install?url=\(encoded)")
    }

    /// 只提交一次，避免重复触发同一个安装。
    /// 不走 DocumentInteraction，避免弹「打开方式」菜单。
    static func openTrollStoreInstall(tipaHttpsURL: String, completion: ((Bool) -> Void)? = nil) {
        guard let url = trollInstallURL(tipaHttpsURL: tipaHttpsURL) else {
            DispatchQueue.main.async { completion?(false) }
            return
        }
        openTrollStore(url: url, completion: completion)
    }

    /// 打开已有的 apple-magnifier:// 或 phonebase://（控制通道复用）。
    static func openTrollStore(url: URL, completion: ((Bool) -> Void)? = nil) {
        let run: () -> Void = {
            UIApplication.shared.open(url, options: [:]) { ok in
                AppRunLog.shared.append(ok ? "已发起打开请求，等待安装确认" : "无法打开安装链接")
                completion?(ok)
            }
        }
        if Thread.isMainThread {
            run()
        } else {
            DispatchQueue.main.async(execute: run)
        }
    }

    static func check(completion: @escaping (CheckResult) -> Void) {
        fetchCdnManifest { result in
            guard case .available(let local, let official) = result else { completion(result); return }
            askPcReady { hint in
                guard case .available(_, let mirror)? = hint, mirror.version == official.version,
                      mirror.url.hasPrefix("http://") else { completion(result); return }
                completion(.available(local: local, manifest: Manifest(version: official.version,
                    url: mirror.url, notes: official.notes, sha256: official.sha256)))
            }
        }
    }

    /// 问 PC `/api/tipa/ready`；有更新且给了可装 URL 才返回 available。
    private static func askPcReady(completion: @escaping (CheckResult?) -> Void) {
        let peers = PcAgentPeers.candidates()
        guard !peers.isEmpty else {
            completion(nil)
            return
        }
        let local = localVersion
        func tryAt(_ index: Int) {
            if index >= peers.count {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let ip = peers[index]
            guard let url = URL(string: "http://\(ip):8787/api/tipa/ready") else {
                tryAt(index + 1)
                return
            }
            var req = URLRequest(url: url, timeoutInterval: 1.8)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            URLSession.shared.dataTask(with: req) { data, resp, _ in
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200, let data, !data.isEmpty,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else {
                    DispatchQueue.global().async { tryAt(index + 1) }
                    return
                }
                func str(_ key: String) -> String {
                    if let s = obj[key] as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
                    if let n = obj[key] as? NSNumber { return n.stringValue }
                    return ""
                }
                let version = str("version")
                let ready = (obj["ready"] as? Bool) ?? false
                let lanUrl = str("lanUrl")
                let cdnUrl = str("cdnUrl")
                let notes = str("notes")
                guard !version.isEmpty else {
                    DispatchQueue.global().async { tryAt(index + 1) }
                    return
                }
                if cmpVer(version, local) <= 0 {
                    DispatchQueue.main.async {
                        completion(.upToDate(local: local, remote: version))
                    }
                    return
                }
                // PC 已下好且有局域网地址 → 优先 LAN；否则用 CDN（手机自己下）
                let pick: String
                if ready, lanUrl.hasPrefix("http://") || lanUrl.hasPrefix("https://") {
                    pick = lanUrl
                } else if cdnUrl.hasPrefix("https://") || cdnUrl.hasPrefix("http://") {
                    pick = cdnUrl
                } else {
                    DispatchQueue.global().async { tryAt(index + 1) }
                    return
                }
                let m = Manifest(version: version, url: pick, notes: notes)
                DispatchQueue.main.async {
                    AppRunLog.shared.append(
                        "检查更新经 PC \(ip) ready=\(ready ? 1 : 0) via=\(pick.hasPrefix("http://") && pick.contains(":8787") ? "LAN" : "CDN") ver=\(version)"
                    )
                    completion(.available(local: local, manifest: m))
                }
            }.resume()
        }
        tryAt(0)
    }

    static func fetchCdnManifest(completion: @escaping (CheckResult) -> Void) {
        var req = URLRequest(url: manifestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            let local = localVersion
            if let err {
                DispatchQueue.main.async { completion(.failed(err.localizedDescription)) }
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, resp?.url?.scheme == "https", let data, !data.isEmpty else {
                DispatchQueue.main.async { completion(.failed("HTTP \(code)")) }
                return
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                DispatchQueue.main.async { completion(.failed("清单解析失败")) }
                return
            }
            func str(_ key: String) -> String {
                if let s = obj[key] as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
                if let n = obj[key] as? NSNumber { return n.stringValue }
                return ""
            }
            let version = str("version")
            let url = str("url")
            let notes = str("notes")
            guard !version.isEmpty, url.hasPrefix("https://") else {
                DispatchQueue.main.async { completion(.failed("清单无效")) }
                return
            }
            let m = Manifest(version: version, url: url, notes: notes, sha256: str("sha256"))
            DispatchQueue.main.async {
                if cmpVer(version, local) > 0 {
                    completion(.available(local: local, manifest: m))
                } else {
                    completion(.upToDate(local: local, remote: version))
                }
            }
        }.resume()
    }

    /// 启动时：确认装后版本；仅在本机已相对装前 baseline 升高且达到 expect 时清标记。
    static func resumeInstalledUpdateIfNeeded() {
        guard UpdateMarker.exists else { return }
        let expect = UpdateMarker.readVersion() ?? ""
        let baseline = UpdateMarker.readBaseline() ?? ""
        let local = localVersion
        let upgraded = baseline.isEmpty || cmpVer(local, baseline) > 0
        let expectMet: Bool = {
            if expect.isEmpty || expect == "pending" { return upgraded }
            return cmpVer(local, expect) >= 0
        }()
        if upgraded && expectMet {
            // 装成功后丢掉旧版过夜 mem/杂讯，只留新版本日志
            AppRunLog.shared.clear(
                message: "装后已清空旧运行日志 · 当前 \(local)（装前 \(baseline.isEmpty ? "?" : baseline)）"
            )
            // 不在这里清标记（可能在主线程，且会和 HelperSupervisor 交班抢清）
            AppRunLog.shared.append(
                "装后续上：版本已到位 local=\(local) expect=\(expect) baseline=\(baseline)，标记交 Supervisor"
            )
        } else {
            AppRunLog.shared.append("装后续上：local=\(local) expect=\(expect) baseline=\(baseline)，保留标记")
        }
    }

    /// 从 apple-magnifier://install?url=… 或 tipa HTTPS URL 解析版本号。
    static func versionFromInstallURL(_ url: URL) -> String? {
        var tipaURL = url
        if (url.scheme ?? "").lowercased() == "apple-magnifier" {
            guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let raw = items.first(where: { $0.name.lowercased() == "url" })?.value,
                  let nested = URL(string: raw)
            else { return nil }
            tipaURL = nested
        }
        let name = tipaURL.lastPathComponent
        // IOS投屏-0.2.61.tipa / PhoneBase_0.2.61.tipa / …-0.2.61.ipa
        let pattern = #"(\d+\.\d+(?:\.\d+)?)"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(name.startIndex..<name.endIndex, in: name)
        guard let match = re.firstMatch(in: name, range: range),
              let r = Range(match.range(at: 1), in: name)
        else { return nil }
        return String(name[r])
    }

}
