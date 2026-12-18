import AVFoundation
import Foundation

/// 锁屏/后台用静音循环播放占住 `audio` 后台模式，避免进程被挂起导致 11019 掉线。
final class BackgroundKeepAlive {
    static let shared = BackgroundKeepAlive()

    private var player: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []
    private var watchTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "cn.iosmirror.base.keepalive")
    /// 打断/系统回收后续播连续失败次数：4 拍（约 60s）仍播不动才重建 player
    private var watchPlayFailStreak = 0
    private var lastFailLogAt = Date.distantPast

    func start() {
        // 主 UI 与 Helper 都默认开保活：主 UI 切后台/锁屏后被挂起，同容器里的 Helper
        // 也会被一起回收，11019 不再响应，就出现「用着用着断开、只能手动打开基座」。
        // 关闭：defaults write <bundle> local.keepalive.enabled -bool NO
        let override = UserDefaults.standard.object(forKey: "local.keepalive.enabled") as? Bool
        let enabled = override ?? true
        guard enabled else {
            queue.async { [weak self] in self?.stopLocked() }
            return
        }
        queue.async { [weak self] in self?.startLocked(reason: "start") }
    }

    func stop() {
        queue.async { [weak self] in self?.stopLocked() }
    }

    private func startLocked(reason: String) {
        installObserversIfNeeded()
        startWatchIfNeeded()
        if let player, player.isPlaying {
            return
        }
        rebuildPlayer(reason: reason)
    }

    private func stopLocked() {
        if let t = watchTimer {
            t.cancel()
            watchTimer = nil
        }
        for o in observers {
            NotificationCenter.default.removeObserver(o)
        }
        observers.removeAll()
        player?.stop()
        player = nil
        watchPlayFailStreak = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func rebuildPlayer(reason: String) {
        player?.stop()
        player = nil
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true, options: [])
            let p = try AVAudioPlayer(data: Self.silentWav)
            p.numberOfLoops = -1
            p.volume = 0.01
            p.prepareToPlay()
            guard p.play() else {
                watchPlayFailStreak = 0
                logFailureThrottled("keepalive · play failed · \(reason)")
                return
            }
            player = p
            watchPlayFailStreak = 0
            NSLog("[KeepAlive] audio on reason=%@", reason)
            if reason != "start", reason != "watch-ok" {
                AppRunLog.shared.append("keepalive · restart · \(reason)")
            }
        } catch {
            watchPlayFailStreak = 0
            NSLog("[KeepAlive] start error: %@", error.localizedDescription)
            logFailureThrottled("keepalive · error · \(error.localizedDescription)")
        }
    }

    /// 音频被打断期间 watch 每 15s 重试一次；失败日志 60s 内只记一条，避免刷屏
    private func logFailureThrottled(_ line: String) {
        let now = Date()
        guard now.timeIntervalSince(lastFailLogAt) >= 60 else { return }
        lastFailLogAt = now
        AppRunLog.shared.append(line)
    }

    private func installObserversIfNeeded() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(
            nc.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: nil
            ) { [weak self] note in
                self?.queue.async {
                    guard let self else { return }
                    let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                        .flatMap { AVAudioSession.InterruptionType(rawValue: $0) }
                    if type == .ended {
                        self.rebuildPlayer(reason: "interruption-ended")
                    } else if type == .began {
                        // 打断中：保留 player 引用，不置 nil；ended 丢了还有 15s watch 续播。
                        // （原先直接置 nil，遇到只来 began 不回 ended 的系统事件保活就永久失效）
                        self.watchPlayFailStreak = 0
                    }
                }
            }
        )
        observers.append(
            nc.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.queue.async { self?.rebuildPlayer(reason: "media-reset") }
            }
        )
    }

    private func startWatchIfNeeded() {
        if watchTimer != nil { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        // 15s 一拍：保活一旦停掉，到系统挂起前必须能自愈（看门狗只在后台运行时有效）
        t.schedule(deadline: .now() + 15, repeating: 15)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if let player = self.player {
                if player.isPlaying {
                    self.watchPlayFailStreak = 0
                    return
                }
                // 先续播，勿每次 new AVAudioPlayer(data:) 拷贝 WAV
                if player.play() {
                    self.watchPlayFailStreak = 0
                    return
                }
                // 打断未结束（如通话中）先保留 player 每拍重试；连续 4 拍约 60s 再重建
                self.watchPlayFailStreak += 1
                if self.watchPlayFailStreak < 4 { return }
                self.watchPlayFailStreak = 0
            }
            self.rebuildPlayer(reason: "watch-not-playing")
        }
        t.resume()
        watchTimer = t
    }

    /// 约 0.1s 静音 PCM WAV（44100Hz mono 16-bit）
    private static let silentWav: Data = {
        let sampleRate: UInt32 = 44100
        let numSamples: UInt32 = 4410
        let dataSize = numSamples * 2
        var d = Data()
        d.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // RIFF
        d.append(UInt32(36 + dataSize).leData)
        d.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // WAVE
        d.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // fmt
        d.append(UInt32(16).leData)
        d.append(UInt16(1).leData) // PCM
        d.append(UInt16(1).leData) // mono
        d.append(sampleRate.leData)
        d.append(UInt32(sampleRate * 2).leData)
        d.append(UInt16(2).leData)
        d.append(UInt16(16).leData)
        d.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // data
        d.append(dataSize.leData)
        d.append(Data(count: Int(dataSize)))
        return d
    }()
}

private extension UInt16 {
    var leData: Data {
        var v = self.littleEndian
        return Data(bytes: &v, count: 2)
    }
}

private extension UInt32 {
    var leData: Data {
        var v = self.littleEndian
        return Data(bytes: &v, count: 4)
    }
}
