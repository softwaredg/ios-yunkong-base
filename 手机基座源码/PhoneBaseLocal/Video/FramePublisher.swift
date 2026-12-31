import Foundation
import CoreVideo
import CoreMedia
import CoreImage

final class FramePublisher {
    private let sourceW: Int
    private let sourceH: Int
    private let lock = NSLock()
    private let encodeQueue = DispatchQueue(label: "cn.local.phonebase.publish.encode", qos: .userInteractive)
    private var clients: [Client] = []
    private var lanes: [String: Lane] = [:]
    // Membership changes far less often than frames arrive. Protected by lock.
    private var targetsByLane: [String: [Client]] = [:]
    private var hasFocusClient = false
    private var conserving = false
    private var savedRenders = 0
    private var thermalState = "unknown"
    private var lowPowerMode = false
    // 使用单调时钟。所有诊断时间戳由 lock 保护。
    private var capturedCount = 0
    private var encodedCount = 0
    private var writtenCount = 0
    private var audienceEpoch = 0
    private var lastInput: TimeInterval = 0
    private var duplicateSkips = 0
    private var interactionUntil: TimeInterval = 0
    private var lastCaptureFailure: TimeInterval = 0
    private var frameSerial: Int64 = 0
    private var pendingEncode: (CVPixelBuffer, CMTime)?
    private var encodeScheduled = false
    /// 近 1s 采集入帧率；0=尚未测到。抽帧按此算，勿写死 60（实测常 ~40 → stride2 变 20fps）
    private var measuredInputHz: Double = 0
    private var inputRateWindowStart: CFAbsoluteTime = 0
    private var inputRateCount: Int = 0
    var onTimestampUs: ((UInt64) -> Void)?
    /// 视频客户端数变化（含归零），供 Runtime 启停采集
    var onVideoClientsChanged: ((Int) -> Void)?

    /// 兼容 info.encoder；tryLock 避免与 encode 死锁堵死 /api/info
    var encoderStats: [String: Any] {
        guard lock.`try`() else {
            return ["ready": false, "busy": true, "width": sourceW, "height": sourceH]
        }
        defer { lock.unlock() }
        if let lane = lanes.values.first(where: { !$0.profile.isWall }) ?? lanes.values.first {
            var s = lane.encoder.stats
            s["lane"] = lane.profile.key
            s["clients"] = clients.count
            s["lanes"] = lanes.count
            s["inputHz"] = measuredInputHz
            return s
        }
        return [
            "ready": false,
            "width": sourceW,
            "height": sourceH,
            "clients": clients.count,
            "lanes": lanes.count,
        ]
    }

    /// 无锁快照，供 mem 日志用（attach/detach 时更新）
    private var snapClients = 0
    private var snapLanes = 0

    var sessionCounts: (clients: Int, lanes: Int) {
        (snapClients, snapLanes)
    }

    private func refreshSessionSnapLocked() {
        targetsByLane = Dictionary(grouping: clients, by: { $0.profile.key })
        hasFocusClient = clients.contains { !$0.profile.isWall }
        snapClients = clients.count
        snapLanes = lanes.count
    }

    private final class Client {
        let session: WebSocketSession
        let requested: VideoStreamProfile
        var profile: VideoStreamProfile
        /// 对齐官方 _dropUntilKeyframe：发送背压后只等关键帧，期间丢弃 delta
        var congested = false
        var lastKeyRequestMs: UInt64 = 0
        /// 对齐 discardUnsentVideo：尚未开写的出站视频帧可整帧丢弃/替换
        var pendingVideo: Data?
        var pendingIsKeyframe = false
        let attachedAt = ProcessInfo.processInfo.systemUptime
        var lastWrite: TimeInterval = 0
        var healthySinceMs: UInt64 = 0
        init(session: WebSocketSession, profile: VideoStreamProfile) {
            self.session = session
            self.requested = profile
            self.profile = profile
        }
    }

