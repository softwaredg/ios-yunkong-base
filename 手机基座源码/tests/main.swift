// macOS host checks. Use an isolated temporary home for the service flags.
import Foundation
import Darwin

enum ProcessRole {
    static var forceServe = false
    static let dataHomePath: String? = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString).path
}

let home = ProcessRole.dataHomePath!
try FileManager.default.createDirectory(atPath: home + "/Library", withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: home) }
ServeIntent.set(true)
precondition(ServeIntent.shouldServe)
ServeIntent.setHandoff(true)
precondition(ServeIntent.handingOff)
let flag = home + "/Library/phonebase-handoff.flag"
try String(ProcessInfo.processInfo.systemUptime - 16).write(toFile: flag, atomically: true, encoding: .utf8)
precondition(!ServeIntent.handingOff)
ProcessRole.forceServe = true
ServeIntent.set(false)
precondition(!ServeIntent.shouldServe && ServeIntent.userStoppedBefore)
ServeIntent.set(true)
precondition(ServeIntent.shouldServe && !ServeIntent.userStoppedBefore)

let wall = VideoStreamProfile(profile: "wall", maxDimension: 768, frameRate: 20, bitrateBps: 4_000_000)
let small = wall.limitedForPressure(true)
precondition(small.maxDimension == 384 && small.frameRate == 15 && small.bitrateBps == 1_500_000)
precondition(wall.limitedForPressure(false) == wall)
let focus = VideoStreamProfile.foregroundDefault.limitedForPressure(true)
precondition(focus.maxDimension == 720 && focus.frameRate == 30 && focus.bitrateBps == 3_000_000)
let low = VideoStreamProfile(profile: "wall", maxDimension: 192, frameRate: 10, bitrateBps: 500_000)
precondition(low.limitedForPressure(true) == low)

// Exercise immediate peer close, local shutdown while recv blocks, and a close
// frame arriving in the same read as the HTTP upgrade. Exactly one callback.
for i in 0..<300 {
    autoreleasepool {
        var pair: [Int32] = [-1, -1]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let session = WebSocketSession(socketFd: pair[0])
        let done = DispatchSemaphore(value: 0)
        session.onClose = { done.signal() }
        if i % 3 == 0 { Darwin.close(pair[1]) }
        session.start(initial: i % 3 == 2 ? Data([0x88, 0]) : Data())
        if i % 3 == 1 {
            usleep(1000)
            session.close()
            session.close()
        }
        precondition(done.wait(timeout: .now() + 2) == .success)
        precondition(!session.isOpen)
        precondition(done.wait(timeout: .now()) == .timedOut)
        if i % 3 != 0 { Darwin.close(pair[1]) }
    }
}
print("Service intent, pressure profiles and 300 socket cycles passed")
var schedule = UpdateSchedule()
precondition(!schedule.begin(now: 0, foreground: true, allowed: false))
precondition(schedule.begin(now: 0, foreground: false, allowed: true))
precondition(!schedule.begin(now: 1, foreground: true, allowed: true))
schedule.finish(.foreground, now: 2)
precondition(!schedule.begin(now: 3, foreground: false, allowed: true))
precondition(schedule.begin(now: 3, foreground: true, allowed: true))
schedule.finish(.retry, now: 4)
precondition(!schedule.begin(now: 63, foreground: true, allowed: true))
precondition(schedule.begin(now: 64, foreground: true, allowed: true))
schedule.finish(.checked, now: 65)
precondition(!schedule.begin(now: 1864, foreground: true, allowed: true))
precondition(schedule.begin(now: 1865, foreground: true, allowed: true))
let url = "https://touping.facaishu.vip/releases/PhoneBase_0.2.146.tipa"
let digest = String(repeating: "ab", count: 32)
precondition(UpdateSchedule.accepts(version: "0.2.146", url: url, digest: digest))
precondition(!UpdateSchedule.accepts(version: "0.2.145", url: url, digest: digest))
precondition(!UpdateSchedule.accepts(version: "0.2.146", url: url, digest: "abc"))
precondition(!UpdateSchedule.accepts(version: "0.2.146", url: url + "?test", digest: digest))
print("Automatic update scheduling and manifest checks passed")
