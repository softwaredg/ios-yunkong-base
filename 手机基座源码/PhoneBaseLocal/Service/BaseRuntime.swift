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
    /// 空闲 4MB / 有观众 24MB 仅用于诊断，绝对占用由 MemoryGuard 处理。
    private var memBaselineFootprint: UInt64 = 0
    private var previousSample: (baseline: UInt64, idle: Bool, bytes: UInt64)?
    private var growthSamples = 0
    // 仅在 memWorkQueue 读写。停止服务时让旧的延迟检查失效。
    private var recoveryID: UUID?
    private let diagnostics = StreamDiagnostics()
    private var videoHealthTimer: DispatchSourceTimer?
    private var thermalObserver: NSObjectProtocol?
    private var pressureSource: DispatchSourceMemoryPressure?
    private let memSoftReclaimMinDrop: UInt64 = 2 * 1024 * 1024
    private let memCreepDeltaBytes: UInt64 = 24 * 1024 * 1024
    private let memCreepIdleDeltaBytes: UInt64 = 4 * 1024 * 1024
    /// 0→有观众 / 有观众→0 后各重定一次基线，避免 delta 从开机值虚高
    private var memBaselineAwaitIdleRebase = false
    private var memBaselineAwaitLiveRebase = false
    private var lastIdleOrientationPollAt: Date?
    /// Home 后短暂强制竖屏：物理仍横持时 UIDevice 会继续报 3/4，桌面否则侧着显示 SpringBoard。
    private var homeStartedAt: Date?
    private var sawPortraitInterfaceAfterHome = false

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
            srv.onControlConnect = { [weak self] session, usb in
                guard let self else { return }
                let tag = listenPort == self.usbPort ? "USB" : "LAN"
                self.appendConnLogThrottled("控制通道已连接 · \(tag)", key: "control|\(tag)")
                self.controlHub.attach(session, usb: usb || listenPort == self.usbPort)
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
        controlHub.onPointer = { [weak self] in self?.publisher.noteInteraction() }
        capture.shouldRender = { [weak self] in self?.publisher.shouldRender() ?? true }
        capture.onCaptureFailure = { [weak self] in
            self?.publisher.noteCaptureFailure()
        }
        capture.onPixelBuffer = { [weak self] buffer, pts in
            self?.publisher.encode(buffer: buffer, presentationTime: pts)
        }

        MemoryGuard.shared.onTrim = { [weak self] _ in
            self?.memWorkQueue.async { self?.beginRecovery(hard: false) }
        }
        MemoryGuard.shared.onOverLimit = { [weak self] _ in
            self?.memWorkQueue.async { self?.beginRecovery(hard: true) }
        }
        MemoryGuard.shared.onLowHeadroom = { [weak self] in
            self?.memWorkQueue.async { self?.respondToPressure(critical: false) }
        }
        MemoryGuard.shared.onRecovered = { [weak self] in
            self?.memWorkQueue.async {
                guard self?.isRunning == true, !MemoryGuard.shared.trimmedForPressure else { return }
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
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.publisher.samplePowerState() }
        publisher.samplePowerState()
        startVideoHealthTimer()
        // FBSOrientationObserver 延到真正读朝向时再 bootstrap
    }

    deinit {
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
    }

    /// 长连诊断：clients/lanes/footprint，便于确认泄漏是否收敛
    // 两次连续采样确认同一路异常；发送拥塞只记录，不拆编码器。
    private func startVideoHealthTimer() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "phonebase.video.health", qos: .utility))
        timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            self.publisher.samplePowerState()
            let capturing = self.capture.isActive
            let health = self.publisher.videoHealth(capturing: capturing)
            // clients=0 / state=idle / capture=off 都是预期空闲，禁止误判 capture-stalled。
            // 只有存在视频客户端且正在采集时才运行 video-health 恢复逻辑。
            let clients = health["clients"] as? Int ?? 0
            let state = health["state"] as? String ?? "busy"
            guard capturing, clients > 0, state != "idle" else {
                self.diagnostics.resetIdle()
                return
            }
            let action = self.diagnostics.sample(health)
            guard let epoch = health["epoch"] as? Int else { return }
            for key in action.encoders {
                self.publisher.recoverOutput(key: key, epoch: epoch) { [weak self] in
                    self?.diagnostics.noteAttempt(capture: false)
                }
            }
            if action.capture {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isRunning, self.capture.isActive else { return }
                    let current = self.publisher.videoHealth(capturing: true)
                    guard current["epoch"] as? Int == epoch,
                          StreamDiagnostics.captureMissing(current) else { return }
                    self.capture.stop(releasePool: true)
                    self.capture.start(keepTimeline: true)
                    self.diagnostics.noteAttempt(capture: true)
                }
            }
        }
        videoHealthTimer = timer
        timer.resume()
    }

    private func startMemMetricsTimer() {
        if memMetricsTimer != nil { return }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: memWorkQueue)
        pressure.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            self.respondToPressure(critical: self.pressureSource?.data.contains(.critical) == true)
        }
        pressureSource = pressure
        pressure.resume()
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
        diagnostics.memory(fp)
        guard fp > 0 else { return }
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
            guard fp > 0 else { return }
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
        // 同一阶段连续三次上升且累计超过观察线时记日志，不打断视频。
        let limit = idleNow ? memCreepIdleDeltaBytes : memCreepDeltaBytes
        if let prev = previousSample, prev.idle == idleNow,
           prev.baseline == memBaselineFootprint, fp > prev.bytes {
            growthSamples += 1
        } else {
            growthSamples = 0
        }
        previousSample = (memBaselineFootprint, idleNow, fp)
        if growthSamples >= 3, delta >= limit {
            AppRunLog.shared.append("mem-trend · idle=\(idleNow) delta=\(delta) samples=\(growthSamples) footprint=\(fp)")
        }
    }

    private var lastReliefAt: TimeInterval = -.infinity
    private var lastCriticalAt: TimeInterval = -.infinity

    // 只在 memWorkQueue 运行。连续通知延长降档，但不连续重建编码器。
    private func respondToPressure(critical: Bool) {
        guard isRunning else { return }
        let guardrail = MemoryGuard.shared
        guardrail.notePressure(critical: critical)
        let now = ProcessInfo.processInfo.systemUptime
        let urgent = critical && now - lastCriticalAt >= 30
        guard urgent || now - lastReliefAt >= 5 else { return }
        lastReliefAt = now
        trimCaches(reason: critical ? "critical" : "low-memory")
        guard guardrail.automatic else { return }
        let alreadyTrimmed = trimmedForPressure
        if !alreadyTrimmed { handleMemoryTrim(bytes: MemoryGuard.physFootprint()) }
        if urgent {
            lastCriticalAt = now
            if alreadyTrimmed && recoveryID == nil {
                releaseUnusedMemory(reason: "critical")
            }
        }
    }

    private func trimCaches(reason: String) {
        let before = MemoryGuard.physFootprint()
        publisher.discardBacklogForPressure()
        publisher.releaseEncodersIdle()
        PixelBufferScaler.releasePools()
        URLCache.shared.removeAllCachedResponses()
        malloc_zone_pressure_relief(nil, 0)
        AppRunLog.shared.append("mem-cache · \(reason) before=\(before) after=\(MemoryGuard.physFootprint())")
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
        // 默认采集 30Hz，压力期间保持 30Hz；编码器按各路 profile 抽帧。
        let rate = 30
        DispatchQueue.main.async { [weak self] in self?.capture.setTargetFrameRate(rate) }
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
        guard !ServeIntent.userStoppedBefore, !UpdateMarker.exists else { return }
        AppRunLog.shared.append("内存保护重启 · \(reason) · \(bytes) bytes")
        MemoryGuard.shared.markRestarting()
        notify(
            "内存仍高 · 硬重启并由看门狗拉起 footprint=\(bytes) reason=\(reason)"
        )
        MemoryGuard.shared.noteRestart(reason: reason)
        // 对齐样板 scheduleRestart → 听口完成再 shutdownWithCode：
        // 必须等 Helper 真正听 11019 再 exit；失败则清掉僵 Helper，主进程续服（勿盲退留空窗）。
        let handed = ProcessWatchdog.spawnDeferredRelaunch(delayMs: 800, waitHealthy: true)
        if handed {
            // 主 UI 已卸载采集和编码，若内存已回落则留下看门狗。
            if !ProcessRole.isHelper, ServeIntent.shouldServe, !ServeIntent.userStoppedBefore {
                PixelBufferScaler.releasePools()
                malloc_zone_pressure_relief(nil, 0)
                let remaining = MemoryGuard.physFootprint()
                if remaining > 0, remaining < MemoryGuard.shared.clearTrimBelowBytes {
                    MemoryGuard.shared.finishHandoff()
                    BackgroundKeepAlive.shared.start()
                    ServiceWatchdog.shared.start()
                    AppRunLog.shared.append("内存移交成功 · 保留主界面守护 footprint=\(remaining)")
                    return
                }
            }
            AppRunLog.shared.append("内存移交成功 · 旧进程退出 reason=\(reason)")
            AppRunLog.shared.flush()
            exit(0)
        }
        guard !ServeIntent.userStoppedBefore, !UpdateMarker.exists else {
            MemoryGuard.shared.markWaitingIdle()
            return
        }
        let tipaOk = HelperLauncher.tipaHealthy(expectVersion: "")
        if tipaOk {
            MemoryGuard.shared.finishHandoff()
            if ProcessRole.isHelper { exit(0) }
            BackgroundKeepAlive.shared.start()
            return
        }
        AppRunLog.shared.append(
            "硬重启移交失败 · 主进程软恢复续服 reason=\(reason) footprint=\(bytes) tipaHealthy=\(tipaOk ? 1 : 0)"
        )
        AppRunLog.shared.flush()
        // spawnReplacementHelper 已清理失败的子进程，不能误停同时恢复的服务。
        MemoryGuard.shared.markWaitingIdle()
        guard !ServeIntent.userStoppedBefore else { return }
        // 硬交班失败才软续服保活（不指望它清内存）
        if isRunning {
            _ = softRestart(reason: "memory-guard-hard-fallback", note: false)
        } else {
            let ok = start(notifyStatus: true)
            notify(ok ? "硬重启回退 · 主进程已续服" : "硬重启回退失败 · 请手动打开基座")
        }
    }

    private func beginRecovery(hard: Bool) {
        guard isRunning, MemoryGuard.shared.automatic else { return }
        let bytes = MemoryGuard.physFootprint()
        if hard {
            guard bytes >= MemoryGuard.shared.memoryLimitBytes else { return }
        } else if bytes < MemoryGuard.shared.trimThresholdBytes {
            return
        }
        if bytes >= memVetoBytes {
            recoveryID = nil
            hardExitForMemory(bytes: bytes, reason: "memory-guard-veto-800")
            return
        }
        guard recoveryID == nil else { return }
        let id = UUID()
        recoveryID = id
        trimCaches(reason: "memory-guard")
        observeRecovery(id, stage: .caches, hard: hard)
    }

    private enum RecoveryStage: String { case caches, quality, buffers }

    private func observeRecovery(_ id: UUID, stage: RecoveryStage, hard: Bool) {
        let delay: TimeInterval = stage == .caches ? 2 : 3
        memWorkQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.recoveryID == id else { return }
            self.recoveryID = nil
            guard self.isRunning, MemoryGuard.shared.automatic else { return }
            let after = MemoryGuard.physFootprint()
            guard after > 0 else { return }
            AppRunLog.shared.append("mem-check · \(stage.rawValue) footprint=\(after)")
            if after >= self.memVetoBytes {
                self.hardExitForMemory(bytes: after, reason: "memory-guard-veto-800")
                return
            }
            if stage == .caches {
                guard after >= MemoryGuard.shared.trimThresholdBytes else { return }
                if !self.trimmedForPressure { self.handleMemoryTrim(bytes: after) }
                self.recoveryID = id
                self.observeRecovery(id, stage: .quality, hard: hard)
                return
            }
            // 只有通过硬阈持续时间和冷却检查的回调可以升级。
            guard hard else { return }
            if after < MemoryGuard.shared.memoryLimitBytes { return }
            if self.injector.controlInputPending, stage == .buffers,
               MemoryGuard.shared.canDeferForInput {
                MemoryGuard.shared.markWaitingIdle()
                return
            }
            if stage == .quality {
                self.releaseUnusedMemory(reason: "memory-guard")
                self.recoveryID = id
                self.observeRecovery(id, stage: .buffers, hard: true)
                return
            }
            self.hardExitForMemory(bytes: after, reason: "memory-guard-hard")
        }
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
    /// 回收幅度仅作诊断。持续超限由 MemoryGuard 统一判断。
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
                || after + self.memSoftReclaimMinDrop <= self.memBaselineFootprint
            if after > 0, reclaimed {
                // 只允许基线下降或持平，禁止「假回收」把基线抬到高水位
                let next = after
                if self.memBaselineFootprint == 0 || next <= self.memBaselineFootprint {
                    self.memBaselineFootprint = next
                }
                var msg = "已重启 · \(reason)"
                if let detail, !detail.isEmpty { msg += " · \(detail)" }
                msg += " · drop=\(dropped)"
                self.notify(msg)
                return true
            }
            AppRunLog.shared.append(
                "softRestart 回收不足 · \(reason) before=\(before) after=\(after) drop=\(dropped)"
            )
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
                MemoryGuard.shared.markWaitingIdle()
                memWorkQueue.async { [weak self] in
                    guard !ServeIntent.userStoppedBefore, !HelperLauncher.tipaHealthy(expectVersion: "") else { return }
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
            diagnostics.reset()
            isRunning = true
            MemoryGuard.shared.start()
            if MemoryGuard.shared.trimmedForPressure {
                VideoSettingsStore.shared.setPressureTrimmed(true)
            } else if VideoSettingsStore.shared.isPressureTrimmed {
                MemoryGuard.shared.setTrimmedForPressure(true)
            }
            syncCaptureRateFromSettings()
            BackgroundKeepAlive.shared.start()
            setStreamingActive(false)
            refreshMemBaseline()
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
                diagnostics.reset()
                isRunning = true
                MemoryGuard.shared.start()
                if MemoryGuard.shared.trimmedForPressure {
                    VideoSettingsStore.shared.setPressureTrimmed(true)
                } else if VideoSettingsStore.shared.isPressureTrimmed {
                    MemoryGuard.shared.setTrimmedForPressure(true)
                }
                syncCaptureRateFromSettings()
                BackgroundKeepAlive.shared.start()
                setStreamingActive(false)
                refreshMemBaseline()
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
        memWorkQueue.async { [weak self] in self?.recoveryID = nil }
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
        let interface = InterfaceOrientationWatch.fbsActiveOrientation()
        var next = InterfaceOrientationWatch.currentRaw(
            fallbackLast: lastPublishedOrientation, interface: interface
        )
        if let started = homeStartedAt {
            if interface == 1 || interface == 2 { sawPortraitInterfaceAfterHome = true }
            // Ignore the old game's last sample during Home, but release the
            // override on a real portrait → landscape interface transition.
            // A quick app launch can fall between two 600 ms polls. After the
            // Home animation, accept an explicit landscape interface even if
            // we never sampled SpringBoard. Physical tilt alone is insufficient.
            let elapsed = Date().timeIntervalSince(started)
            let animationDone = elapsed >= 0.9
            let returned = (sawPortraitInterfaceAfterHome || animationDone)
                && [3, 4, 7, 8].contains(interface ?? 0)
            if returned || elapsed >= 4 {
                homeStartedAt = nil
            } else {
                next = 1
            }
        }
        guard next != lastPublishedOrientation else { return }
        lastPublishedOrientation = next
        controlHub.publishOrientation(next)
        geometryRevision += 1
        NSLog("[Runtime] orientation=%d", next)
    }

    /// Home 后先广播竖屏，过渡期间加采样，避免漏掉短暂的桌面状态。
    func forceShellPortraitAfterHome() {
        sawPortraitInterfaceAfterHome = false
        let started = Date()
        homeStartedAt = started
        for delay in [0.35, 0.95] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.homeStartedAt == started else { return }
                self.publishCurrentOrientation()
            }
        }
        let next = 1
        guard next != lastPublishedOrientation else {
            // 已是 1 也要 bump，触发桌面重布局
            controlHub.publishOrientation(next, force: true)
            geometryRevision += 1
            return
        }
        lastPublishedOrientation = next
        controlHub.publishOrientation(next, force: true)
        geometryRevision += 1
        NSLog("[Runtime] orientation=%d (home→portrait shell)", next)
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
        let duplicates = publisher.unchangedSkips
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
            "unchangedSkips": duplicates,
            "wallDuplicateSkips": duplicates,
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
            "videoHealth": publisher.videoHealth(capturing: capture.isActive),
            "runtimeStats": diagnostics.snapshot(),
            "captureTiming": capture.captureTiming,
            "captureSavings": publisher.captureSavings,
            "videoSettings": VideoSettingsStore.shared.status,
            "memoryGuard": MemoryGuard.shared.status,
            "verifiedUpdate": true,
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