    private final class Lane {
        let profile: VideoStreamProfile
        let encodeW: Int
        let encodeH: Int
        let encoder: H264Encoder
        var lastConfig: Data?
        var lastEmitSerial: Int64 = 0
        var lastRecovery: TimeInterval = -.infinity
        // refreshUntil and skipCount are protected by the publisher lock.
        var refreshUntil: TimeInterval = 0
        var skipCount = 0
        private var idle = WallIdleFilter()

        // encodeQueue only. No publisher lock during GPU synchronization or comparison.
        func skipDuplicate(_ buffer: CVPixelBuffer, at now: TimeInterval, bypass: Bool) -> Bool {
            guard !bypass else { idle.resume(at: now); return false }
            guard idle.needsPixels(at: now) else { return false }
            guard encodeW <= 768, encodeH <= 768,
                  CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
                  CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
                idle.resume(at: now)
                return false
            }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else {
                idle.resume(at: now)
                return false
            }
            return idle.skip(base, rowBytes: encodeW * 4, stride: CVPixelBufferGetBytesPerRow(buffer),
                             height: encodeH, now: now)
        }

        var lastSubmit: TimeInterval = 0
        var lastEncoded: TimeInterval = 0
        /// 积分限帧：采集落在 (fps, 2·fps) 时，若用「距上次≥1/fps」会欠采样到 ~采集/2（37Hz→~20）
        var clock = LaneFrameClock()
        var lastDuplicate: TimeInterval = 0
        private(set) var started = false
        weak var owner: FramePublisher?

        init(profile: VideoStreamProfile, sourceW: Int, sourceH: Int, owner: FramePublisher) {
            self.profile = profile
            let size = profile.encodeSize(sourceW: sourceW, sourceH: sourceH)
            self.encodeW = size.0
            self.encodeH = size.1
            self.encoder = H264Encoder(
                width: encodeW,
                height: encodeH,
                bitrateBps: profile.bitrateBps,
                frameRate: profile.frameRate
            )
            self.owner = owner
            let key = profile.key
            encoder.onConfig = { [weak self] avcC in
                self?.lastConfig = avcC
                self?.owner?.broadcastConfig(avcC, laneKey: key)
            }
            encoder.onFrame = { [weak self] avcc, keyframe, ts in
                self?.owner?.broadcastFrame(avcc: avcc, keyframe: keyframe, timestampUs: ts, laneKey: key)
            }
            // 注意：禁止在 FramePublisher.lock 内 start（VT 回调会再抢锁 → 死锁）
        }

        func startIfNeeded() {
            guard !started else { return }
            started = true
            try? encoder.start()
        }

