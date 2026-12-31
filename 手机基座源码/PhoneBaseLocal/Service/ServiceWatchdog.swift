import Foundation
import Darwin

/// 主 UI 进程内的后台服务守护。
///
/// Helper 消失后由仍在运行的主进程恢复。用户停服、更新及移交期间跳过。
final class ServiceWatchdog {
    static let shared = ServiceWatchdog()

    private let queue = DispatchQueue(label: "cn.iosmirror.base.service-watchdog")
    private var timer: DispatchSourceTimer?
    private var failStreak = 0
    private var lastRecoverAt: TimeInterval = -.infinity
    private var retryDelay: TimeInterval = 0

    /// 5s 一拍；单次探活超时 1.8s（HelperLauncher.tipaHealthy）
    private let tickSec: TimeInterval = 5
    /// 连续 2 次不可达才动手，避免探活抖动误杀健康的 Helper
    private let failNeed = 2
    private var recoveryPending = false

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
        let now = ProcessInfo.processInfo.systemUptime
        guard ServeIntent.shouldServe, !ServeIntent.userStoppedBefore else {
            recoveryPending = false
            retryDelay = 0
            failStreak = 0
            return
        }
        // 主 UI 保活兜底：BaseRuntime.stop() 会停掉保活，若此刻仍在服役应保持开启
        BackgroundKeepAlive.shared.start()

        guard !ServeIntent.handingOff, !UpdateMarker.exists else {
            failStreak = 0
            return
        }
        // ServiceGateway 的启动探活是唯一启动者。启动窗口内的 conn-refused
        // 属于正常过渡状态，不能被 watchdog 解释成监听失联并再次恢复。
        guard !ServiceGateway.shared.isStarting else {
            failStreak = 0
            return
        }
        if HelperLauncher.tipaHealthy(expectVersion: "") {
            if recoveryPending {
                AppRunLog.shared.append("服务守护：已恢复监听，耗时 \(Int(now - lastRecoverAt)) 秒")
                ServiceGateway.shared.refreshStatus()
                recoveryPending = false
            }
            retryDelay = 0
            failStreak = 0
            return
        }
        failStreak += 1
        // 进程仍在时保留二次确认；明确消失时可在本拍恢复。
        guard failStreak >= failNeed || (!BaseRuntime.shared.isRunning && !HelperLauncher.isHelperAlive()),
              now - lastRecoverAt >= retryDelay, !ServeIntent.handingOff else { return }
        let local = BaseRuntime.shared.isRunning
        guard !local || failStreak >= 3 else { return }
        if ServiceGateway.shared.start(automatic: true, recoverLocal: local) {
            lastRecoverAt = now
            retryDelay = min(60, max(10, retryDelay * 2))
            recoveryPending = true
            failStreak = 0
            AppRunLog.shared.append("服务守护：监听失联，尝试恢复，下次重试间隔 \(Int(retryDelay)) 秒")
        }
    }
}
