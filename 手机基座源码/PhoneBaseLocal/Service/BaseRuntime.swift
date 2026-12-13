import Foundation
import UIKit
import Darwin

/// 非商业本地基座运行时：HTTP + /video + /control，licenseRequired=false
final class BaseRuntime {
    static let shared = BaseRuntime()

    let port: UInt16 = 11019
    /// 官方 USB usbmux Connect 目标端口（phonebase-usb-v1）
    let usbPort: UInt16 = 11021
    private(set) var isRunning = false
    var onStatus: ((String) -> Void)?

    private let server: LocalHTTPServer
    private let usbServer: LocalHTTPServer
    private let publisher: FramePublisher
    private let controlHub: ControlHub
    private let capture: DisplayCapture
    private let injector: TouchInjector
    private var geometryRevision = 1
    /// 缓存屏幕尺寸 / 名称，避免 HTTP 线程碰 UIKit
    private let screenWidth: Int
    private let screenHeight: Int
    private let cachedName: String
    private let cachedDeviceId: String
    private let hidReady: Bool
    private let encodeW: Int
    private let encodeH: Int
    private var orientationObserver: NSObjectProtocol?
    private var orientationPoll: DispatchSourceTimer?
    private var lastPublishedOrientation = 1
    /// 探活会狂 accept：运行日志按 key 强节流；日常 HTTP 探测不再逐条记
    private var lastConnLogAt: [String: Date] = [:]
    private let connLogMinInterval: TimeInterval = 120
    /// ≥800MB 一票否决：直接硬退（清内存不再走软续服连击）
    private let memVetoBytes: UInt64 = 800 * 1024 * 1024
    private var memMetricsTimer: DispatchSourceTimer?
    private var lastMemMetricsAt: Date?
    /// 内存清理 / soft / mem 日志：离开主线程，避免 tipa UI 点不动
    private let memWorkQueue: DispatchQueue = {
        let q = DispatchQueue(label: "phonebase.mem", qos: .utility)
        q.setSpecific(key: BaseRuntime.memQueueKey, value: 1)
        return q
    }()
    private static let memQueueKey = DispatchSpecificKey<UInt8>()
    /// 启动 / soft 后的 footprint 基线；慢爬超阈值则硬交班
    private var memBaselineFootprint: UInt64 = 0
    private var lastMemCreepSoftAt: Date?
    /// softRestart（硬退失败兜底 / 控制软重启）回收失败连击 → 再硬退
    private var memCreepSoftFailStreak = 0
    private let memSoftReclaimMinDrop: UInt64 = 2 * 1024 * 1024
    private let memCreepSoftFailBeforeHard = 2
    /// 有观众时慢爬阈值 → 硬交班（相对本场开播基线）
    private let memCreepDeltaBytes: UInt64 = 24 * 1024 * 1024
    /// 空闲 clients=0：停采后重定基线，再爬 4MB 硬交班（约 27KB/min → ~2.5h）
    private let memCreepIdleDeltaBytes: UInt64 = 4 * 1024 * 1024
    private let memCreepMinInterval: TimeInterval = 30 * 60
    /// 0→有观众 / 有观众→0 后各重定一次基线，避免 delta 从开机值虚高
    private var memBaselineAwaitIdleRebase = false
    private var memBaselineAwaitLiveRebase = false
    private var lastIdleOrientationPollAt: Date?

