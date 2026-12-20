import Foundation
import UIKit

final class ControlHub {
    private let deviceId: String
    private var width: Int
    private var height: Int
    private var revision: Int
    /// UIInterfaceOrientation rawValue：1/2 竖，3/4 横
    private var orientation: Int
    private let injector: TouchInjector
    private let textAvailable: Bool
    private let keyboardAvailable: Bool
    private let lock = NSLock()
    private var touch = TouchOwner()
    private var sessions: [WebSocketSession] = []
    var onPointer: (() -> Void)?
    var latestFrameTimestampUs: UInt64 = 0

    /// 控制通道会话数（空闲时放慢 orientation 轮询）
    var sessionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sessions.count
    }

    init(
        deviceId: String,
        width: Int,
        height: Int,
        revision: Int,
        orientation: Int = 1,
        injector: TouchInjector = LogTouchInjector(),
        textAvailable: Bool = false,
        keyboardAvailable: Bool = false
    ) {
        self.deviceId = deviceId
        self.width = width
        self.height = height
        self.revision = revision
        self.orientation = orientation
        self.injector = injector
        self.textAvailable = textAvailable
        self.keyboardAvailable = keyboardAvailable
    }

    /// 手机 → PC：广播剪贴板文本（运行日志「复制」等）
    func broadcastClipboard(_ raw: String) {
        let text = String(raw.prefix(256_000))
        guard !text.isEmpty else { return }
        lock.lock()
        let copy = sessions
        lock.unlock()
        let body: [String: Any] = ["type": "clipboard", "text": text]
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let payload = String(data: data, encoding: .utf8)
        else { return }
        copy.forEach { $0.sendText(payload) }
    }

    /// 手机横竖变化 → revision++ 并广播 geometry，桌面窗据此自动旋转
    func publishOrientation(_ next: Int, force: Bool = false) {
        guard (1 ... 8).contains(next) else { return }
        lock.lock()
        guard force || next != orientation else {
            lock.unlock()
            return
        }
        orientation = next
        revision += 1
        let geo = geometryDictLocked()
        let copy = sessions
        lock.unlock()
        let body: [String: Any] = ["type": "geometry", "geometry": geo]
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let text = String(data: data, encoding: .utf8)
        else { return }
        copy.forEach { $0.sendText(text) }
    }

    func attach(_ session: WebSocketSession, usb: Bool = false) {
        lock.lock()
        sessions.append(session)
        lock.unlock()

        let ready: [String: Any] = [
            "type": "ready",
            "protocol": "phonebase-control",
            "version": 1,
            "deviceId": deviceId,
            "controlAvailable": true,
            "homeAvailable": true,
            "textAvailable": textAvailable,
            "keyboardAvailable": keyboardAvailable,
            "binaryPointer": true,
            "geometry": geometryDict(),
        ]
        if let data = try? JSONSerialization.data(withJSONObject: ready),
           let text = String(data: data, encoding: .utf8) {
            session.sendText(text)
        }

        session.onText = { [weak self, weak session] text in
            guard let self, let session else { return }
            self.handle(text: text, session: session, usb: usb)
        }
        session.onBinary = { [weak self, weak session] data in
            guard let self, let session else { return }
            self.handleBinary(data, session: session, usb: usb)
        }
        session.onClose = { [weak self, weak session] in
            guard let self, let session else { return }
            self.lock.lock()
            self.sessions.removeAll { $0 === session }
            if let transport = self.touch.release(session) {
                self.injector.pointer(usb: transport, action: "cancel", x: 0, y: 0)
            }
            self.lock.unlock()
        }
    }

    func detachAll() {
        lock.lock()
        let copy = sessions
        sessions.removeAll()
        if let transport = touch.releaseAll() {
            injector.pointer(usb: transport, action: "cancel", x: 0, y: 0)
        }
        lock.unlock()
        copy.forEach { $0.close() }
    }

    private func geometryDict() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return geometryDictLocked()
    }

    private func geometryDictLocked() -> [String: Any] {
        [
            "width": width,
            "height": height,
            "sourceWidth": width,
            "sourceHeight": height,
            "orientation": orientation,
            "revision": revision,
            "changedAtUs": Int(Date().timeIntervalSince1970 * 1_000_000),
        ]
    }

    // Serialize ownership changes with disconnect. The injector only schedules HID work.
    private func routePointer(_ session: WebSocketSession, usb: Bool, action: String, x: Double, y: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard sessions.contains(where: { $0 === session }) else { return }
        if action == "down", let previous = touch.releaseAll() {
            injector.pointer(usb: previous, action: "cancel", x: 0, y: 0)
        }
        guard touch.accept(session, usb: usb, action: action) else { return }
        injector.pointer(usb: usb, action: action, x: x, y: y)
    }

    /// 二进制 pointer：`P1` + action u8 + x f32 LE + y f32 LE（共 11 字节）
    /// action: 0=up 1=down 2=move 3=cancel
    private func handleBinary(_ data: Data, session: WebSocketSession, usb: Bool) {
        guard data.count >= 11, data[0] == 0x50, data[1] == 0x31 else { return }
        let actionCode = data[2]
        guard let x = Self.readF32LE(data, 3), let y = Self.readF32LE(data, 7) else { return }
        let action: String
        switch actionCode {
        case 0: action = "up"
        case 1: action = "down"
        case 2: action = "move"
        case 3:
            routePointer(session, usb: usb, action: "cancel", x: 0, y: 0)
            return
        default:
            return
        }
        guard x.isFinite, y.isFinite, x >= 0, x <= 1, y >= 0, y <= 1 else { return }
        routePointer(session, usb: usb, action: action, x: Double(x), y: Double(y))
        onPointer?()
    }

    private static func readF32LE(_ data: Data, _ offset: Int) -> Float? {
        guard offset + 4 <= data.count else { return nil }
        var bits: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &bits) { buf in
            data.copyBytes(to: buf, from: offset ..< (offset + 4))
        }
        return Float(bitPattern: UInt32(littleEndian: bits))
    }

    private func handle(text: String, session: WebSocketSession, usb: Bool) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String
        else { return }

        switch type {
        case "keepalive":
            return
        case "pointer":
            let action = obj["action"] as? String ?? ""
            let seq = intVal(obj["seq"]) ?? 0
            if action == "cancel" {
                // 必须抬指：样板 cancelGesture；旧逻辑只 ack 会幽灵按住 / 悬浮球拖丢
                routePointer(session, usb: usb, action: "cancel", x: 0, y: 0)
                ack(session, seq: seq, ok: true)
                return
            }
            // JSONSerialization 数字是 NSNumber，不能 as? Double
            guard let x = doubleVal(obj["x"]), let y = doubleVal(obj["y"]),
                  x >= 0, x <= 1, y >= 0, y <= 1
            else {
                ack(session, seq: seq, ok: false, error: "bad coords")
                return
            }
            routePointer(session, usb: usb, action: action, x: x, y: y)
            onPointer?()
            // move 高频：不 ack，少一半往返，滑动更跟手
            if action != "move" {
                ack(session, seq: seq, ok: true)
            }
        case "button":
            let seq = intVal(obj["seq"]) ?? 0
            let btn = (obj["button"] as? String ?? "").lowercased()
            if btn == "home" {
                injector.pressHome()
                DispatchQueue.main.async {
                    BaseRuntime.shared.forceShellPortraitAfterHome()
                }
                ack(session, seq: seq, ok: true)
            } else if btn == "app-switcher" || btn == "task-switcher" {
                injector.pressAppSwitcher()
                ack(session, seq: seq, ok: true)
            } else if btn == "power" || btn == "lock" {
                injector.pressPower()
                ack(session, seq: seq, ok: true)
            } else if btn == "volumeup" || btn == "volume+" {
                injector.pressVolumeUp()
                ack(session, seq: seq, ok: true)
            } else if btn == "volumedown" || btn == "volume-" {
                injector.pressVolumeDown()
                ack(session, seq: seq, ok: true)
            } else {
                ack(session, seq: seq, ok: false, error: "unsupported button")
            }
        case "home":
            let seq = intVal(obj["seq"]) ?? 0
            injector.pressHome()
            DispatchQueue.main.async {
                BaseRuntime.shared.forceShellPortraitAfterHome()
            }
            ack(session, seq: seq, ok: true)
        case "app-switcher":
            let seq = intVal(obj["seq"]) ?? 0
            injector.pressAppSwitcher()
            ack(session, seq: seq, ok: true)
        case "text":
            let seq = intVal(obj["seq"]) ?? 0
            let text = obj["text"] as? String ?? ""
            guard !text.isEmpty, text.utf8.count <= 4096 else {
                ack(session, seq: seq, ok: false, error: "bad text")
                return
            }
            injector.injectText(text)
            ack(session, seq: seq, ok: true)
        case "key":
            let seq = intVal(obj["seq"]) ?? 0
            let key = obj["key"] as? String ?? ""
            let allowed: Set<String> = ["backspace", "enter", "tab", "escape", "left", "right", "up", "down"]
            guard allowed.contains(key) else {
                ack(session, seq: seq, ok: false, error: "unsupported key")
                return
            }
            injector.injectKey(key)
            ack(session, seq: seq, ok: true)
        case "prepare-update":
            let seq = intVal(obj["seq"]) ?? 0
            guard let version = obj["version"] as? String, let sha = obj["sha256"] as? String else {
                ack(session, seq: seq, ok: false, error: "缺少更新清单")
                return
            }
            VerifiedUpdate.prepare(version: version, lan: obj["lanUrl"] as? String, expected: sha) { [weak self, weak session] result in
                guard let self, let session else { return }
                switch result {
                case .failure(let error):
                    self.ack(session, seq: seq, ok: false, error: error.localizedDescription)
                case .success(let package):
                    // Keep the serving process alive until the installer receives every byte.
                    VerifiedUpdate.afterRead(package) {
                        DispatchQueue.global(qos: .userInitiated).async {
                            HelperLauncher.armPostUpdate(expectVersion: version)
                        }
                    }
                    TipaSelfUpdate.openTrollStoreInstall(tipaHttpsURL: package.url) { ok in
                        self.ack(session, seq: seq, ok: ok, error: ok ? nil : "打开失败，请用基座内的分享安装包")
                    }
                }
            }
        case "open-url":
            // PC「更新基座」：直接跳巨魔，不经 Safari；ack 以系统 open 结果为准
            let seq = intVal(obj["seq"]) ?? 0
            let raw = (obj["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard raw.utf8.count <= 8192, let url = URL(string: raw), Self.allowedOpenURL(url) else {
                ack(session, seq: seq, ok: false, error: "bad url")
                return
            }
            let needArm = (url.scheme ?? "").lowercased() == "apple-magnifier"
            let parsedVer = TipaSelfUpdate.versionFromInstallURL(url) ?? ""
            // 无论主进程/Helper：先落装后标记，避免 Never 自动装抢在 arm 前。
            // Helper 可直接完整武装（不掐口）；主进程完整 arm 会 stop 听口，放到 open 成功后再做。
            if needArm {
                let expect = parsedVer.isEmpty ? "pending" : parsedVer
                UpdateMarker.write(expectVersion: expect, baselineLocal: TipaSelfUpdate.localVersion)
                ServeIntent.set(true)
                if ProcessRole.isHelper {
                    HelperLauncher.armPostUpdate(expectVersion: parsedVer)
                }
            }
            TipaSelfUpdate.openTrollStore(url: url) { [weak self, weak session] ok in
                guard let self else { return }
                if ok {
                    AppRunLog.shared.append("控制通道打开巨魔 scheme=\(url.scheme ?? "?")")
                    if let session { self.ack(session, seq: seq, ok: true) }
                    if needArm, !ProcessRole.isHelper {
                        DispatchQueue.global(qos: .userInitiated).async {
                            HelperLauncher.armPostUpdate(expectVersion: parsedVer)
                        }
                    }
                } else {
                    AppRunLog.shared.append("控制通道打开失败 scheme=\(url.scheme ?? "?")")
                    if needArm {
                        UpdateMarker.clear()
                    }
                    if let session { self.ack(session, seq: seq, ok: false, error: "open failed") }
                }
            }
        default:
            break
        }
    }

    /// 仅允许巨魔 install / 本应用唤起，避免被当成任意 URL 跳板
    private static func allowedOpenURL(_ url: URL) -> Bool {
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "apple-magnifier" {
            // apple-magnifier://install?url=…
            let host = (url.host ?? "").lowercased()
            let path = url.path.lowercased()
            return host == "install" || path == "/install" || path.hasSuffix("/install")
        }
        if scheme == "phonebase" { return true }
        return false
    }

    private func doubleVal(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let n = any as? NSNumber { return n.doubleValue }
        return nil
    }

    private func intVal(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let n = any as? NSNumber { return n.intValue }
        return nil
    }

    private func ack(_ session: WebSocketSession, seq: Int, ok: Bool, error: String? = nil) {
        var body: [String: Any] = ["type": "ack", "seq": seq, "ok": ok]
        if let error { body["error"] = error }
        if let data = try? JSONSerialization.data(withJSONObject: body),
           let text = String(data: data, encoding: .utf8) {
            session.sendText(text)
        }
    }
}
