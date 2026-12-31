import Foundation
import UIKit
import CryptoKit
import Tiercel

/// The PC supplies only a mirror hint. Version and digest come from HTTPS.
enum VerifiedUpdate {
    static let manager: SessionManager = {
        var config = SessionConfiguration()
        config.allowsCellularAccess = true
        config.timeoutIntervalForRequest = 12
        config.maxConcurrentTasksLimit = 1
        return SessionManager(ProcessRole.isHelper ? "tipa-helper" : "tipa-app", configuration: config)
    }()

    struct Package {
        let url: String
        let file: URL
    }

    // All transitions are serialized on the main queue. Late callbacks cannot open a second installer.
    private static var active: UUID?
    private static var servers: [String: LocalHTTPServer] = [:]

    static func prepare(version: String, lan: String?, expected: String? = nil,
                        progress: @escaping (String) -> Void = { _ in },
                        completion: @escaping (Result<Package, Error>) -> Void) {
        DispatchQueue.main.async {
            guard active == nil else { completion(.failure(problem("已有更新正在下载"))); return }
            let run = UUID()
            active = run
            var clearTask: (() -> Void)?
            func finish(_ result: Result<Package, Error>) {
                guard active == run else { return }
                active = nil
                clearTask?()
                clearTask = nil
                if case .failure(let error) = result { AppRunLog.shared.append("更新失败 · \(error.localizedDescription)") }
                completion(result)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 72) {
                guard active == run else { return }
                finish(.failure(problem("下载超时，未打开巨魔。请检查网络后重试")))
            }
            progress("正在核对发布版本…")
            TipaSelfUpdate.fetchCdnManifest { result in
                guard active == run else { return }
                guard case .available(_, let m) = result else {
                    if case .failed(let reason) = result { finish(.failure(problem(reason))) }
                    else { finish(.failure(problem("当前已是最新版本"))) }
                    return
                }
                let sha = m.sha256.lowercased()
                guard m.version == version, (expected?.lowercased() ?? sha) == sha,
                      sha.count == 64, sha.allSatisfy({ $0.isHexDigit }),
                      version.range(of: #"^[0-9]+(\.[0-9]+){1,3}$"#, options: .regularExpression) != nil,
                      URL(string: m.url)?.scheme == "https" else {
                    finish(.failure(problem("版本或 SHA256 与官方清单不符，请刷新更新列表")))
                    return
                }
                var sources = [m.url, m.url, m.url]
                if let lan, let url = URL(string: lan), url.scheme == "http",
                   let host = url.host, PcAgentPeers.candidates().contains(host),
                   url.user == nil, url.password == nil, url.pathExtension == "tipa" {
                    sources.insert(lan, at: 0)
                }
                var generation = 0
                func start(_ index: Int) {
                    guard active == run else { return }
                    generation += 1
                    let attempt = generation
                    let source = sources[index]
                    let isLAN = source != m.url
                    let label = isLAN ? "局域网" : "公网"
                    // Only the first attempt uses the persistent background queue.
                    let native = index > 0
                    let channel = native ? "URLSession" : "Tiercel"
                    func retry(_ reason: String) {
                        guard active == run, generation == attempt else { return }
                        generation += 1
                        clearTask?()
                        clearTask = nil
                        AppRunLog.shared.append("更新 \(label) · \(channel) 第\(index + 1)次 · \(reason)")
                        guard index + 1 < sources.count else { finish(.failure(problem(reason))); return }
                        progress("\(label)下载失败，正在用系统下载器重试…")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { start(index + 1) }
                    }
                    func receive(_ result: Result<Data, Error>) {
                        DispatchQueue.main.async {
                            guard active == run, generation == attempt else { return }
                            switch result {
                            case .failure(let error):
                                retry(UpdatePackageCheck.detail(error))
                            case .success(let data):
                                do {
                                    let pkg = try serve(data, version: version)
                                    finish(.success(pkg))
                                } catch { finish(.failure(error)) }
                            }
                        }
                    }
                    progress(native ? "正在用系统下载器下载…" : "正在从\(label)下载…")
                    if native {
                        guard let url = URL(string: source), url.scheme == "https" else {
                            retry("公网下载地址无效")
                            return
                        }
                        let config = URLSessionConfiguration.ephemeral
                        config.urlCache = nil
                        config.requestCachePolicy = .reloadIgnoringLocalCacheData
                        config.timeoutIntervalForRequest = 12
                        config.timeoutIntervalForResource = 18
                        let session = URLSession(configuration: config)
                        let task = session.downloadTask(with: url) { file, response, error in
                            // URLSession deletes the temporary file as soon as this callback returns.
                            receive(Result {
                                if let error { throw error }
                                guard let http = response as? HTTPURLResponse,
                                      http.url?.scheme == "https" else { throw problem("公网响应无效") }
                                guard http.statusCode == 200 else { throw problem("HTTP \(http.statusCode)") }
                                guard let file else { throw problem("未收到安装包文件") }
                                return try UpdatePackageCheck.read(file, sha: sha)
                            })
                        }
                        clearTask = { session.invalidateAndCancel() }
                        task.resume()
                        return
                    }
                    guard let task = manager.download(source) else { retry("下载地址不可用"); return }
                    clearTask = { manager.remove(task, completely: true) }
                    task.progress { task in
                        guard active == run, generation == attempt else { return }
                        progress("\(label)下载 \(Int(task.progress.fractionCompleted * 100))%")
                    }.failure { task in
                        retry(task.error.map { UpdatePackageCheck.detail($0) } ?? "下载器未返回错误码")
                    }.success { task in
                        guard active == run, generation == attempt else { return }
                        progress("正在校验安装包…")
                        let file = URL(fileURLWithPath: task.filePath)
                        DispatchQueue.global(qos: .userInitiated).async {
                            receive(Result { try UpdatePackageCheck.read(file, sha: sha) })
                        }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + (isLAN ? 8 : 14)) {
                        guard active == run, generation == attempt else { return }
                        retry("\(label)下载超时")
                    }
                }
                start(0)
            }
        }
    }

    private static func problem(_ message: String) -> NSError {
        NSError(domain: "PhoneBase.Update", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func serve(_ bytes: Data, version: String) throws -> Package {
        let dir = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let file = dir.appendingPathComponent("PhoneBase_\(version).tipa")
        try bytes.write(to: file, options: .atomic)
        let path = "/\(UUID().uuidString)/\(file.lastPathComponent)"
        let server = LocalHTTPServer(port: 0, package: (path, bytes))
        try server.start()
        let url = "http://127.0.0.1:\(server.port)\(path)"
        servers[url] = server
        var backgroundID = UIBackgroundTaskIdentifier.invalid
        func endTransfer() {
            guard backgroundID != .invalid else { return }
            let id = backgroundID
            backgroundID = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
        if !ProcessRole.isHelper {
            backgroundID = UIApplication.shared.beginBackgroundTask(withName: "PhoneBase package transfer") {
                endTransfer()
            }
        }
        server.onPackageRead = {
            DispatchQueue.main.async { endTransfer() }
            AppRunLog.shared.append("已发送完整安装包 \(version)，等待装后版本确认")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) {
            endTransfer()
            servers.removeValue(forKey: url)?.stop()
        }
        return Package(url: url, file: file)
    }

    static func afterRead(_ package: Package, action: @escaping () -> Void) {
        var handled = false
        let previous = servers[package.url]?.onPackageRead
        servers[package.url]?.onPackageRead = {
            previous?()
            DispatchQueue.main.async {
                if handled { return }
                handled = true
                AppRunLog.shared.append("安装包已完整发送，等待版本确认")
                action()
            }
        }
    }
}
