import Foundation
import Darwin

/// 主 UI 进程内的后台服务守护。
///
/// 背景：Helper 常驻听 11019，但它被 iOS 回收/挂起后没有任何进程负责把它拉回来；
/// 主 UI 又不保活，切后台/锁屏后整组进程被挂起，就出现「用着用着断开、再也连不上，
/// 手动打开基座才恢复」。
///
/// 现在主 UI 常驻音频保活，这里每 5s 探一次 11019：连续 2 次不可达就自动重新拉起
/// Helper；Helper 拉不起来再走 ServiceGateway 主进程兜底开服。用户主动停止服务
/// （ServeIntent flag 清掉）时不做任何自动拉起。
final class ServiceWatchdog {
    static let shared = ServiceWatchdog()

    private let queue = DispatchQueue(label: "cn.iosmirror.base.service-watchdog")
    private var timer: DispatchSourceTimer?
    private var failStreak = 0
    private var lastRunAt = Date.distantPast
    private var lastRecoverAt = Date.distantPast

    /// 5s 一拍；单次探活超时 1.8s（HelperLauncher.tipaHealthy）
    private let tickSec: TimeInterval = 5
    /// 连续 2 次不可达才动手，避免探活抖动误杀健康的 Helper
    private let failNeed = 2
    /// 恢复失败重试间隔
    private let recoverCooldownSec: TimeInterval = 20

    private init() {}

    func start() {
        guard !ProcessRole.isHelper else { return }
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + self.tickSec, repeating: self.tickSec)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            self.timer = t
        }
    }

    private func tick() {
        let now = Date()
        guard now.timeIntervalSince(lastRunAt) >= tickSec - 1 else { return }
        lastRunAt = now

        // 用户主动停止了服务（flag 已清）→ 不自动拉起
        guard ServeIntent.shouldServe else {
            failStreak = 0
            return
        }
        // 主 UI 保活兜底：BaseRuntime.stop() 会停掉保活，若此刻仍在服役应保持开启
        BackgroundKeepAlive.shared.start()

        if HelperLauncher.tipaHealthy(expectVersion: "") {
            failStreak = 0
            return
        }
        failStreak += 1
        guard failStreak >= failNeed else { return }
        guard now.timeIntervalSince(lastRecoverAt) >= recoverCooldownSec else { return }
        lastRecoverAt = now
        failStreak = 0

        AppRunLog.shared.append("服务守护：11019 连续无响应，交由服务管理器检查")
        _ = ServiceGateway.shared.start(automatic: true)
    }
}
