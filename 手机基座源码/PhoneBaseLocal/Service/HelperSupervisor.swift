import Foundation
import Darwin
import UIKit // mobile Helper 用 UIApplication.open；root 模式勿碰 UIApplication.shared

/// 仅在 Helper 进程运行：监视装后标记；投屏由本进程 BaseRuntime 常驻。
/// 装后 / 日常都不再拉主 UI 到前台（会把游戏挤掉）。
final class HelperSupervisor {
    static let shared = HelperSupervisor()

    private var queue: DispatchQueue?
    /// 父进程退出后稍等再拉起（覆盖安装落盘）
    private let updateInitialDelayUs: useconds_t = 3_000_000
    private let retryUs: useconds_t = 3_000_000
    private let windowSec: TimeInterval = 180
    /// 装后静默交接最多 3 个窗口
    private let maxPullWindows = 3

    func start() {
        guard ProcessRole.isHelper else { return }
        if queue != nil { return }
        let q = DispatchQueue(label: "cn.iosmirror.base.helper-supervisor")
        queue = q
        q.async { [weak self] in
            self?.runLoop()
        }
    }

    private func runLoop() {
        let parent = ProcessRole.parentPid
        var armed = false
        var pullWindows = 0
        var cullTicks = 0
        NSLog(
            "[HelperSupervisor] watch parent=%d marker=%d expect=%@",
            parent, UpdateMarker.exists ? 1 : 0, ProcessRole.expectVersion
        )
        while true {
            let shouldArm = UpdateMarker.exists
            if shouldArm && !armed {
                armed = true
                pullWindows = 0
                NSLog("[HelperSupervisor] marker → post-update (silent helper)")
            } else if !shouldArm && armed {
                armed = false
                pullWindows = 0
                NSLog("[HelperSupervisor] marker cleared → disarm")
            }
            let parentGone = parent > 1 && kill(parent, 0) != 0
            if armed && (parentGone || parent <= 1) {
                let expect = ProcessRole.expectVersion
                pullWindows += 1
                NSLog("[HelperSupervisor] silent helper window=%d expect=%@", pullWindows, expect)
                AppRunLog.shared.append("Supervisor 静默装后拉起 window=\(pullWindows) expect=\(expect)")
                usleep(updateInitialDelayUs)
                guard UpdateMarker.exists else {
                    armed = false
                    pullWindows = 0
                    continue
                }
                let ok = pullHelperSilentUntilReady(expectVersion: expect)
                if ok || pullWindows >= maxPullWindows {
                    UpdateMarker.clear()
                    armed = false
                    NSLog(
                        "[HelperSupervisor] silent done ok=%d windows=%d selfServe=%d",
                        ok ? 1 : 0, pullWindows, BaseRuntime.shared.isRunning ? 1 : 0
                    )
                    // 仅在已把听口交给新 Helper 时退出本进程；自己仍服役则留下
                    if ok, !BaseRuntime.shared.isRunning {
                        AppRunLog.shared.append("Supervisor 静默装后完成 · 本进程退出让新 Helper 服役")
                        usleep(300_000)
                        exit(0)
                    }
                    if ok {
                        AppRunLog.shared.append("Supervisor 静默装后完成 · 本 Helper 继续服役")
                    }
                } else {
                    NSLog("[HelperSupervisor] silent window failed, will retry")
                    usleep(retryUs)
                }
                continue
            }

            // 日常：勿拉主 UI；约每 10s 清兄弟僵尸（重复 spawn / 内存守卫会堆多只）
            cullTicks += 1
            if BaseRuntime.shared.isRunning, cullTicks >= 20 {
                cullTicks = 0
                HelperLauncher.cullSiblingHelpers()
            }
            usleep(500_000)
        }
    }

    /// 让出 11019 → spawn 新 Helper（新 tipa 二进制）→ 探活到 expect 版本。
    @discardableResult
    private func pullHelperSilentUntilReady(expectVersion: String) -> Bool {
        let probeExpect = (expectVersion.isEmpty || expectVersion == "pending") ? "" : expectVersion
        let deadline = Date().addingTimeInterval(windowSec)
        var n = 0
        while Date() < deadline {
            n += 1
            if HelperLauncher.tipaHealthy(expectVersion: probeExpect),
               !BaseRuntime.shared.isRunning
            {
                // 已有别的 Helper 在听且版本对
                NSLog("[HelperSupervisor] peer helper healthy after %d expect=%@", n, expectVersion)
                return true
            }
            releasePortIfNeeded()
            let spawned = HelperLauncher.ensureRunning(
                postUpdate: false,
                expectVersion: expectVersion.isEmpty ? "pending" : expectVersion
            )
            if spawned || HelperLauncher.tipaHealthy(expectVersion: probeExpect) {
                // ensureRunning 成功时可能是「自己仍占口被误判」；再确认听口方已是新版本且非本进程
                usleep(500_000)
                if HelperLauncher.tipaHealthy(expectVersion: probeExpect) {
                    if BaseRuntime.shared.isRunning {
                        // 本进程占口且版本已是 expect（原地已是新码极少见）→ 也算成功，但别 exit
                        NSLog("[HelperSupervisor] self still serving expect=%@", expectVersion)
                        return true
                    }
                    NSLog("[HelperSupervisor] new helper healthy after %d expect=%@", n, expectVersion)
                    return true
                }
            }
            NSLog("[HelperSupervisor] silent attempt %d", n)
            usleep(retryUs)
        }
        return HelperLauncher.tipaHealthy(expectVersion: probeExpect) && !BaseRuntime.shared.isRunning
    }

    private func releasePortIfNeeded() {
        guard BaseRuntime.shared.isRunning else { return }
        if Thread.isMainThread {
            BaseRuntime.shared.stop()
        } else {
            DispatchQueue.main.sync { BaseRuntime.shared.stop() }
        }
        usleep(250_000)
    }
}
