import Foundation
import UIKit
import Darwin

/// 入口分流：
/// - uid=0（persona root，装 tipa 武装）：不进 UIKit，只跑 Supervisor 装后拉起（样板同款）
/// - 日常 Helper：先同步开服，再进 UIApplication（embedded 二进制上 didFinishLaunching 常不来）
setenv("PHONEBASE_ROLE", "helper", 1)

if getuid() == 0 {
    AppRunLog.shared.append(
        "Helper root 拉起模式 uid=0 marker=\(UpdateMarker.exists ? 1 : 0) expect=\(ProcessRole.expectVersion)"
    )
    // Root Helper 只负责装后交接。交接标记被 mobile Helper 清掉后必须自退，
    // 否则跨 uid 的 mobile 进程无法 SIGKILL 它，旧 root Helper 会长期残留。
    HelperLauncher.cullSiblingHelpers()
    HelperSupervisor.shared.start()
    // RunLoop.main.run() 无源会立刻返回 → 装后 Helper 秒退；dispatchMain 常驻
    dispatchMain()
} else {
    AppRunLog.shared.append(
        "Helper mobile 入口 → UIKit forceServe=\(ProcessRole.forceServe ? 1 : 0) home=\(ProcessRole.dataHomePath ?? "?")"
    )
    let shouldListen = ServeIntent.shouldServe || UpdateMarker.exists
    if shouldListen {
        // 先检查是否已经有其它 Helper 正在占用并正常服务。
        // 这一步阻止并发拉起的重复实例继续进入 UIKit 常驻。
        if HelperLauncher.tipaHealthy(expectVersion: "") {
            AppRunLog.shared.append("检测到已有 Helper 监听，退出重复实例")
            AppRunLog.shared.flush()
            exit(0)
        }
        HelperSupervisor.shared.start()
        // 必须在 UIApplicationMain 之前同步听口：日志里从未出现「Helper 进程启动」= delegate 没跑到
        let ok = BaseRuntime.shared.start(notifyStatus: true)
        AppRunLog.shared.append(ok ? "Helper 预开服成功（UIKit前）" : "Helper 预开服失败（UIKit前）")
        // 主 UI 路径已拉起新 Helper 听口时清标记，避免父进程退出后再交班一次
        if ok, UpdateMarker.exists {
            let expect = UpdateMarker.readVersion() ?? ""
            let local = TipaSelfUpdate.localVersion
            let met = expect.isEmpty || expect == "pending" || TipaSelfUpdate.cmpVer(local, expect) >= 0
            if met {
                UpdateMarker.clear()
                AppRunLog.shared.append("装后听口已就绪 · 清标记 local=\(local)")
            }
        }
        AppRunLog.shared.flush()
    } else {
        AppRunLog.shared.append("Helper mobile 入口 · 应开服=0，跳过预开服")
        AppRunLog.shared.flush()
    }
    UIApplicationMain(
        CommandLine.argc,
        CommandLine.unsafeArgv,
        nil,
        NSStringFromClass(HelperAppDelegate.self)
    )
}
