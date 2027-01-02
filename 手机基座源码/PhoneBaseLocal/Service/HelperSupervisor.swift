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
        let rootHelper = getuid() == 0
        NSLog(
            "[HelperSupervisor] watch parent=%d marker=%d expect=%@",
            parent, UpdateMarker.exists ? 1 : 0, ProcessRole.expectVersion
        )
        while true {
            autoreleasepool {
                // root Helper 只服务于一次装后交接。标记清除代表 mobile Helper
                // 已经接管 11019；root 进程必须退出，否则 mobile 侧无权清理它。
                if rootHelper && !UpdateMarker.exists {
                    AppRunLog.shared.append("Root Helper 交接完成，退出清理")
                    AppRunLog.shared.flush()
                    exit(0)
                }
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
                        return
                    }
                    let ok = pullHelperSilentUntilReady(expectVersion: expect)
                    if ok || pullWindows >= maxPullWindows {
                        NSLog(
                            "[HelperSupervisor] silent done ok=%d windows=%d selfServe=%d",
                            ok ? 1 : 0, pullWindows, BaseRuntime.shared.isRunning ? 1 : 0
                        )
                        if ok {
                            UpdateMarker.clear()
                            armed = false
                            goHomeAfterUpdate()
                            // 仅在已把听口交给新 Helper 时退出本进程；自己仍服役则留下
                            if !BaseRuntime.shared.isRunning {
                                AppRunLog.shared.append("Supervisor 静默装后完成 · 本进程退出让新 Helper 服役")
                                usleep(300_000)
                                exit(0)
                            }
                            AppRunLog.shared.append("Supervisor 静默装后完成 · 本 Helper 继续服役")
                        } else {
                            // 窗口耗尽：清标记防死循环，但必须保住 11019
                            ensureListeningAfterFailedHandoff()
                            UpdateMarker.clear()
                            armed = false
                            AppRunLog.shared.append("装后交班未达预期，已尝试保听口")
                        }
                    } else {
                        NSLog("[HelperSupervisor] silent window failed, will retry")
                        usleep(retryUs)
                    }
                    return
                }

                // 日常：勿拉主 UI。无装后标记时 5s 一拍（少碰文件/枚举）；有标记仍 0.5s
                cullTicks += 1
                if cullTicks >= (shouldArm ? 600 : 60), HelperLauncher.isHelperAlive() {
                    cullTicks = 0
                    HelperLauncher.cullSiblingHelpers()
                }
                usleep(shouldArm ? 500_000 : 5_000_000)
            }
        }
    }

    /// 让出 11019 → spawn 新 Helper（新 tipa 二进制）→ 探活到 expect 版本并听口。
    @discardableResult
    private func pullHelperSilentUntilReady(expectVersion: String) -> Bool {
        ServeIntent.set(true)
        let probeExpect = (expectVersion.isEmpty || expectVersion == "pending") ? "" : expectVersion
        // 无明确目标版本时先等一会，避免标记一写（父进程已不在）就立刻让出口
        if probeExpect.isEmpty {
            usleep(15_000_000)
        }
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
            // 磁盘尚未换到目标版本：安装中，保持当前听口
            if !probeExpect.isEmpty, !Self.onDiskVersionReady(expect: probeExpect) {
                NSLog("[HelperSupervisor] wait disk expect=%@ attempt=%d", expectVersion, n)
                usleep(retryUs)
                continue
            }
            // 磁盘已新但内存仍旧 → 下面让出口并 spawn 新二进制
            releasePortIfNeeded()
            // postUpdate=false + waitHealthy → FORCE_SERVE，装后必开 11019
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
            // root 交班失败时：若本进程已是 mobile，直接自己开服兜底
            if getuid() != 0, !BaseRuntime.shared.isRunning {
                let selfOk = BaseRuntime.shared.start(notifyStatus: true)
                if selfOk, HelperLauncher.tipaHealthy(expectVersion: probeExpect) {
                    NSLog("[HelperSupervisor] self-serve fallback after %d", n)
                    AppRunLog.shared.append("装后本 Helper 直接开服成功")
                    return true
                }
            }
            NSLog("[HelperSupervisor] silent attempt %d", n)
            usleep(retryUs)
        }
        return HelperLauncher.tipaHealthy(expectVersion: probeExpect)
    }

    private func releasePortIfNeeded() {
        guard BaseRuntime.shared.isRunning else { return }
        BaseRuntime.shared.stop()
        usleep(250_000)
    }

    /// 读磁盘 Info.plist（非进程内存）判断 tipa 是否已覆盖安装到 expect。
    private static func onDiskVersionReady(expect: String) -> Bool {
        let plistPath = Bundle.main.bundlePath + "/Info.plist"
        guard let dict = NSDictionary(contentsOfFile: plistPath) as? [String: Any],
              let ver = dict["CFBundleShortVersionString"] as? String,
              !ver.isEmpty
        else { return false }
        return TipaSelfUpdate.cmpVer(ver, expect) >= 0
    }

    /// 交班失败时至少恢复听口（版本可能仍旧，但电脑还能连）。
    private func ensureListeningAfterFailedHandoff() {
        ServeIntent.set(true)
        if HelperLauncher.tipaHealthy(expectVersion: "") { return }
        if getuid() != 0 {
            if !BaseRuntime.shared.isRunning {
                _ = BaseRuntime.shared.start(notifyStatus: true)
            }
            if HelperLauncher.tipaHealthy(expectVersion: "") { return }
        }
        _ = HelperLauncher.ensureRunning(postUpdate: false, expectVersion: "pending")
    }

    /// 装完常停在巨魔页；点一下 Home 回桌面（不强开基座 UI）。
    private func goHomeAfterUpdate() {
        guard let hid = IOHIDTouchInjector.makeIfPossible() else {
            AppRunLog.shared.append("装后回桌面失败：无 IOHID")
            return
        }
        hid.pressHome()
        // pressHome 走 keyQueue；给创建 client + 脉冲留余量再可能 exit
        usleep(250_000)
        AppRunLog.shared.append("装后已发 Home → 回桌面")
    }
}

