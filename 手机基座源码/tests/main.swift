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

for fps in [5, 8, 10, 12, 15, 20] {
    let request = ["profile": "wall", "frameRate": String(fps)]
    precondition(VideoStreamProfile.from(query: request, defaults: .foregroundDefault).frameRate == fps)
}

// Compare the same source ticks with and without the pre-render check.
// Include non-divisor rates and missed display callbacks.
do {
    for fps in [5, 8, 10, 12, 15, 20] {
        var profile = wall
        profile.frameRate = fps
        for hz in [30, 37, 40, 60] {
            for conserving in [false, true] {
                var baseline = LaneFrameClock()
                var optimized = LaneFrameClock()
                var before = 0, after = 0, saved = 0
                precondition(!baseline.consume(at: 100, fps: fps))
                precondition(!optimized.consume(at: 100, fps: fps))
                for i in 1...(hz * 30) {
                    if i % 41 == 0 { continue }
                    let t = 100 + Double(i) / Double(hz)
                    let due = baseline.consume(at: t + 0.001, fps: fps)
                    if due { before += 1 }
                    if optimized.canOmitCapture(at: t, profile: profile,
                            protectedUntil: 101, lastOutput: t - 0.1,
                            lastDuplicate: t - 0.1, conserving: conserving) {
                        precondition(!due)
                        saved += 1
                    } else if optimized.consume(at: t + 0.001, fps: fps) {
                        after += 1
                    }
                }
                // A missed tick at 30 Hz can lose a 20 fps slot even in the
                // baseline. The preflight must never add an extra loss.
                precondition(before == after)
                precondition(before * 100 >= fps * 30 * 99)
                if hz == 60 { precondition(saved > 0) }
            }
        }
    }
    var clock = LaneFrameClock()
    precondition(!clock.consume(at: 10, fps: 15))
    func omit(_ profile: VideoStreamProfile, until: Double = 0, output: Double = 10) -> Bool {
        clock.canOmitCapture(at: 10.012, profile: profile, protectedUntil: until,
            lastOutput: output, lastDuplicate: 10, conserving: true)
    }
    precondition(omit(wall))
    precondition(!omit(.foregroundDefault))
    precondition(!omit(wall, until: 11))
    precondition(!omit(wall, output: 0))
    precondition(!omit(wall, output: 8))
    precondition(clock.consume(at: 15, fps: 15))
    precondition(clock.consume(at: 15, fps: 15))
    precondition(!clock.consume(at: 15, fps: 15))
    print("Capture pacing checks passed")
}

// Switching between tightly packed and padded rows must not hide a pixel change.
do {
    var contiguous = WallIdleFilter()
    func skipPacked(_ bytes: [UInt8], stride: Int, at time: Double) -> Bool {
        bytes.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            contiguous.skip(p.baseAddress!, rowBytes: 4, stride: stride, height: 2, now: time)
        }
    }
    let black = [UInt8](repeating: 0, count: 8)
    precondition(!skipPacked(black, stride: 4, at: 0))
    precondition(!skipPacked(black, stride: 4, at: 1.1))
    precondition(skipPacked(black, stride: 4, at: 1.15))
    precondition(skipPacked([0,0,0,0,7,0,0,0,0,8], stride: 5, at: 1.18))
    precondition(!skipPacked([0,0,0,0,0,0,0,1], stride: 4, at: 1.2))
}

// Exercise padded rows, heartbeat stages, single-byte changes and sustained motion.
var idleFilter = WallIdleFilter()
func skips(_ t: Double, pixel: UInt8 = 0, padding: UInt8 = 0) -> Bool {
    let bytes: [UInt8] = [0,0,0,0,padding,0,0,0,pixel,padding]
    return bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        idleFilter.skip(raw.baseAddress!, rowBytes: 4, stride: 5, height: 2, now: t)
    }
}
precondition(!skips(0) && !skips(0.99))
precondition(skips(1.05, padding: 1) && !skips(1.21))
precondition(!skips(3.1) && skips(3.45) && !skips(3.61))
precondition(!skips(10.1) && skips(10.9) && !skips(11.11))
precondition(!skips(11.12, pixel: 1))
for i in 1...120 {
    precondition(!skips(11.12 + Double(i) / 20, pixel: UInt8(i + 1)))
}
idleFilter.resume(at: 20)
precondition(!idleFilter.needsPixels(at: 20.4))
precondition(!skips(20.6) && !skips(21.55) && skips(21.61))
idleFilter.resume(at: 21.62)
precondition(!skips(21.63))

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

let packageURL = URL(fileURLWithPath: home).appendingPathComponent("sample.tipa")
let sample = Data([80, 75, 3, 4] + [UInt8](repeating: 0, count: 60))
let sampleHash = "1c9ae219b64ba6cbab16f0e755d2d640ebae1e1a771fd65539bac1b81d86e6b0"
try sample.write(to: packageURL)
let checked = try UpdatePackageCheck.read(packageURL, sha: sampleHash)
precondition(checked == sample)
precondition((try? UpdatePackageCheck.read(packageURL, sha: digest)) == nil)
try Data(repeating: 0, count: 64).write(to: packageURL)
precondition((try? UpdatePackageCheck.read(packageURL, sha: "f5a5fd42d16a20302798ef6ed309979b43003d2320d9f0e8ea9831a92759fb4b")) == nil)
try Data(sample.prefix(20)).write(to: packageURL)
precondition((try? UpdatePackageCheck.read(packageURL, sha: sampleHash)) == nil)
try FileManager.default.removeItem(at: packageURL)
precondition((try? UpdatePackageCheck.read(packageURL, sha: sampleHash)) == nil)
let networkFailure = NSError(domain: NSURLErrorDomain, code: -1009)
let wrapped = NSError(domain: "Download", code: 7, userInfo: [NSUnderlyingErrorKey: networkFailure])
precondition(UpdatePackageCheck.detail(wrapped).contains("NSURLErrorDomain -1009"))
print("Update package checks passed")

do {
    let old = NSObject(), current = NSObject()
    var touch = TouchOwner()
    precondition(touch.accept(old, usb: true, action: "down"))
    precondition(touch.releaseAll() == true)
    precondition(touch.accept(current, usb: false, action: "down"))
    precondition(touch.release(old) == nil)
    precondition(!touch.accept(old, usb: true, action: "cancel"))
    precondition(touch.accept(current, usb: false, action: "move"))
    precondition(touch.release(current) == false)
    precondition(touch.release(current) == nil)
    precondition(touch.accept(old, usb: true, action: "down"))
    precondition(touch.accept(old, usb: true, action: "up"))
    precondition(touch.releaseAll() == nil)
    print("Touch ownership checks passed")
}