/// 每次服务启动重置。只保留当前统计和最近 8 个事件，完整历史交给现有运行日志。
private final class StreamDiagnostics {
    private let lock = NSLock()
    private var start = ProcessInfo.processInfo.systemUptime
    private var baseline: UInt64 = 0
    private var peak: UInt64 = 0
    private var previous: (epoch: Int, time: TimeInterval, totals: [Int])?
    private var rates = [0, 0, 0]
    private var history: [String] = []
    private var captureAttempts = 0
    private var encoderAttempts = 0
    private var lastState = "idle"
    private var lastCaptureAttempt = -Double.infinity
    private var previousMissing = false
    private var previousLanes = Set<String>()

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        start = ProcessInfo.processInfo.systemUptime
        baseline = MemoryGuard.physFootprint()
        peak = baseline
        previous = nil
        rates = [0, 0, 0]
        captureAttempts = 0
        encoderAttempts = 0
        history.removeAll()
        lastState = "idle"
        lastCaptureAttempt = -Double.infinity
        previousMissing = false
        previousLanes.removeAll()
    }

    func memory(_ bytes: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        peak = max(peak, bytes)
    }

    private func record(_ event: String) {
        let elapsed = Int(ProcessInfo.processInfo.systemUptime - start)
        history.insert("+\(elapsed)s \(event)", at: 0)
        if history.count > 8 { history.removeLast() }
        AppRunLog.shared.append("video-health · \(event)")
    }

    func resetIdle() {
        lock.lock()
        defer { lock.unlock() }
        previous = nil
        previousMissing = false
        previousLanes.removeAll()
        lastState = "idle"
    }

    func noteAttempt(capture: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if capture { captureAttempts += 1 } else { encoderAttempts += 1 }
        record(capture ? "重建采集" : "重建单路编码器")
    }

    static func captureMissing(_ health: [String: Any]) -> Bool {
        if (health["capturing"] as? Bool) == false { return false }
        if (health["clients"] as? Int ?? 0) <= 0 { return false }
        if (health["state"] as? String) == "idle" { return false }
        let streams = health["streams"] as? [[String: Any]] ?? []
        let active = streams.filter {
            let s = $0["state"] as? String
            return s != "parked" && s != "idle"
        }
        return !active.isEmpty && active.allSatisfy { ($0["state"] as? String) == "capture-stalled" }
    }

    func sample(_ health: [String: Any]) -> (capture: Bool, encoders: Set<String>) {
        let now = ProcessInfo.processInfo.systemUptime
        let state = health["state"] as? String ?? "busy"
        lock.lock()
        defer { lock.unlock() }
        // 空闲 / 关采集：清诊断态，绝不触发重建。
        if state == "busy" || state == "idle" || (health["capturing"] as? Bool) == false
            || (health["clients"] as? Int ?? 0) <= 0 {
            previousMissing = false
            previousLanes.removeAll()
            if state == "idle" || (health["capturing"] as? Bool) == false {
                lastState = "idle"
            }
            return (false, [])
        }
        if state != lastState {
            if state.contains("stalled") || state.contains("errors") || state.contains("backpressure") {
                record(state)
            } else if lastState.contains("stalled") || lastState.contains("errors") || lastState.contains("backpressure") {
                record("状态变为 \(state)")
            }
            lastState = state
        }
        guard let epoch = health["epoch"] as? Int else {
            if previous != nil { rates = [0, 0, 0] }
            previous = nil
            previousMissing = false
            previousLanes.removeAll()
            return (false, [])
        }
        peak = max(peak, MemoryGuard.physFootprint())
        let totals = ["captured", "encoded", "written"].map { health[$0] as? Int ?? 0 }
        if let p = previous, p.epoch == epoch, now > p.time, now - p.time < 12 {
            rates = totals.indices.map { Int((Double(totals[$0] - p.totals[$0]) / (now - p.time)).rounded()) }
        } else {
            rates = [0, 0, 0]
            previousMissing = false
            previousLanes.removeAll()
        }
        previous = (epoch, now, totals)
        let missing = Self.captureMissing(health)
        let capture = missing && previousMissing && now - lastCaptureAttempt >= 60
        if capture { lastCaptureAttempt = now }
        previousMissing = missing
        let streams = health["streams"] as? [[String: Any]] ?? []
        let stalled = Set(streams.compactMap { row -> String? in
            guard row["state"] as? String == "encoder-output-stalled" else { return nil }
            return row["lane"] as? String
        })
        let confirmed = previousLanes.intersection(stalled)
        previousLanes = stalled
        return (capture, confirmed)
    }

    func snapshot() -> [String: Any] {
        let current = MemoryGuard.physFootprint()
        lock.lock()
        defer { lock.unlock() }
        peak = max(current, peak)
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - start)
        var result: [String: Any] = [
            "uptime": Int(elapsed), "peak": peak, "bytes": current, "fps": rates,
            "captureAttempts": captureAttempts, "encoderAttempts": encoderAttempts,
            "events": history
        ]
        if elapsed >= 300, baseline > 0, current > 0 {
            result["mibPerHour"] = (Double(current) - Double(baseline)) * 3600 / elapsed / 1048576
        }
        return result
    }
}