        /// 大窗在编时停掉墙 VT，避免双会话顶着 phys_footprint；再开墙时 startIfNeeded 可复活
        func parkEncoder() {
            guard started else { return }
            started = false
            encoder.stop()
        }
    }

    init(width: Int, height: Int) {
        sourceW = max(2, width - (width % 2))
        sourceH = max(2, height - (height % 2))
    }

    func attach(_ session: WebSocketSession, profile: VideoStreamProfile? = nil) {
        let requested = profile ?? VideoSettingsStore.shared.defaults
        lock.lock()
        let client = Client(session: session, profile: requested)
        let p = requested.limitedForPressure(VideoSettingsStore.shared.isPressureTrimmed)
        client.profile = p
        if clients.isEmpty {
            audienceEpoch &+= 1
            lastInput = 0
            lastCaptureFailure = 0
            interactionUntil = 0
        }
        clients.append(client)
        let lane = ensureLaneLocked(p)
        lane?.refreshUntil = ProcessInfo.processInfo.systemUptime + 1
        refreshSessionSnapLocked()
        let n = clients.count
        let cfg = lane?.lastConfig
        lock.unlock()
        onVideoClientsChanged?(n)

        lane?.startIfNeeded()
        session.sendText(#"{"type":"publisher","online":true}"#)
        if let cfg {
            _ = session.sendBinary(PHB1.packet(flags: .configuration, timestampUs: 0, payload: cfg))
        } else {
            lane?.encoder.resetConfigFlag()
        }
        lane?.encoder.forceKeyFrame()

        session.onClose = { [weak self, weak session] in
            guard let self, let session else { return }
            var stopped: [Lane] = []
            var left = 0
            self.lock.lock()
            self.clients.removeAll { $0.session === session }
            stopped = self.pruneLanesLocked()
            if self.clients.isEmpty {
                self.pendingEncode = nil
                self.encodeScheduled = false
            }
            self.refreshSessionSnapLocked()
            left = self.clients.count
            self.lock.unlock()
            stopped.forEach { $0.encoder.stop() }
            self.onVideoClientsChanged?(left)
        }
    }

    func detachAll() {
        lock.lock()
        let copy = clients
        clients.removeAll()
        let oldLanes = Array(lanes.values)
        lanes.removeAll()
        refreshSessionSnapLocked()
        lock.unlock()
        copy.forEach { $0.session.close() }
        oldLanes.forEach { $0.encoder.stop() }
        onVideoClientsChanged?(0)
    }

    func setPublisherOnline(_ online: Bool) {
        let json = #"{"type":"publisher","online":\#(online ? "true" : "false")}"#
        lock.lock()
        let copy = clients
        if !online {
            for lane in lanes.values {
                lane.lastConfig = nil
                lane.refreshUntil = ProcessInfo.processInfo.systemUptime + 1
                lane.encoder.resetConfigFlag()
            }
        }
        lock.unlock()
        copy.forEach { _ = $0.session.sendText(json) }
    }

    // Called from the existing health timer, never from the frame hot path.
    func samplePowerState() {
        let process = ProcessInfo.processInfo
        let state: String
        switch process.thermalState {
        case .nominal: state = "nominal"
        case .fair: state = "fair"
        case .serious: state = "serious"
        case .critical: state = "critical"
        @unknown default: state = "unknown"
        }
        let lowPower = process.isLowPowerModeEnabled
        guard lock.`try`() else { return }
        thermalState = state
        lowPowerMode = lowPower
        conserving = lowPower || state == "serious" || state == "critical"
        lock.unlock()
    }

    var captureSavings: [String: Any] {
        guard lock.`try`() else { return ["busy": true] }
        defer { lock.unlock() }
        return ["thermalState": thermalState, "lowPowerMode": lowPowerMode,
                "savedRenders": savedRenders, "conserving": conserving]
    }

    // Main thread: never wait on the encoder. A busy or changing stream
    // falls back to the original capture path.
    func shouldRender() -> Bool {
        guard lock.`try`() else { return true }
        defer { lock.unlock() }
        if clients.isEmpty { return false }
        guard !hasFocusClient, !encodeScheduled, !targetsByLane.isEmpty else { return true }
        let now = ProcessInfo.processInfo.systemUptime
        for key in targetsByLane.keys {
            guard let lane = lanes[key],
                  lane.clock.canOmitCapture(at: now, profile: lane.profile,
                      protectedUntil: max(interactionUntil, lane.refreshUntil),
                      lastOutput: lane.lastEncoded, lastDuplicate: lane.lastDuplicate,
                      conserving: conserving) else { return true }
        }
        savedRenders &+= 1
        return false
    }

    func encode(buffer: CVPixelBuffer, presentationTime: CMTime) {
        // 采集在主线程；缩放+双路编码挪到 encodeQueue，latest-wins，避免墙流拖死大窗/主线程
        lock.lock()
        capturedCount &+= 1
        lastInput = ProcessInfo.processInfo.systemUptime
        pendingEncode = (buffer, presentationTime)
        let needSchedule = !encodeScheduled
        if needSchedule { encodeScheduled = true }
        lock.unlock()
        guard needSchedule else { return }
        encodeQueue.async { [weak self] in self?.drainEncode() }
    }

    private func drainEncode() {
        while autoreleasepool(invoking: { self.drainOneFrame() }) {}
    }

    private func drainOneFrame() -> Bool {
        lock.lock()
        guard let pending = pendingEncode else {
            encodeScheduled = false
            lock.unlock()
            return false
        }
        pendingEncode = nil
        frameSerial += 1
        let serial = frameSerial
        noteInputFrameLocked()
        let active = targetsByLane
        let hasFocus = hasFocusClient
        var work: [Lane] = []
        var toStart: [Lane] = []
        for (key, group) in active {
            let existed = lanes[key] != nil
            guard let lane = lanes[key] ?? ensureLaneLocked(group[0].profile) else { continue }
            if !existed { toStart.append(lane) }
            if lane.clock.consume(at: ProcessInfo.processInfo.systemUptime, fps: lane.profile.frameRate) {
                lane.lastEmitSerial = serial
                work.append(lane)
            }
        }
        // 有大窗时停编墙流：双路 VT/缩放会把 30fps 拖到 ~20（LAN 直连时墙+大窗会同时挂上 tipa）
        var toPark: [Lane] = []
        if work.contains(where: { !$0.profile.isWall }) {
            toPark = lanes.values.filter { $0.profile.isWall && $0.started }
            work = work.filter { !$0.profile.isWall }
        } else {
            // 仅墙：仍优先稳定出帧顺序
            work.sort { $0.profile.key < $1.profile.key }
        }
        lock.unlock()

        // start 必须在 unlock 之后，否则 VT 回调抢锁死锁 → /api/info 永久卡住
        toPark.forEach { $0.parkEncoder() }
        toStart.forEach { $0.startIfNeeded() }
        work.forEach { $0.startIfNeeded() }

        let buffer = pending.0
        let presentationTime = pending.1
        for lane in work {
            let buf: CVPixelBuffer
            if CVPixelBufferGetWidth(buffer) == lane.encodeW,
               CVPixelBufferGetHeight(buffer) == lane.encodeH
            {
                buf = buffer
            } else if let scaled = PixelBufferScaler.scale(buffer, width: lane.encodeW, height: lane.encodeH) {
                buf = scaled
            } else {
                continue
            }
            if lane.profile.isWall {
                let now = ProcessInfo.processInfo.systemUptime
                lock.lock()
                let bypass = hasFocus || now < interactionUntil || now < lane.refreshUntil
                    || lane.lastEncoded == 0 || now - lane.lastSubmit > 1.5
                lock.unlock()
                if lane.skipDuplicate(buf, at: now, bypass: bypass) {
                    lock.lock()
                    let stillIdle = now >= interactionUntil && now >= lane.refreshUntil
                    if stillIdle {
                        lane.lastDuplicate = now
                        lane.skipCount &+= 1
                        duplicateSkips &+= 1
                    }
                    lock.unlock()
                    if stillIdle { continue }
                }
            }
            lock.lock()
            // A changed frame or a heartbeat ends the tighter idle window.
            lane.lastDuplicate = 0
            lane.lastSubmit = ProcessInfo.processInfo.systemUptime
            lock.unlock()
            lane.encoder.encode(buffer: buf, presentationTime: presentationTime)
        }
        return true
    }

    private func noteInputFrameLocked() {
        let now = CFAbsoluteTimeGetCurrent()
        if inputRateWindowStart == 0 { inputRateWindowStart = now }
        inputRateCount += 1
        let elapsed = now - inputRateWindowStart
        if elapsed >= 1.0 {
            measuredInputHz = Double(inputRateCount) / elapsed
            inputRateWindowStart = now
            inputRateCount = 0
        }
    }

    /// lane: `wall` | `foreground` | `all`（默认 all）
    func requestKeyframe(lane: String = "all") {
        lock.lock()
        let want = lane.lowercased()
        let targets: [Lane]
        if want == "wall" {
            targets = lanes.values.filter { $0.profile.isWall }
        } else if want == "foreground" || want == "focus" {
            targets = lanes.values.filter { !$0.profile.isWall }
        } else {
            targets = Array(lanes.values)
        }
        let until = ProcessInfo.processInfo.systemUptime + 1
        targets.forEach { $0.refreshUntil = until }
        lock.unlock()
        targets.forEach { $0.encoder.forceKeyFrame() }
    }

    func recycleEncoder(reason: String) {
        NSLog("[Publisher] recycleEncoder %@", reason)
        lock.lock()
        // 无观众：只拆 VT，禁止 ensureLane(defaults) 造幽灵车道
        if clients.isEmpty {
            let old = Array(lanes.values)
            lanes.removeAll()
            pendingEncode = nil
            encodeScheduled = false
            refreshSessionSnapLocked()
            lock.unlock()
            old.forEach { $0.encoder.stop() }
            return
        }
        let profiles = Array(Set(clients.map(\.profile)))
        let old = Array(lanes.values)
        lanes.removeAll()
        pendingEncode = nil
        encodeScheduled = false
        for c in clients {
            c.pendingVideo = nil
            c.pendingIsKeyframe = false
            c.congested = false
        }
        var fresh: [Lane] = []
        for p in profiles {
            if let lane = ensureLaneLocked(p) { fresh.append(lane) }
        }
        refreshSessionSnapLocked()
        lock.unlock()
        // 先停旧编码器再启新车道，利于 phys_footprint 回落
        old.forEach { $0.encoder.stop() }
        fresh.forEach { $0.startIfNeeded() }
        requestKeyframe()
    }

    /// 无观众：只拆车道/停 VT，禁止 ensureLane（recycleEncoder 空闲会新建默认车道）。
    func releaseEncodersIdle() {
        lock.lock()
        // 取快照后可能已有新观众，必须在锁内复查。
        guard clients.isEmpty else {
            lock.unlock()
            return
        }
        let old = Array(lanes.values)
        lanes.removeAll()
        pendingEncode = nil
        encodeScheduled = false
        refreshSessionSnapLocked()
        lock.unlock()
        old.forEach { $0.encoder.stop() }
    }

    /// 对齐样板 releaseUnusedMemory 的发送侧：丢掉积压帧
    func discardPendingFrames() {
        lock.lock()
        pendingEncode = nil
        encodeScheduled = false
        for c in clients {
            c.pendingVideo = nil
            c.pendingIsKeyframe = false
        }
        lock.unlock()
    }

    /// 保留关键帧和正在写入的数据。丢弃旧差分帧后等待新的关键帧。
    func discardBacklogForPressure() {
        lock.lock()
        pendingEncode = nil
        var dropped = false
        for client in clients where client.pendingVideo != nil && !client.pendingIsKeyframe {
            client.pendingVideo = nil
            client.congested = true
            dropped = true
        }
        lock.unlock()
        if dropped { requestKeyframe() }
    }

    var unchangedSkips: Int {
        guard lock.`try`() else { return 0 }
        defer { lock.unlock() }
        return duplicateSkips
    }

    func noteInteraction() {
        // Touch delivery must never wait for video. Changed pixels also wake the stream.
        guard lock.`try`() else { return }
        interactionUntil = ProcessInfo.processInfo.systemUptime + 1
        lock.unlock()
    }

    func noteCaptureFailure() {
        guard lock.`try`() else { return }
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        lastCaptureFailure = now
    }

    /// 仅当同一批观众仍在且该路持续有输入、无输出时，才重建该路。
    func recoverOutput(key: String, epoch: Int, onAttempt: @escaping () -> Void) {
        guard lock.`try`() else { return }
        defer { lock.unlock() }
        guard let lane = lanes[key], audienceEpoch == epoch else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lane.lastRecovery >= 60 else { return }
        lane.lastRecovery = now
        lane.encoder.recoverIfNeeded { [weak self, weak lane] in
            guard let self, let lane, self.lock.`try`() else { return false }
            defer { self.lock.unlock() }
            let t = ProcessInfo.processInfo.systemUptime
            guard self.audienceEpoch == epoch, self.lanes[key] === lane,
                  self.clients.contains(where: { $0.profile.key == key }),
                  !(lane.profile.isWall && self.clients.contains(where: { !$0.profile.isWall })),
                  t - lane.lastSubmit < 5, t - lane.lastEncoded >= 5 else { return false }
            lane.lastConfig = nil
            lane.refreshUntil = t + 1
            onAttempt()
            return true
        }
    }

    // sendBinary 成功只代表本机套接字写完，无法证明电脑已解码。
    // capturing=false（capture=off）时不得报 capture-stalled：无客户端或主动关采集都是预期空闲。
    func videoHealth(capturing: Bool = true) -> [String: Any] {
        guard lock.`try`() else { return ["state": "busy", "clients": 0, "capturing": capturing] }
        defer { lock.unlock() }
        guard !clients.isEmpty else {
            return ["state": "idle", "clients": 0, "capturing": capturing]
        }
        let now = ProcessInfo.processInfo.systemUptime
        let focus = clients.contains { !$0.profile.isWall }
        var streams: [[String: Any]] = []
        var states = Set<String>()
        for client in clients {
            let lane = lanes[client.profile.key]
            func age(_ t: TimeInterval) -> Int {
                t < client.attachedAt ? -1 : Int(max(0, now - t) * 1000)
            }
            func recent(_ t: TimeInterval) -> Bool { t >= client.attachedAt && now - t < 5 }
            let state: String
            if focus && client.profile.isWall { state = "parked" }
            else if !capturing { state = "idle" }
            else if now - client.attachedAt < 5 && client.lastWrite == 0 { state = "starting" }
            else if recent(lastCaptureFailure) && lastCaptureFailure >= lastInput - 0.1 { state = "capture-errors" }
            else if !recent(lastInput) { state = "capture-stalled" }
            else if !recent(lane?.lastSubmit ?? 0) { state = "encoder-input-stalled" }
            else if !recent(lane?.lastEncoded ?? 0) { state = "encoder-output-stalled" }
            else if !recent(client.lastWrite) { state = "send-stalled" }
            else if client.congested { state = "backpressure" }
            else { state = "flowing" }
            states.insert(state)
            streams.append([
                "lane": client.profile.key, "state": state, "congested": client.congested,
                "duplicateSkips": lane?.skipCount ?? 0,
                "captureAgeMs": age(lastInput), "submitAgeMs": age(lane?.lastSubmit ?? 0),
                "encodedAgeMs": age(lane?.lastEncoded ?? 0), "writeAgeMs": age(client.lastWrite)
            ])
        }
        return ["state": states.sorted().joined(separator: ","), "clients": clients.count, "streams": streams,
                "epoch": audienceEpoch, "captured": capturedCount, "encoded": encodedCount, "written": writtenCount,
                "capturing": capturing]
    }

    var videoHealth: [String: Any] { videoHealth(capturing: true) }

    func applyDefaultsFromSettings() {
        let d = VideoSettingsStore.shared.defaults
        lock.lock()
        var needRecycle = false
        let pressure = VideoSettingsStore.shared.isPressureTrimmed
        for c in clients {
            let next = c.requested.isWall ? c.requested.limitedForPressure(pressure) : d.limitedForPressure(pressure)
            if c.profile.key != next.key { needRecycle = true }
            c.profile = next
        }
        if needRecycle { refreshSessionSnapLocked() }
        lock.unlock()
        // 参数未变则不重建编码器（避免画质风暴）
        if needRecycle {
            recycleEncoder(reason: "video-settings")
        }
    }

    /// ABR 热更新：前景跟 settings；墙流按自身档位 × permille（小窗背压也要降峰）
    private func applyEffectiveBitrateToLanesLocked() {
        let permille = VideoSettingsStore.shared.networkBitratePermilleValue()
        let d = VideoSettingsStore.shared.defaults
        for lane in lanes.values {
            if lane.profile.isWall {
                let br = max(400_000, lane.profile.bitrateBps * permille / 1000)
                lane.encoder.updateRate(bitrateBps: br, frameRate: lane.profile.frameRate)
            } else {
                lane.encoder.updateRate(bitrateBps: d.bitrateBps, frameRate: d.frameRate)
            }
        }
    }

    /// 对齐官方 networkBitratePermille：有客户端背压则降码率，恢复后抬回
    private func refreshNetworkBitrateLocked(nowMs: UInt64) {
        let anyCongested = clients.contains(where: \.congested)
        let cur = VideoSettingsStore.shared.networkBitratePermilleValue()
        if anyCongested {
            let next = max(400, cur - 150)
            if next != cur {
                VideoSettingsStore.shared.setNetworkBitratePermille(next)
                applyEffectiveBitrateToLanesLocked()
            }
            return
        }
        // 连续健康 ≥2s 再抬升，避免抖动
        if clients.contains(where: { $0.healthySinceMs != 0 && nowMs &- $0.healthySinceMs >= 2000 }), cur < 1000 {
            let next = min(1000, cur + 100)
            VideoSettingsStore.shared.setNetworkBitratePermille(next)
            applyEffectiveBitrateToLanesLocked()
        }
    }

    /// 对齐 discardUnsentVideo：发送前丢掉未开写的旧视频帧；关键帧清空积压
    private func enqueueOrSend(_ client: Client, packet: Data, keyframe: Bool, lane: Lane?) {
        if keyframe {
            client.pendingVideo = nil
            client.pendingIsKeyframe = false
        } else if client.pendingVideo != nil {
            // 旧 delta 未发出 → 丢弃（官方 offset==0 的 video 帧）
            client.pendingVideo = nil
            client.pendingIsKeyframe = false
        }
        if client.session.sendBinary(packet) {
            writtenCount &+= 1
            client.lastWrite = ProcessInfo.processInfo.systemUptime
            client.congested = false
            if client.healthySinceMs == 0 {
                client.healthySinceMs = DispatchTime.now().uptimeNanoseconds / 1_000_000
            }
            return
        }
        client.congested = true
        client.healthySinceMs = 0
        // 发不动：只挂起最新一帧，等待下一轮或自然关键帧
        client.pendingVideo = packet
        client.pendingIsKeyframe = keyframe
        // 墙流优先等自然 1s GOP，避免每秒 force IDR 造成小窗规律卡顿；≥2s 仍堵再兜底
        requestKeyframeIfNeeded(client, lane: lane, urgent: keyframe)
    }

    private func requestKeyframeIfNeeded(_ client: Client, lane: Lane?, urgent: Bool) {
        let nowMs = DispatchTime.now().uptimeNanoseconds / 1_000_000
        let waitMs: UInt64 = client.profile.isWall ? 2000 : 1000
        guard urgent || nowMs &- client.lastKeyRequestMs >= waitMs else { return }
        client.lastKeyRequestMs = nowMs
        lane?.refreshUntil = ProcessInfo.processInfo.systemUptime + 1
        lane?.encoder.forceKeyFrame()
    }

    @discardableResult
    private func ensureLaneLocked(_ profile: VideoStreamProfile) -> Lane? {
        if let existing = lanes[profile.key] { return existing }
        let lane = Lane(profile: profile, sourceW: sourceW, sourceH: sourceH, owner: self)
        lanes[profile.key] = lane
        NSLog(
            "[Publisher] lane %@ %dx%d fps=%d br=%d",
            profile.key, lane.encodeW, lane.encodeH, profile.frameRate, profile.bitrateBps
        )
        return lane
    }

    /// 返回需要 stop 的车道（调用方在 unlock 后 stop）
    private func pruneLanesLocked() -> [Lane] {
        let live = Set(clients.map(\.profile.key))
        let drop = lanes.keys.filter { !live.contains($0) }
        var stopped: [Lane] = []
        for k in drop {
            if let lane = lanes.removeValue(forKey: k) {
                stopped.append(lane)
            }
        }
        return stopped
    }

    private func broadcastConfig(_ avcC: Data, laneKey: String) {
        lock.lock()
        let targets = targetsByLane[laneKey] ?? []
        lock.unlock()
        let packet = PHB1.packet(flags: .configuration, timestampUs: 0, payload: avcC)
        for c in targets {
            _ = c.session.sendBinary(packet)
        }
    }

    private func broadcastFrame(avcc: Data, keyframe: Bool, timestampUs: UInt64, laneKey: String) {
        onTimestampUs?(timestampUs)
        let packet = PHB1.packet(flags: keyframe ? .keyframe : .delta, timestampUs: timestampUs, payload: avcc)
        lock.lock()
        let targets = targetsByLane[laneKey] ?? []
        let lane = lanes[laneKey]
        encodedCount &+= 1
        lane?.lastEncoded = ProcessInfo.processInfo.systemUptime
        let nowMs = DispatchTime.now().uptimeNanoseconds / 1_000_000
        for c in targets {
            // 先尝试刷出挂起帧（discardUnsent 后只留最新）
            if let pending = c.pendingVideo {
                if c.session.sendBinary(pending) {
                    writtenCount &+= 1
                    c.lastWrite = ProcessInfo.processInfo.systemUptime
                    c.pendingVideo = nil
                    c.pendingIsKeyframe = false
                    c.congested = false
                    if c.healthySinceMs == 0 { c.healthySinceMs = nowMs }
                } else {
                    c.congested = true
                    c.healthySinceMs = 0
                }
            }
            if c.congested && !keyframe {
                // discardUnsent：背压期间丢掉未发出的旧 delta，避免排队变旧画面
                if c.pendingVideo != nil, !c.pendingIsKeyframe {
                    c.pendingVideo = nil
                }
                // dropUntilKeyframe：等自然 GOP；墙流 ≥2s / 前景 ≥1s 仍堵再 force
                requestKeyframeIfNeeded(c, lane: lane, urgent: false)
                continue
            }
            enqueueOrSend(c, packet: packet, keyframe: keyframe, lane: lane)
        }
        refreshNetworkBitrateLocked(nowMs: nowMs)
        lock.unlock()
    }
}

