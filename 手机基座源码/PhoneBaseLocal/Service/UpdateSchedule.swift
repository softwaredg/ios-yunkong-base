import Foundation

/// 单调时钟控制轮询。安装器已经接收的版本不重复打开，仍可手动重试。
struct UpdateSchedule {
    private(set) var due: TimeInterval = 0
    private(set) var waitingForForeground = false
    private var failures = 0
    private(set) var busy = false

    mutating func begin(now: TimeInterval, foreground: Bool, allowed: Bool) -> Bool {
        guard allowed, !busy, now >= due, foreground || !waitingForForeground else { return false }
        busy = true
        waitingForForeground = false
        return true
    }

    enum Outcome { case checked, retry, foreground, deferred }

    mutating func finish(_ outcome: Outcome, now: TimeInterval) {
        busy = false
        waitingForForeground = outcome == .foreground
        switch outcome {
        case .checked:
            failures = 0
            due = now + 1800
        case .retry:
            due = now + [60.0, 300, 900, 1800][failures]
            failures = min(failures + 1, 3)
        case .foreground: due = now
        case .deferred: due = now + 30
        }
    }

    static func accepts(version: String, url: String, digest: String) -> Bool {
        version.range(of: #"^[0-9]{1,6}(\.[0-9]{1,6}){2}$"#, options: .regularExpression) != nil
            && url == "https://touping.facaishu.vip/releases/PhoneBase_\(version).tipa"
            && digest.utf8.count == 64 && digest.allSatisfy { $0.isHexDigit }
    }
}
