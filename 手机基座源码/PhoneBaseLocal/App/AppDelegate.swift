import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        let manager = VerifiedUpdate.manager
        if manager.identifier == identifier {
            manager.completionHandler = completionHandler
        } else {
            completionHandler()
        }
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        TipaSelfUpdate.resumeInstalledUpdateIfNeeded()

        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = RootViewController(gateway: ServiceGateway.shared)
        window.makeKeyAndVisible()
        self.window = window

        if !ProcessRole.isHelper {
            LocalNetworkPermission.shared.requestIfNeeded()
        }
        BackgroundKeepAlive.shared.start()
        ServiceWatchdog.shared.start()

        // 主 UI 不绑 11019；按本机版本拉起/替换 Helper（装后会踢掉旧二进制）
        DispatchQueue.global(qos: .userInitiated).async {
            ServiceGateway.shared.startIfNeededOnLaunch()
            DispatchQueue.main.async {
                ServiceGateway.shared.refreshStatus()
            }
        }
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        AppRunLog.shared.append("主 UI 进入后台")
        BackgroundKeepAlive.shared.start()
        ServiceWatchdog.shared.start()
    }

    func applicationWillTerminate(_ application: UIApplication) {
        AppRunLog.shared.append("主 UI 即将退出")
        AppRunLog.shared.flush()
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        BackgroundKeepAlive.shared.start()
        ServiceWatchdog.shared.start()
        // tipaHealthy 含同步 HTTP，禁止在主线程调用。
        // 只刷新状态；用户已停止服务（flag 清掉）时不自动再拉 Helper；
        // 用户没停但 11019 已不可达（后台被系统回收/挂起）→ 自动恢复，不必重启 App。
        DispatchQueue.global(qos: .utility).async {
            if ServeIntent.shouldServe, !HelperLauncher.tipaHealthy(expectVersion: "") {
                AppRunLog.shared.append("回前台：11019 不可达 → 自动恢复服务")
                _ = ServiceGateway.shared.start(automatic: true)
            }
            ServiceGateway.shared.refreshStatus()
        }
    }

    func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        guard url.scheme?.lowercased() == "phonebase" else { return false }
        BackgroundKeepAlive.shared.start()
        // 走完整启动（含 Helper 失败时主进程回退），不要只 ensure Helper
        DispatchQueue.global(qos: .userInitiated).async {
            _ = ServiceGateway.shared.start(automatic: true)
        }
        return true
    }
}