    private init() {
        let size = DeviceIdentity.screenSize()
        screenWidth = size.width
        screenHeight = size.height
        cachedName = DeviceIdentity.displayName
        cachedDeviceId = DeviceIdentity.deviceId
        // CARenderServer 按 IOSurface 像素画；尺寸必须=竖屏物理像素（见 DeviceIdentity.screenSize）
        encodeW = size.width
        encodeH = size.height
        publisher = FramePublisher(width: encodeW, height: encodeH)
        let inj = TouchInjectors.best()
        injector = inj
        hidReady = (inj as? IOHIDTouchInjector)?.isAvailable == true
        controlHub = ControlHub(
            deviceId: cachedDeviceId,
            width: encodeW,
            height: encodeH,
            revision: geometryRevision,
            injector: inj,
            textAvailable: hidReady,
            keyboardAvailable: hidReady
        )
        capture = DisplayCapture(width: encodeW, height: encodeH)
        server = LocalHTTPServer(port: port)
        server.bonjourName = cachedName
        server.bonjourTXT = [
            "protocol": "lan-phonebase",
            "version": "1.0",
            "deviceId": cachedDeviceId,
            "port": String(port),
        ]
        // Bonjour/mDNS 在部分机型上空闲也会顶 phys_footprint；LAN 已有 IP:11019
        server.advertiseBonjour = false
        usbServer = LocalHTTPServer(port: usbPort)
        usbServer.advertiseBonjour = false

        let wire: (LocalHTTPServer) -> Void = { [weak self] srv in
            guard let self else { return }
            let listenPort = srv === self.usbServer ? self.usbPort : self.port
            srv.onInfo = { [weak self] in self?.infoJSON(listenPort: listenPort) ?? Data() }
            srv.onHealth = { [weak self] in
                let n = (self?.server.acceptCount ?? 0) + (self?.usbServer.acceptCount ?? 0)
                return Data("{\"ok\":true,\"protocol\":\"lan-phonebase\",\"version\":\"1.0\",\"accept\":\(n)}".utf8)
            }
            srv.onAccepted = { [weak self] count, ip in
                guard let self else { return }
                PcAgentPeers.note(ip)
                let tag = listenPort == self.usbPort ? "USB" : "LAN"
                // 探活/info 也会 accept：只刷新顶栏，不写运行日志（避免刷屏）
                self.onStatus?("有连接 #\(count) \(tag)")
            }
            srv.onVideoConnect = { [weak self] session, query in
                guard let self else { return }
                let tag = listenPort == self.usbPort ? "USB" : "LAN"
                let profile = VideoStreamProfile.from(query: query, defaults: VideoSettingsStore.shared.defaults)
                // wall 走 query.profile，不是 preview=1（PC 直连墙从不带 preview）
                let kind = profile.isWall ? "墙预览" : "大窗"
                self.appendConnLogThrottled("视频通道 \(kind) · \(tag)", key: "video|\(tag)|\(kind)")
                self.publisher.attach(session, profile: profile)
            }
            srv.onControlConnect = { [weak self] session in
                guard let self else { return }
                let tag = listenPort == self.usbPort ? "USB" : "LAN"
                self.appendConnLogThrottled("控制通道已连接 · \(tag)", key: "control|\(tag)")
                self.controlHub.attach(session)
            }
            srv.onControlAPI = { [weak self] path, query in
                self?.handleControlAPI(path: path, query: query) ?? Data(#"{"ok":false}"#.utf8)
            }
            srv.onVideoSettings = { [weak self] method, query, body in
                self?.handleVideoSettings(method: method, query: query, body: body)
                    ?? Data(#"{"ok":false}"#.utf8)
            }
            srv.onClipboardText = {
                let text = UIPasteboard.general.string ?? ""
                if text.utf8.count > 256_000 {
                    return Data(#"{"ok":false,"error":"CLIPBOARD_TOO_LARGE"}"#.utf8)
                }
                let body: [String: Any] = ["ok": true, "text": text]
                return (try? JSONSerialization.data(withJSONObject: body))
                    ?? Data(#"{"ok":false,"error":"CLIPBOARD_UNAVAILABLE"}"#.utf8)
            }
            srv.onRunLog = { [weak self] method, path in
                self?.handleRunLog(method: method, path: path)
                    ?? Data(#"{"ok":false,"error":"no-handler"}"#.utf8)
            }
        }
        wire(server)
        wire(usbServer)
        memWorkQueue.setSpecific(key: Self.memQueueKey, value: 1)

        publisher.onTimestampUs = { [weak self] ts in
            self?.controlHub.latestFrameTimestampUs = ts
        }
        capture.onPixelBuffer = { [weak self] buffer, pts in
            self?.publisher.encode(buffer: buffer, presentationTime: pts)
        }

        MemoryGuard.shared.onTrim = { [weak self] bytes in
            self?.memWorkQueue.async { self?.handleMemoryTrim(bytes: bytes) }
        }
        MemoryGuard.shared.onOverLimit = { [weak self] bytes in
            self?.memWorkQueue.async { self?.handleMemoryHard(bytes: bytes) }
        }
        MemoryGuard.shared.onRecovered = { [weak self] in
            self?.memWorkQueue.async {
                VideoSettingsStore.shared.setPressureTrimmed(false)
                self?.syncCaptureRateFromSettings()
                self?.publisher.applyDefaultsFromSettings()
                self?.notify("内存护栏恢复 · 允许升画质")
            }
        }
        // 护栏只在本进程听口时开；交回 Helper 后主进程若不停会误杀后台 UI（一夜两轮硬重启）
        publisher.onVideoClientsChanged = { [weak self] n in
            self?.syncCaptureToClientCount(n)
        }
        syncCaptureRateFromSettings()
        startMemMetricsTimer()
        // FBSOrientationObserver 延到真正读朝向时再 bootstrap
    }

    /// 长连诊断：clients/lanes/footprint，便于确认泄漏是否收敛
    private func startMemMetricsTimer() {
        if memMetricsTimer != nil { return }
        let t = DispatchSource.makeTimerSource(queue: memWorkQueue)
        t.schedule(deadline: .now() + 60, repeating: 60)
        t.setEventHandler { [weak self] in self?.logMemMetricsIfDue() }
        t.resume()
        memMetricsTimer = t
    }

    private func refreshMemBaseline() {
        memBaselineFootprint = MemoryGuard.physFootprint()
    }

    private func logMemMetricsIfDue() {
        guard isRunning else { return }
        let now = Date()
        if let last = lastMemMetricsAt, now.timeIntervalSince(last) < 60 { return }
        lastMemMetricsAt = now
        let counts = publisher.sessionCounts
        var fp = MemoryGuard.physFootprint()
        if memBaselineFootprint == 0 {
            memBaselineFootprint = fp
        }
        // 空闲：必须停采 + 拆池 / 清积压 / 停 VT（防抖漏停时分钟级兜底）
        // 动作前再读 clients，避免快照过期误停刚连上的观众
        // 勿每分钟 malloc_zone_pressure_relief：实测与 idle ~160KB/min 爬升同在，先拿掉验证
        let idleNow = publisher.sessionCounts.clients <= 0
        if idleNow {
            if capture.isActive {
                capture.stop(releasePool: true)
                setStreamingActive(false)
                AppRunLog.shared.append("空闲兜底 · 强制停采集")
                PixelBufferScaler.releasePools()
            }
            publisher.discardPendingFrames()
            publisher.releaseEncodersIdle()
            fp = MemoryGuard.physFootprint()
            if memBaselineAwaitIdleRebase {
                memBaselineFootprint = fp
                memBaselineAwaitIdleRebase = false
                AppRunLog.shared.append("mem · idle-rebase footprint=\(fp)")
            }
        } else if memBaselineAwaitLiveRebase {
            memBaselineFootprint = fp
            memBaselineAwaitLiveRebase = false
            AppRunLog.shared.append("mem · live-rebase footprint=\(fp)")
        }
        let delta = fp > memBaselineFootprint ? fp - memBaselineFootprint : 0
        let capOn = capture.isActive
        AppRunLog.shared.append(
            "mem · footprint=\(fp) delta=\(delta) baseline=\(memBaselineFootprint) clients=\(counts.clients) lanes=\(counts.lanes) capture=\(capOn ? "on" : "off") poolBusy=\(capture.poolBusySkips)"
        )
        // 空闲 4MB / 有观众 24MB（相对 rebase 后基线）→ 硬交班换进程
        let clientsNow = publisher.sessionCounts.clients
        let creepLimit = clientsNow <= 0 ? memCreepIdleDeltaBytes : memCreepDeltaBytes
        if delta >= creepLimit {
            let cooled: Bool
            if let last = lastMemCreepSoftAt {
                cooled = now.timeIntervalSince(last) >= memCreepMinInterval
            } else {
                cooled = true
            }
            if cooled {
                lastMemCreepSoftAt = now
                let clientsFinal = publisher.sessionCounts.clients
                let why = clientsFinal <= 0 ? "mem-creep-idle" : "mem-creep-live"
                AppRunLog.shared.append(
                    "mem-creep · hardExit(\(clientsFinal <= 0 ? "idle" : "live")) delta=\(delta) footprint=\(fp) baseline=\(memBaselineFootprint) clients=\(clientsFinal)"
                )
                hardExitForMemory(bytes: fp, reason: why)
            }
        }
    }

    /// 样板 trimmedForPressure：只压有效档一次，不刷 soft 日志。
    private func handleMemoryTrim(bytes: UInt64) {
        let already = VideoSettingsStore.shared.isPressureTrimmed
        VideoSettingsStore.shared.setPressureTrimmed(true)
        MemoryGuard.shared.setTrimmedForPressure(true)
        publisher.applyDefaultsFromSettings()
        syncCaptureRateFromSettings()
        if already {
            return
        }
        notify("内存偏高 · 已压画质(有效档) 30fps/3Mbps/720 footprint=\(bytes)")
        releaseUnusedMemory(reason: "trim")
    }

    /// 对齐样板 releaseUnusedMemory：拆池、清编码器积压、向 malloc 施压。
    private func releaseUnusedMemory(reason: String) {
        capture.stop(releasePool: true)
        capture.releasePixelBufferPool()
        publisher.discardPendingFrames()
        PixelBufferScaler.releasePools()
        // 无观众只拆 VT；有观众才 recycle（否则 ensureLane 空转车道）
        if publisher.sessionCounts.clients > 0 {
            publisher.recycleEncoder(reason: "releaseUnused-\(reason)")
        } else {
            publisher.releaseEncodersIdle()
        }
        malloc_zone_pressure_relief(nil, 0)
        URLCache.shared.removeAllCachedResponses()
        notify("releaseUnusedMemory · \(reason) footprint=\(MemoryGuard.physFootprint())")
        // 无观众不采：避免 trim 后又把空转采集拉起来
        if isRunning, publisher.sessionCounts.clients > 0 {
            syncCaptureRateFromSettings()
            capture.start()
            setStreamingActive(true)
            capture.requestForceFrame()
            publisher.requestKeyframe()
        }
    }

    /// 客户端闪断时别立刻停采（否则墙每秒启停 → 黑闪 + 日志刷屏 + 内存毛刺）
    private var idleCaptureWork: DispatchWorkItem?

    private func syncCaptureToClientCount(_ n: Int) {
        guard isRunning else { return }
        idleCaptureWork?.cancel()
        idleCaptureWork = nil
        if n <= 0 {
            memBaselineAwaitIdleRebase = true
            memBaselineAwaitLiveRebase = false
            // 无视频：整段朝向监视都关（含 beginGenerating）
            DispatchQueue.main.async { [weak self] in self?.stopOrientationWatch() }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isRunning else { return }
                guard self.publisher.sessionCounts.clients <= 0 else { return }
                let wasActive = self.capture.isActive
                if wasActive {
                    self.capture.stop(releasePool: true)
                } else {
                    self.capture.releasePixelBufferPool()
                }
                self.publisher.discardPendingFrames()
                self.publisher.releaseEncodersIdle()
                PixelBufferScaler.releasePools()
                malloc_zone_pressure_relief(nil, 0)
                self.setStreamingActive(false)
                // 停采后再定基线，后续空闲慢爬按「场后」计，不背开机残留
                self.refreshMemBaseline()
                self.memBaselineAwaitIdleRebase = false
                if wasActive {
                    AppRunLog.shared.append(
                        "无视频客户端 · 已停采集 · idle-rebase=\(self.memBaselineFootprint)"
                    )
                }
            }
            idleCaptureWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
            return
        }
        memBaselineAwaitLiveRebase = true
        memBaselineAwaitIdleRebase = false
        DispatchQueue.main.async { [weak self] in self?.startOrientationWatch() }
        if !capture.isActive {
            syncCaptureRateFromSettings()
            capture.start()
            setStreamingActive(true)
            capture.requestForceFrame()
            publisher.requestKeyframe()
        }
    }

    private func syncCaptureRateFromSettings() {
        // 采集固定 60Hz；各路编码在 FramePublisher 按 lane.frameRate 对 60 抽帧。
        // 若采集也跟 settings 限到 30，再 stride=60/30，大窗会变成约 15fps（实测 ~12）。
        capture.setTargetFrameRate(60)
    }

    private var trimmedForPressure: Bool {
        MemoryGuard.shared.trimmedForPressure || VideoSettingsStore.shared.isPressureTrimmed
    }

    private func isEncodeUpgrade(_ next: VideoStreamProfile, from cur: VideoStreamProfile) -> Bool {
        if next.bitrateBps > cur.bitrateBps { return true }
        if next.frameRate > cur.frameRate { return true }
        if cur.maxDimension > 0, next.maxDimension == 0 { return true }
        if cur.maxDimension > 0, next.maxDimension > cur.maxDimension { return true }
        return false
    }

    private func hardExitForMemory(bytes: UInt64, reason: String) {
        MemoryGuard.shared.markRestarting()
        notify(
            "内存仍高 · 硬重启并由看门狗拉起 footprint=\(bytes) reason=\(reason)"
        )
        MemoryGuard.shared.noteRestart(reason: reason)
        // 对齐样板 scheduleRestart → 听口完成再 shutdownWithCode：
        // 必须等 Helper 真正听 11019 再 exit；失败则清掉僵 Helper，主进程续服（勿盲退留空窗）。
        let handed = ProcessWatchdog.spawnDeferredRelaunch(delayMs: 800, waitHealthy: true)
        if handed {
            AppRunLog.shared.append(
                "硬重启移交成功 · Helper 已听 11019 · 主进程退出 reason=\(reason) footprint=\(bytes)"
            )
            AppRunLog.shared.flush()
            exit(0)
        }
        let tipaOk = HelperLauncher.tipaHealthy(expectVersion: "")
        AppRunLog.shared.append(
            "硬重启移交失败 · 主进程软恢复续服 reason=\(reason) footprint=\(bytes) tipaHealthy=\(tipaOk ? 1 : 0)"
        )
        AppRunLog.shared.flush()
        HelperLauncher.terminateHelper()
        usleep(200_000)
        MemoryGuard.shared.markWaitingIdle()
        // 硬交班失败才软续服保活（不指望它清内存）
        if isRunning {
            _ = softRestart(reason: "memory-guard-hard-fallback", note: false)
        } else {
            let ok = start(notifyStatus: true)
            notify(ok ? "硬重启回退 · 主进程已续服" : "硬重启回退失败 · 请手动打开基座")
        }
    }

    /// 硬阈：先压画质 trim 一次；仍超限或 ≥800MB → 直接硬交班（软重启清不掉台阶内存）。
    private func handleMemoryHard(bytes: UInt64) {
        if !VideoSettingsStore.shared.isPressureTrimmed {
            handleMemoryTrim(bytes: bytes)
        }
        if bytes >= memVetoBytes {
            hardExitForMemory(bytes: bytes, reason: "memory-guard-veto-800")
            return
        }
        if injector.controlInputPending {
            MemoryGuard.shared.markWaitingIdle()
            return
        }
        releaseUnusedMemory(reason: "memory-guard")
        let after = MemoryGuard.physFootprint()
        if after >= memVetoBytes {
            hardExitForMemory(bytes: after, reason: "memory-guard-veto-800")
            return
        }
        if after < MemoryGuard.shared.memoryLimitBytes {
            notify("内存回落 · memory-guard · footprint=\(bytes)→\(after)")
            logMemMetricsIfDue()
            return
        }
        // 拆池后仍超硬阈：直接硬退换进程（不再 soft 连击拖延）
        hardExitForMemory(bytes: after, reason: "memory-guard-hard")
    }

    private func handleRunLog(method: String, path: String) -> Data {
        if method == "POST", path == "/api/run-log/clear" {
            AppRunLog.shared.clear()
            return jsonOK(["cleared": true])
        }
        if method == "GET", path == "/api/run-log" {
            let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
            return jsonOK([
                "version": ver,
                "text": AppRunLog.shared.snapshot(),
            ])
        }
        return Data(#"{"ok":false,"error":"not-found"}"#.utf8)
    }

    private func handleVideoSettings(method: String, query: [String: String], body: Data?) -> Data {
        if method == "GET", query.isEmpty, body == nil || body?.isEmpty == true {
            return jsonOK(VideoSettingsStore.shared.status)
        }
        var patch: [String: Any] = [:]
        if let body, !body.isEmpty,
           let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        {
            patch = obj
        }
        for (k, v) in query { patch[k] = v }
        let cur = VideoSettingsStore.shared.requested
        let next = VideoStreamProfile.from(json: patch, current: cur)
        let underPressure =
            trimmedForPressure
            || MemoryGuard.physFootprint() >= MemoryGuard.shared.trimThresholdBytes
        if underPressure, isEncodeUpgrade(next, from: cur) {
            let fp = MemoryGuard.physFootprint()
            notify(
                "拒绝升画质 · 内存护栏中 footprint=\(fp) want=\(next.frameRate)fps/\(next.bitrateBps / 1000)kbps"
            )
            var out = VideoSettingsStore.shared.status
            out["ok"] = false
            out["rejected"] = true
            out["reason"] = "memory-guard"
            out["footprint"] = fp
            return (try? JSONSerialization.data(withJSONObject: out)) ?? Data(#"{"ok":false}"#.utf8)
        }
        let prev = VideoSettingsStore.shared.defaults
        let applied = VideoSettingsStore.shared.apply(next)
        let unchanged =
            applied.frameRate == prev.frameRate
            && applied.bitrateBps == prev.bitrateBps
            && applied.maxDimension == prev.maxDimension
        if !unchanged {
            DispatchQueue.main.async { [weak self] in
                self?.publisher.applyDefaultsFromSettings()
                self?.syncCaptureRateFromSettings()
                self?.notify("画质已更新 · \(applied.frameRate)fps · \(applied.bitrateBps / 1000)kbps")
            }
        }
        var out = VideoSettingsStore.shared.status
        out["ok"] = true
        out["unchanged"] = unchanged
        return (try? JSONSerialization.data(withJSONObject: out)) ?? Data(#"{"ok":true}"#.utf8)
    }

    /// 对齐官方 soft restart：拆池 + 重建 capture/encoder，WS 不断。
    /// 仅 footprint 明显下降才 refreshMemBaseline；连续回收失败 → hardExit。
    @discardableResult
    func softRestart(reason: String, detail: String? = nil, note: Bool = true) -> Bool {
        let run: () -> Bool = { [weak self] in
            guard let self else { return false }
            if note {
                MemoryGuard.shared.noteRestart(reason: reason)
            }
            guard self.isRunning else {
                let ok = self.start(notifyStatus: true)
                self.notify("重启(\(reason)) → \(ok ? "已启动" : "失败")")
                return ok
            }
            let before = MemoryGuard.physFootprint()
            self.releaseUnusedMemory(reason: reason)
            let after = MemoryGuard.physFootprint()
            let dropped = before > after ? before - after : 0
            let reclaimed =
                dropped >= self.memSoftReclaimMinDrop
                || after + self.memCreepIdleDeltaBytes / 2 <= max(self.memBaselineFootprint, 1)
            if reclaimed {
                self.memCreepSoftFailStreak = 0
                // 只允许基线下降或持平，禁止「假回收」把基线抬到高水位
                let next = MemoryGuard.physFootprint()
                if self.memBaselineFootprint == 0 || next <= self.memBaselineFootprint {
                    self.memBaselineFootprint = next
                }
                var msg = "已重启 · \(reason)"
                if let detail, !detail.isEmpty { msg += " · \(detail)" }
                msg += " · drop=\(dropped)"
                self.notify(msg)
                return true
            }
            self.memCreepSoftFailStreak += 1
            AppRunLog.shared.append(
                "softRestart 回收不足 · \(reason) before=\(before) after=\(after) drop=\(dropped) streak=\(self.memCreepSoftFailStreak)"
            )
            // 硬交班失败兜底的 soft 不得再 escalate hard，避免 hard↔soft 递归
            if reason != "memory-guard-hard-fallback",
               self.memCreepSoftFailStreak >= self.memCreepSoftFailBeforeHard {
                self.hardExitForMemory(bytes: after, reason: "mem-creep-soft-fail")
                return false
            }
            var msg = "已重启 · \(reason)（回收不足未改基线）"
            if let detail, !detail.isEmpty { msg += " · \(detail)" }
            self.notify(msg)
            return true
        }
        // 已在 mem 队列则同步跑；在主线程则改异步，避免 mem↔main 互相 sync 死锁
        if DispatchQueue.getSpecific(key: Self.memQueueKey) != nil || !Thread.isMainThread {
            return run()
        }
        memWorkQueue.async { _ = run() }
        return true
    }

    private func handleControlAPI(path: String, query: [String: String]) -> Data {
        switch path {
        case "/api/control/stop":
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.stop() }
            return jsonOK(["action": "stop"])
        case "/api/control/restart":
            // hard=1 → 先把服务交给 Helper，确认听口后再 exit；失败则软恢复。
            if query["hard"] == "1" || query["mode"] == "hard" {
                MemoryGuard.shared.markRestarting()
                MemoryGuard.shared.noteRestart(reason: "control-hard")
                let handed = ProcessWatchdog.spawnDeferredRelaunch(delayMs: 800, waitHealthy: true)
                if handed {
                    AppRunLog.shared.append("control-hard：Helper 已听口，主进程即将退出")
                    AppRunLog.shared.flush()
                    DispatchQueue.main.async { exit(0) }
                    return jsonOK(["action": "restart", "mode": "hard", "handedOff": true])
                }
                AppRunLog.shared.append("control-hard：Helper 未就绪，改为软重启")
                HelperLauncher.terminateHelper()
                usleep(200_000)
                MemoryGuard.shared.markWaitingIdle()
                memWorkQueue.async { [weak self] in
                    _ = self?.softRestart(reason: "control-hard-fallback")
                }
                return jsonOK(["action": "restart", "mode": "soft", "handedOff": false])
            }
            memWorkQueue.async { [weak self] in
                _ = self?.softRestart(reason: "control")
            }
            return jsonOK(["action": "restart", "mode": "soft"])
        case "/api/control/memory-guard":
            if let raw = query["enabled"] {
                let on = raw == "1" || raw.lowercased() == "true" || raw.lowercased() == "yes"
                MemoryGuard.shared.setEnabled(on)
            }
            return jsonOK(MemoryGuard.shared.status)
        case "/api/control/keyframe":
            // 墙/大窗分开要关键帧：lane=wall|foreground|all
            let lane = (query["lane"] ?? "all").lowercased()
            publisher.requestKeyframe(lane: lane)
            return jsonOK(["action": "keyframe", "lane": lane])
        default:
            return Data(#"{"ok":false,"error":"unknown"}"#.utf8)
        }
    }

    private func jsonOK(_ extra: [String: Any]) -> Data {
        var body: [String: Any] = ["ok": true]
        for (k, v) in extra { body[k] = v }
        return (try? JSONSerialization.data(withJSONObject: body)) ?? Data(#"{"ok":true}"#.utf8)
    }

    private func startListeners() throws {
        try server.start()
        do {
            try usbServer.start()
        } catch {
            // USB 口失败不阻断 Wi‑Fi；数据线模式不可用
            NSLog("[Runtime] USB listen %u failed: %@", usbPort, "\(error)")
            usbServer.stop()
        }
    }

    /// 可在后台线程调用。清端口/usleep 很重，调用方勿再 main.sync 包一层。
    @discardableResult
    func start(notifyStatus: Bool = true) -> Bool {
        guard !isRunning else { return true }
        let retired = PortOccupancy.retireOtherLocals()
        if !retired.killed.isEmpty {
            usleep(200_000)
        }
        do {
            try startListeners()
            syncCaptureRateFromSettings()
            isRunning = true
            MemoryGuard.shared.start()
            if MemoryGuard.shared.trimmedForPressure {
                VideoSettingsStore.shared.setPressureTrimmed(true)
            } else if VideoSettingsStore.shared.isPressureTrimmed {
                MemoryGuard.shared.setTrimmedForPressure(true)
            }
            BackgroundKeepAlive.shared.start()
            setStreamingActive(false)
            refreshMemBaseline()
            memCreepSoftFailStreak = 0
            if notifyStatus {
                notify(startupMessage(retired: retired.killed, extra: nil))
            }
            // 朝向：有视频观众再 startOrientationWatch（空闲 beginGenerating 也会爬 footprint）
            return true
        } catch {
            let freed = PortOccupancy.freePort(port)
            _ = PortOccupancy.freePort(usbPort)
            usleep(200_000)
            do {
                try startListeners()
                syncCaptureRateFromSettings()
                isRunning = true
                MemoryGuard.shared.start()
                if MemoryGuard.shared.trimmedForPressure {
                    VideoSettingsStore.shared.setPressureTrimmed(true)
                } else if VideoSettingsStore.shared.isPressureTrimmed {
                    MemoryGuard.shared.setTrimmedForPressure(true)
                }
                BackgroundKeepAlive.shared.start()
                setStreamingActive(false)
                refreshMemBaseline()
                memCreepSoftFailStreak = 0
                if notifyStatus {
                    notify(startupMessage(retired: retired.killed + freed.killed, extra: "二次清理后启动 ✓"))
                }
                return true
            } catch {
                if notifyStatus {
                    notify("启动失败: \(error)\n请点「释放端口占用」；若仍失败请卸载 Direct/旧基座后重开")
                }
                return false
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        runOnMainSync { self.stopOrientationWatch() }
        capture.stop(releasePool: true)
        publisher.detachAll()
        controlHub.detachAll()
        server.stop()
        usbServer.stop()
        isRunning = false
        MemoryGuard.shared.stop()
        BackgroundKeepAlive.shared.stop()
        notify("服务已停止")
    }

    private func runOnMainSync(_ body: () -> Void) {
        if Thread.isMainThread {
            body()
        } else {
            DispatchQueue.main.sync(execute: body)
        }
    }

    private func startOrientationWatch() {
        stopOrientationWatch()
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.publishCurrentOrientation()
        }
        // 有视频观众才轮询；空闲只靠通知，避免 0.75s/5s FBS 常驻爬 footprint
        if publisher.sessionCounts.clients > 0 {
            ensureOrientationPoll()
        }
        publishCurrentOrientation()
    }

    private func ensureOrientationPoll() {
        if orientationPoll != nil { return }
        let poll = DispatchSource.makeTimerSource(queue: .main)
        // 投屏中 0.6s 跟手转向；此定时器仅 clients>0 时存活，空闲自动停，不爬 footprint
        poll.schedule(deadline: .now() + 0.5, repeating: 0.6)
        poll.setEventHandler { [weak self] in
            guard let self else { return }
            if self.publisher.sessionCounts.clients <= 0 {
                self.stopOrientationPoll()
                return
            }
            self.publishCurrentOrientation()
        }
        poll.resume()
        orientationPoll = poll
    }

    private func stopOrientationPoll() {
        orientationPoll?.cancel()
        orientationPoll = nil
        lastIdleOrientationPollAt = nil
    }

    private func stopOrientationWatch() {
        stopOrientationPoll()
        if let orientationObserver {
            NotificationCenter.default.removeObserver(orientationObserver)
            self.orientationObserver = nil
        }
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }

    private func publishCurrentOrientation() {
        // FBS 跟前台 App 界面朝向；无则 UIDevice（巨魔环境默认有 FBS）
        let next = InterfaceOrientationWatch.currentRaw(fallbackLast: lastPublishedOrientation)
        guard next != lastPublishedOrientation else { return }
        lastPublishedOrientation = next
        controlHub.publishOrientation(next)
        geometryRevision += 1
        NSLog("[Runtime] orientation=%d", next)
    }

    func setStreamingActive(_ active: Bool) {
        capture.setActive(active)
        publisher.setPublisherOnline(active && isRunning)
        if active && isRunning {
            publisher.requestKeyframe()
        }
    }

    /// 同步文本到已连接的 PC 控制通道（写电脑剪贴板）
    func pushClipboardToPC(_ text: String) {
        controlHub.broadcastClipboard(text)
    }

    private func startupMessage(retired: [String], extra: String?) -> String {
        let ips = LanAddress.ipv4List().joined(separator: ", ")
        var msg = "服务已启动 · \(ips.isEmpty ? "无IP" : ips):\(port)"
        msg += "\nUSB=\(usbPort) (phonebase-usb-v1)"
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        msg += "\nbuild=\(ver)(\(build))"
        msg += "\ncapture=\(capture.backendName) encode=\(encodeW)x\(encodeH)"
        msg += "\ndeviceId=\(cachedDeviceId)"
        msg += "\nmemoryGuard=\(MemoryGuard.shared.automatic ? "on" : "off")"
        let vs = VideoSettingsStore.shared.defaults
        msg += "\nvideo=\(vs.frameRate)fps/\(vs.bitrateBps / 1000)kbps"
        if let extra, !extra.isEmpty { msg += "\n\(extra)" }
        if !retired.isEmpty {
            msg += "\n已结束旧版：\(retired.joined(separator: ", "))"
        }
        if !capture.lastError.isEmpty {
            msg += "\ncaptureErr=\(capture.lastError)"
        }
        return msg
    }

    private func notify(_ text: String) {
        AppRunLog.shared.append(text)
        onStatus?(text)
    }

    /// 同类事件至少间隔 connLogMinInterval，避免刷屏。
    private func appendConnLogThrottled(_ line: String, key: String) {
        let now = Date()
        if let last = lastConnLogAt[key], now.timeIntervalSince(last) < connLogMinInterval {
            return
        }
        lastConnLogAt[key] = now
        if lastConnLogAt.count > 24 {
            let cutoff = now.addingTimeInterval(-connLogMinInterval * 3)
            lastConnLogAt = lastConnLogAt.filter { $0.value >= cutoff }
        }
        AppRunLog.shared.append(line)
    }

    private func infoJSON(listenPort: UInt16) -> Data {
        let w = screenWidth
        let h = screenHeight
        let viaUsb = listenPort == usbPort
        var body: [String: Any] = [
            "protocol": "lan-phonebase",
            "version": "1.0",
            "deviceId": cachedDeviceId,
            "name": cachedName,
            "port": Int(listenPort),
            "streaming": capture.isActive,
            "captureBackend": capture.backendName,
            "captureState": capture.isActive ? "capturing" : "idle",
            "captureError": capture.lastError,
            "frames": capture.renderedFrames,
            "poolBusySkips": capture.poolBusySkips,
            "unchangedSkips": capture.unchangedSkips,
            "pacingSkips": capture.pacingSkips,
            "trimmedForPressure": trimmedForPressure,
            "memoryGuardSticky": trimmedForPressure,
            "width": w,
            "height": h,
            "controlAvailable": true,
            "homeAvailable": true,
            "textAvailable": hidReady,
            "keyboardAvailable": hidReady,
            "wallVideo": true,
            "licenseRequired": false,
            // 能力宣告：Wi‑Fi info 也带上，便于桌面识别可 USB
            "usbSupported": true,
            "usbProtocol": "phonebase-usb-v1",
            "usbPort": Int(usbPort),
            "encoder": publisher.encoderStats,
            "videoSettings": VideoSettingsStore.shared.status,
            "memoryGuard": MemoryGuard.shared.status,
            "release": [
                "product": "local",
                "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0",
                "buildId": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0",
            ],
            "geometry": [
                "width": w,
                "height": h,
                "sourceWidth": w,
                "sourceHeight": h,
                "orientation": lastPublishedOrientation,
                "revision": geometryRevision,
                "changedAtUs": Int(Date().timeIntervalSince1970 * 1_000_000),
            ],
        ]
        if viaUsb {
            body["usbTransport"] = true
        }
        return (try? JSONSerialization.data(withJSONObject: body, options: [])) ?? Data()
    }
}
