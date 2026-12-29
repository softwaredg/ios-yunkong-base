import Foundation
import UIKit

/// 主 UI 侧服务门面：对齐样板 — Helper 常驻听 11019；主进程仅兜底。
final class ServiceGateway {
    static let shared = ServiceGateway()

    let port: UInt16 = 11019
    var onStatus: ((String) -> Void)?

    private var cachedRunning = false
    private var usingInProcess = false
    private var userStopped = false
    private var epoch: UInt64 = 0
    private let lock = NSLock()
    private let operations = DispatchQueue(label: "phonebase.service.operations", qos: .userInitiated)
    private var stopping = false

    enum State: String {
        case helper = "运行中 · Helper"
        case local = "运行中 · 主程序"
        case starting = "启动中"
        case stopping = "停止中"
        case stopped = "已停止"
        case unavailable = "服务无响应"
    }

    var state: State {
        lock.lock()
        defer { lock.unlock() }
        if stopping { return .stopping }
        if userStopped { return .stopped }
        if cachedRunning { return usingInProcess ? .local : .helper }
        if startInFlight { return .starting }
        return ServeIntent.shouldServe ? .unavailable : .stopped
    }
    /// 防止连点/冷启动重叠 start 把 epoch 顶掉后无人兜底
    private var startInFlight = false

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cachedRunning
    }

    /// 启动流程尚未完成时，watchdog 不得并发发起第二次恢复。
    var isStarting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return startInFlight
    }

    var isInProcess: Bool {
        lock.lock()
        defer { lock.unlock() }
        return usingInProcess
    }

    private init() {}

    private static func helperServing() -> Bool {
        // 主进程若自己占口，不能把本机探活当成 Helper
        if BaseRuntime.shared.isRunning { return false }
        return HelperLauncher.isHelperAlive() && HelperLauncher.tipaHealthy(expectVersion: "")
    }

    func refreshStatus(completion: (() -> Void)? = nil) {
        let apply: () -> Void = { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?() }
                return
            }
            self.lock.lock()
            let probeEpoch = self.epoch
            self.lock.unlock()
            let helperOk = Self.helperServing()
            let localOk = BaseRuntime.shared.isRunning
            self.lock.lock()
            guard probeEpoch == self.epoch, !self.startInFlight else {
                self.lock.unlock()
                DispatchQueue.main.async { completion?() }
                return
            }
            if self.userStopped {
                self.cachedRunning = false
            } else {
                self.cachedRunning = helperOk || localOk
                if helperOk {
                    self.usingInProcess = false
                } else if localOk {
                    self.usingInProcess = true
                } else {
                    self.usingInProcess = false
                }
            }
            self.lock.unlock()
            DispatchQueue.main.async { completion?() }
        }
        if Thread.isMainThread {
            DispatchQueue.global(qos: .utility).async(execute: apply)
        } else {
            apply()
        }
    }

    func startIfNeededOnLaunch() {
        lock.lock()
        let stopped = userStopped
        lock.unlock()
        // 用户点过停止（flag 已清）则冷启动不自动开服；首次无 flag 仍开服
        if stopped { return }
        if !ServeIntent.shouldServe {
            // 无 flag：可能是首次，或用户停过。用「停过」哨兵文件区分。
            if ServeIntent.userStoppedBefore {
                return
            }
        }
        _ = start(automatic: true, initial: true)
    }

    @discardableResult
    func start(automatic: Bool = false, initial: Bool = false, recoverLocal: Bool = false) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !stopping else { return false }
        if automatic {
            guard !ServeIntent.handingOff, !ServeIntent.userStoppedBefore else { return false }
            guard !userStopped, ServeIntent.shouldServe || (initial && !ServeIntent.userStoppedBefore) else { return false }
            // 已在本进程投屏时，不因一次探活超时拆掉现有连接。
            if BaseRuntime.shared.isRunning && !recoverLocal { return true }
        }
        if startInFlight { return true }
        userStopped = false
        ServeIntent.set(true)
        startInFlight = true
        epoch &+= 1
        let myEpoch = epoch
        DispatchQueue.main.async { [weak self] in
            self?.onStatus?("正在启动服务…")
        }
        operations.async { [weak self] in
            guard let self else { return }
            // 多次探活失败后的本机恢复必须再确认，避免重启已自行恢复的服务。
            if !recoverLocal || !HelperLauncher.tipaHealthy(expectVersion: "") {
                _ = self.startBlocking(epoch: myEpoch)
            }
            self.lock.lock()
            if self.epoch == myEpoch {
                self.startInFlight = false
            }
            self.lock.unlock()
            self.refreshStatus()
        }
        return true
    }

    @discardableResult
    private func startBlocking(epoch myEpoch: UInt64) -> Bool {
        if isStale(myEpoch) || ServeIntent.handingOff { return false }

        // 主进程让出口，交给 Helper 常驻听 11019
        if BaseRuntime.shared.isRunning {
            AppRunLog.shared.append("开服：主进程让出口给 Helper")
            // start/stop 已可在后台跑；勿 main.sync 把清端口拖上主线程
            BaseRuntime.shared.stop()
            usleep(200_000)
        }
        if isStale(myEpoch) { return false }

        DispatchQueue.main.async { [weak self] in
            self?.onStatus?("正在拉起 Helper 服务…")
        }
        let helperOk = HelperLauncher.ensureRunning()
        if isStale(myEpoch) { return false }

        // UIKit/helper 冷启动可能跨过一次后台切换；必须把“已 spawn”与“已监听”分开，
        // 给 /api/info 足够时间成功，避免 watchdog 在启动窗口内再次 stop/start。
        let deadline = Date().addingTimeInterval(15)
        var healthy = Self.helperServing()
        while !healthy && Date() < deadline {
            if isStale(myEpoch) { return false }
            if !helperOk, !HelperLauncher.isHelperAlive() { break }
            usleep(300_000)
            healthy = Self.helperServing()
        }

        // ensure 失败但 Helper 进程仍在：再给短窗，确认死透再兜底
        if !healthy, HelperLauncher.isHelperAlive() {
            AppRunLog.shared.append("Helper 仍存活，延长探活 3s")
            let extra = Date().addingTimeInterval(3)
            while !healthy && Date() < extra {
                if isStale(myEpoch) { return false }
                usleep(300_000)
                healthy = Self.helperServing()
            }
        }

        if healthy {
            return commitHelperReady(epoch: myEpoch)
        }

        if isStale(myEpoch) { return false }

        AppRunLog.shared.append(
            "Helper 未就绪（spawn=\(helperOk ? "ok" : "fail") alive=\(HelperLauncher.isHelperAlive() ? 1 : 0)），主进程兜底开服"
        )
        HelperLauncher.terminateHelper()
        usleep(150_000)
        if isStale(myEpoch) { return false }

        if commitInProcessFallback(epoch: myEpoch) {
            // Helper 刚失败：勿自动交回（会停掉已通的主进程听口，造成投屏中断）
            return true
        }

        let status = "启动失败：无法监听 \(port)"
        AppRunLog.shared.append("启动失败：Helper 与主进程均未就绪")
        DispatchQueue.main.async { [weak self] in self?.onStatus?(status) }
        return false
    }

    private func commitHelperReady(epoch myEpoch: UInt64) -> Bool {
        lock.lock()
        if userStopped || epoch != myEpoch {
            lock.unlock()
            return false
        }
        cachedRunning = true
        usingInProcess = false
        lock.unlock()
        let status = "服务已启动（Helper）· 本机:\(port)"
        AppRunLog.shared.append("用户启动服务 → Helper 就绪（常驻）")
        DispatchQueue.main.async { [weak self] in self?.onStatus?(status) }
        return true
    }

    /// 仅 Helper 起不来时兜底；会清 Helper 并由主进程占口。
    @discardableResult
    private func commitInProcessFallback(epoch myEpoch: UInt64) -> Bool {
        if HelperLauncher.isHelperAlive() {
            HelperLauncher.terminateHelper()
            usleep(150_000)
        }
        if isStale(myEpoch) { return false }

        let localOk = BaseRuntime.shared.start(notifyStatus: true)

        lock.lock()
        if userStopped || epoch != myEpoch {
            lock.unlock()
            if localOk {
                BaseRuntime.shared.stop()
            }
            return false
        }
        cachedRunning = localOk
        usingInProcess = localOk
        lock.unlock()

        if localOk {
            AppRunLog.shared.append("主进程 BaseRuntime 兜底已启动")
            DispatchQueue.main.async { [weak self] in
                self?.onStatus?("服务已启动（主进程兜底）· 本机:\(self?.port ?? 11019)")
            }
        }
        return localOk
    }

    private func isStale(_ myEpoch: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return userStopped || epoch != myEpoch
    }

    func stop() {
        lock.lock()
        guard !stopping else { lock.unlock(); return }
        stopping = true
        AppRunLog.shared.append("用户停止服务")
        ServeIntent.set(false)
        let stopEpoch: UInt64
        userStopped = true
        epoch &+= 1
        stopEpoch = epoch
        cachedRunning = false
        usingInProcess = false
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.onStatus?("正在停止服务…")
        }
        let work = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let mine = self.userStopped && self.epoch == stopEpoch
            self.lock.unlock()
            guard mine else { return }

            HelperLauncher.terminateHelper()
            if BaseRuntime.shared.isRunning {
                BaseRuntime.shared.stop()
            }
            DispatchQueue.main.async {
                self.lock.lock()
                let still = self.userStopped && self.epoch == stopEpoch
                if still { self.stopping = false }
                self.lock.unlock()
                if still { self.onStatus?("服务已停止") }
            }
        }
        operations.async(execute: work)
    }
}
