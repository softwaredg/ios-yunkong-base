import UIKit

/// 所有状态在主队列上更新。使用现有的校验和系统打开流程。
final class AutomaticUpdate {
    static let shared = AutomaticUpdate()
    var status: ((String) -> Void)?
    private var schedule = UpdateSchedule()
    private var lastTransfer: (version: String, time: TimeInterval)?
    private var timer: DispatchSourceTimer?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var foreground: Bool { UIApplication.shared.applicationState == .active && !ProcessRole.isHelper }
    private let submittedKey = "phonebase.lastAutomaticInstall"
    var busy: Bool { schedule.busy }

    func start() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: .main)
        timer = source
        source.setEventHandler { [weak self] in self?.check() }
        source.schedule(deadline: .now() + 5, repeating: 30, leeway: .seconds(2))
        source.resume()
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.protectedDataDidBecomeAvailableNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(resume(_:)), name: name, object: nil)
        }
    }

    @objc private func resume(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.check() }
    }

    private var allowed: Bool {
        guard ServeIntent.shouldServe, !ServeIntent.userStoppedBefore,
              !ServeIntent.handingOff, !UpdateMarker.exists,
              UIApplication.shared.isProtectedDataAvailable,
              !MemoryGuard.shared.trimmedForPressure else { return false }
        if ProcessRole.isHelper {
            return BaseRuntime.shared.isRunning && !HelperLauncher.isMainAppAlive()
        }
        return UIApplication.shared.windows.first(where: { $0.isKeyWindow })?.rootViewController?.presentedViewController == nil
    }

    private func finish(_ result: UpdateSchedule.Outcome, _ text: String) {
        schedule.finish(result, now: now)
        status?(text)
        AppRunLog.shared.append("自动更新 · " + text)
    }

    private func check() {
        // 取消安装时旧 UI 仍在运行。只撤销自己的交接，不影响用户主动停服。
        if let transfer = lastTransfer, now - transfer.time >= 120 {
            lastTransfer = nil
            if UpdateMarker.exists, UpdateMarker.readVersion() == transfer.version,
               UpdateMarker.readBaseline() == TipaSelfUpdate.localVersion,
               !ProcessRole.isHelper, ServeIntent.shouldServe {
                UpdateMarker.clear()
                AppRunLog.shared.append("未完成安装，重新检查旧版投屏服务")
                _ = ServiceGateway.shared.start(automatic: true)
            }
        }
        guard !busy, now >= schedule.due else { return }
        let ready = allowed
        let active = foreground
        let time = now
        guard schedule.begin(now: time, foreground: active, allowed: ready) else { return }
        TipaSelfUpdate.fetchCdnManifest { [self] result in
            switch result {
            case .failed(let error):
                finish(.retry, "检查失败，稍后重试 · " + error)
            case .upToDate(let local, let remote):
                finish(.checked, "本机 \(local) · 线上 \(remote)")
            case .available(_, let manifest):
                guard UpdateSchedule.accepts(version: manifest.version, url: manifest.url, digest: manifest.sha256) else {
                    finish(.retry, "更新地址或校验信息不符合发布规则")
                    return
                }
                if UserDefaults.standard.string(forKey: submittedKey) == manifest.version {
                    finish(.checked, "已提交 \(manifest.version)，可点检查更新手动重试")
                    return
                }
                guard allowed else { finish(.deferred, "稍后再检查"); return }
                VerifiedUpdate.prepare(version: manifest.version, lan: nil, expected: manifest.sha256,
                    progress: { self.status?($0) }) { result in
                    switch result {
                    case .failure(let error): self.finish(.retry, error.localizedDescription)
                    case .success(let package): self.install(package, version: manifest.version)
                    }
                }
            }
        }
    }

    private func install(_ package: VerifiedUpdate.Package, version: String) {
        guard allowed else { finish(.deferred, "暂缓安装，稍后重试"); return }
        let wasActive = foreground
        // 只有巨魔完整读取安装包后才准备交接。被系统拒绝或未取包时继续投屏。
        var completed = false
        VerifiedUpdate.afterRead(package) { [self] in
            guard !completed else { return }
            guard ServeIntent.shouldServe, !ServeIntent.userStoppedBefore, !UpdateMarker.exists else {
                completed = true
                finish(.deferred, "服务已停止或正在交接，暂缓更新")
                return
            }
            completed = true
            lastTransfer = (version, now)
            UserDefaults.standard.set(version, forKey: submittedKey)
            finish(.checked, "已向巨魔发送 \(version)，等待安装结果")
            DispatchQueue.global(qos: .userInitiated).async {
                guard ServeIntent.shouldServe, !ServeIntent.userStoppedBefore,
                      !UpdateMarker.exists else { return }
                HelperLauncher.armPostUpdate(expectVersion: version)
            }
        }
        func unavailable() {
            guard !completed else { return }
            completed = true
            if wasActive {
                self.finish(.retry, "巨魔未接收安装包，请检查 URL Scheme 设置")
            } else {
                self.finish(.foreground, "后台无法打开巨魔，回到基座后重试")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { unavailable() }
        TipaSelfUpdate.openTrollStoreInstall(tipaHttpsURL: package.url) { ok in
            if !ok { unavailable() }
        }
    }
}