enum PixelBufferScaler {
    private static let lock = NSLock()
    /// 关掉中间缓存，避免空闲后 Metal/CI 仍占 phys_footprint
    private static var ci = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false,
    ])
    /// 按尺寸复用池，避免每帧 CVPixelBufferCreate 顶高 phys_footprint
    private static var pools: [Int64: CVPixelBufferPool] = [:]

    // 重连、切换分辨率时不长期保留每种尺寸的 IOSurface。
    private static var recentSizes: [Int64] = []

    static func scale(_ src: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer? {
        let w = max(2, width - (width % 2))
        let h = max(2, height - (height % 2))
        guard let dst = makeBuffer(width: w, height: h) else { return nil }
        let image = CIImage(cvPixelBuffer: src)
        let sx = CGFloat(w) / CGFloat(CVPixelBufferGetWidth(src))
        let sy = CGFloat(h) / CGFloat(CVPixelBufferGetHeight(src))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        lock.lock()
        let ctx = ci
        lock.unlock()
        ctx.render(scaled, to: dst)
        return dst
    }

    /// 空闲停采时丢掉缩放池。不重建 CIContext（每分钟 new Metal 上下文会顶 footprint）。
    static func releasePools() {
        lock.lock()
        guard !pools.isEmpty else { lock.unlock(); return }
        pools.removeAll(keepingCapacity: false)
        recentSizes.removeAll()
        let context = ci
        lock.unlock()
        context.clearCaches()
    }

    private static func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        let key = (Int64(width) << 32) | Int64(height)
        lock.lock()
        var pool = pools[key]
        if pool == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            let poolAttrs: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 2]
            var created: CVPixelBufferPool?
            let st = CVPixelBufferPoolCreate(
                kCFAllocatorDefault, poolAttrs as CFDictionary, attrs as CFDictionary, &created
            )
            if st == kCVReturnSuccess, let created {
                pools[key] = created
                pool = created
            }
        }
        if pool != nil {
            recentSizes.removeAll { $0 == key }
            recentSizes.append(key)
            if recentSizes.count > 3 { pools.removeValue(forKey: recentSizes.removeFirst()) }
        }
        let use = pool
        lock.unlock()
        guard let use else { return nil }
        var dst: CVPixelBuffer?
        let aux: [String: Any] = [kCVPixelBufferPoolAllocationThresholdKey as String: 4]
        let st = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
            kCFAllocatorDefault, use, aux as CFDictionary, &dst
        )
        return st == kCVReturnSuccess ? dst : nil
    }
}
