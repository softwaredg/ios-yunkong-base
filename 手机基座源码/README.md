# IOS 云控基座（PHB1 + IOHID）

源码已替换为投屏解包 `PhoneBaseLocal`：画面 **PHB1 H.264 over WS `/video`**，控制 **`/control`**。无 VNC / TVH4 / `:5909`。

| 层 | 方案 |
|------|------|
| 采屏 | `CARenderServer` + IOSurface（失败则演示帧） |
| 编码 | VideoToolbox H.264 |
| 推流 | `ws://手机:11019/video`（PHB1） |
| 控制 | IOHID → `ws://手机:11019/control` |
| USB | 同协议端口 `11021` |
| 电脑解码 | WebCodecs（PC 端） |

## 端口

| 服务 | 地址 |
|------|------|
| HTTP / WS `/video` `/control` | `:11019` |
| USB 同协议 | `:11021` |

## 打 tipa

须 Mac / GitHub Actions + **TrollStore**。源码在 `PhoneBaseLocal/`。打包脚本仍产出 `IOSYunKongBase.app`。

最低系统 **iOS 14.0**（含 14.3 越狱/巨魔）。

**不要擅自打包**——等产品明确说「打包」再打。

## 后台保活与断开自愈（0.2.142 后）

客户反馈「用着用着自己断开、再也连不上，手动打开基座就恢复」的根因是 iOS 回收/挂起了基座进程，之前没有任何进程负责拉回来：

- **主 UI 也默认开后台音频保活**（原先只有 Helper 开，主 UI 退后台/锁屏被挂起，同容器的 Helper 一起被回收）。关闭仍可 `defaults write cn.iosmirror.base local.keepalive.enabled -bool NO`。
- **音频打断不再丢弃 player**：来电/闹钟/其它 App 出声后只标记，20s 内没等到 `interruption ended` 由 15s watch 续播/重建（原先 `.began` 直接 `player = nil`，系统不回 ended 时保活永久失效）。
- **主 UI 新增 `ServiceWatchdog`**：每 5s 探一次 `127.0.0.1:11019/api/info`，连续 2 次不可达自动 `HelperLauncher.ensureRunning()` 重新拉起 Helper，拉不起来再走 `ServiceGateway.start()` 主进程兜底；用户主动停止服务（`phonebase-should-serve.flag` 清掉）时不介入。
- **回前台自动恢复**：`applicationDidBecomeActive` 发现 11019 不可达且用户没停服 → 自动 `start()`，不用重启 App。
- 排查入口：手机基座「运行日志」搜 `服务守护` / `keepalive` / `Helper`；`%TEMP%` 无手机日志，手机内为 `Library/phonebase_run.log`。
