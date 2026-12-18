import UIKit

final class RootViewController: UIViewController {
    private let gateway: ServiceGateway
    private let scrollView = UIScrollView()
    private let contentView = UIView()

    private let heroCard = BaseChrome.card()
    private let statusDot = UIView()
    private var lastServiceState: ServiceGateway.State?
    private let statusTitle = UILabel()
    private let statusDetail = UILabel()
    private let connectCaption = UILabel()
    private let connectValue = UILabel()

    private let toggleButton = UIButton(type: .system)
    private let updateButton = UIButton(type: .system)
    private let runLogButton = UIButton(type: .system)
    private let selfTestButton = UIButton(type: .system)

    private let updateHint = UILabel()
    private let detailsButton = UIButton(type: .system)
    private let runtimeLabel = UILabel()
    private var detailsTask: URLSessionDataTask?
    private var detailGeneration = 0
    private var lastDeviceRefresh: TimeInterval = 0
    private var lastDeviceRunning: Bool?
    private let deviceCard = BaseChrome.card()
    private let deviceStack = UIStackView()
    private var pendingManifest: TipaSelfUpdate.Manifest?
    private var didAutoCheckUpdate = false
    private var statusPoll: Timer?

    init(gateway: ServiceGateway) {
        self.gateway = gateway
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = BaseChrome.bg

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.alwaysBounceVertical = true
        scrollView.keyboardDismissMode = .onDrag
        contentView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        scrollView.addSubview(contentView)

        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.layer.cornerRadius = 5
        statusDot.backgroundColor = BaseChrome.textMuted

        statusTitle.font = BaseChrome.scaledFont(size: 22, weight: .semibold)
        statusTitle.textColor = BaseChrome.textPrimary
        statusTitle.adjustsFontForContentSizeCategory = true

        statusDetail.font = BaseChrome.scaledFont(size: 14, weight: .regular)
        statusDetail.textColor = BaseChrome.textSecondary
        statusDetail.numberOfLines = 0
        statusDetail.adjustsFontForContentSizeCategory = true

        connectCaption.text = "电脑添加地址"
        connectCaption.font = BaseChrome.scaledFont(size: 12, weight: .semibold)
        connectCaption.textColor = BaseChrome.textMuted
        connectCaption.adjustsFontForContentSizeCategory = true

        let mono = UIFont.monospacedSystemFont(ofSize: 20, weight: .medium)
        connectValue.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: mono)
        connectValue.textColor = BaseChrome.textPrimary
        connectValue.numberOfLines = 2
        connectValue.adjustsFontForContentSizeCategory = true
        connectValue.adjustsFontSizeToFitWidth = true
        connectValue.minimumScaleFactor = 0.7

        BaseChrome.applyFilled(toggleButton, title: gateway.isRunning ? "停止服务" : "启动服务")
        toggleButton.addTarget(self, action: #selector(toggle), for: .touchUpInside)

        BaseChrome.applyAction(updateButton, title: "检查更新", color: BaseChrome.actionUpdate)
        updateButton.addTarget(self, action: #selector(onUpdateButton), for: .touchUpInside)

        BaseChrome.applyAction(runLogButton, title: "运行日志", color: BaseChrome.actionLog)
        runLogButton.addTarget(self, action: #selector(openRunLog), for: .touchUpInside)

        BaseChrome.applyAction(selfTestButton, title: "本机自检", color: BaseChrome.actionTest)
        selfTestButton.addTarget(self, action: #selector(onSelfTestTap), for: .touchUpInside)

        updateHint.font = BaseChrome.scaledFont(size: 12, weight: .regular)
        updateHint.textColor = BaseChrome.textMuted
        updateHint.numberOfLines = 0
        updateHint.textAlignment = .center
        updateHint.adjustsFontForContentSizeCategory = true
        updateHint.text = "当前版本 \(TipaSelfUpdate.localVersion)"

        deviceStack.axis = .vertical
        deviceStack.spacing = 10
        deviceStack.translatesAutoresizingMaskIntoConstraints = false

        buildLayout()
        wireGateway()
        refreshIP()
        refreshDeviceInfo()
        refreshHero()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onAppActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onAppBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )

        startStatusPoll()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.runSelfTest(silent: true)
        }
    }

    deinit {
        statusPoll?.invalidate()
    }

    private func startStatusPoll() {
        statusPoll?.invalidate()
        statusPoll = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            self?.gateway.refreshStatus { [weak self] in
                self?.refreshHero()
                self?.refreshIP()
                self?.refreshDeviceInfo(light: true)
            }
        }
    }

    @objc private func onAppBackground() {
        statusPoll?.invalidate()
        statusPoll = nil
        cancelDetails()
    }

    @objc private func onSelfTestTap() {
        runSelfTest(silent: false)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        refreshDeviceInfo()
        if !didAutoCheckUpdate {
            didAutoCheckUpdate = true
            checkUpdate(silent: true)
        }
    }

    private func buildLayout() {
        let statusRow = UIStackView(arrangedSubviews: [statusDot, statusTitle])
        statusRow.axis = .horizontal
        statusRow.alignment = .center
        statusRow.spacing = 10
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 10),
            statusDot.heightAnchor.constraint(equalToConstant: 10),
        ])

        statusTitle.textAlignment = .center
        statusDetail.textAlignment = .center
        connectCaption.textAlignment = .center
        connectValue.textAlignment = .center

        let heroInner = UIStackView(arrangedSubviews: [
            statusRow, statusDetail, connectCaption, connectValue, updateHint,
        ])
        heroInner.axis = .vertical
        heroInner.spacing = 8
        heroInner.alignment = .center
        heroInner.setCustomSpacing(16, after: statusDetail)
        heroInner.setCustomSpacing(4, after: connectCaption)
        heroInner.setCustomSpacing(14, after: connectValue)
        statusDetail.setContentHuggingPriority(.defaultLow, for: .horizontal)
        connectValue.setContentHuggingPriority(.defaultLow, for: .horizontal)
        updateHint.setContentHuggingPriority(.defaultLow, for: .horizontal)
        heroInner.translatesAutoresizingMaskIntoConstraints = false
        heroCard.addSubview(heroInner)

        let actionsTop = UIStackView(arrangedSubviews: [toggleButton, updateButton])
        actionsTop.axis = .horizontal
        actionsTop.spacing = 10
        actionsTop.distribution = .fillEqually

        let actionsBottom = UIStackView(arrangedSubviews: [runLogButton, selfTestButton])
        actionsBottom.axis = .horizontal
        actionsBottom.spacing = 10
        actionsBottom.distribution = .fillEqually

        let actions = UIStackView(arrangedSubviews: [actionsTop, actionsBottom])
        actions.axis = .vertical
        actions.spacing = 10
        actions.distribution = .fillEqually

        detailsButton.setTitle("展开运行详情 ▾", for: .normal)
        detailsButton.addTarget(self, action: #selector(toggleRuntimeDetails), for: .touchUpInside)
        runtimeLabel.numberOfLines = 0
        runtimeLabel.font = .preferredFont(forTextStyle: .subheadline)
        runtimeLabel.adjustsFontForContentSizeCategory = true
        runtimeLabel.textColor = BaseChrome.textPrimary
        runtimeLabel.isHidden = true
        let deviceTitle = BaseChrome.sectionLabel("设备")
        deviceCard.addSubview(deviceStack)

        let root = UIStackView(arrangedSubviews: [
            heroCard,
            actions,
            detailsButton,
            runtimeLabel,
            deviceTitle,
            deviceCard,
        ])
        root.axis = .vertical
        root.spacing = 16
        root.alignment = .fill
        root.setCustomSpacing(20, after: heroCard)
        root.setCustomSpacing(24, after: actions)
        root.setCustomSpacing(8, after: deviceTitle)
        root.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(root)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            contentView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            contentView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            contentView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            contentView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),

            root.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 24),
            root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            root.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -32),

            heroInner.topAnchor.constraint(equalTo: heroCard.topAnchor, constant: 18),
            heroInner.leadingAnchor.constraint(equalTo: heroCard.leadingAnchor, constant: 18),
            heroInner.trailingAnchor.constraint(equalTo: heroCard.trailingAnchor, constant: -18),
            heroInner.bottomAnchor.constraint(equalTo: heroCard.bottomAnchor, constant: -18),
            statusDetail.widthAnchor.constraint(equalTo: heroInner.widthAnchor),
            connectCaption.widthAnchor.constraint(equalTo: heroInner.widthAnchor),
            connectValue.widthAnchor.constraint(equalTo: heroInner.widthAnchor),
            updateHint.widthAnchor.constraint(equalTo: heroInner.widthAnchor),

            deviceStack.topAnchor.constraint(equalTo: deviceCard.topAnchor, constant: 14),
            deviceStack.leadingAnchor.constraint(equalTo: deviceCard.leadingAnchor, constant: 16),
            deviceStack.trailingAnchor.constraint(equalTo: deviceCard.trailingAnchor, constant: -16),
            deviceStack.bottomAnchor.constraint(equalTo: deviceCard.bottomAnchor, constant: -14),

            toggleButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
            updateButton.heightAnchor.constraint(equalTo: toggleButton.heightAnchor),
            runLogButton.heightAnchor.constraint(equalTo: toggleButton.heightAnchor),
            selfTestButton.heightAnchor.constraint(equalTo: toggleButton.heightAnchor),
        ])
    }

    private func wireGateway() {
        gateway.onStatus = { [weak self] text in
            DispatchQueue.main.async {
                self?.statusDetail.text = text
                self?.refreshHero()
                self?.refreshIP()
                self?.refreshDeviceInfo(light: true)
            }
        }
        gateway.refreshStatus { [weak self] in
            self?.refreshHero()
        }
    }

    @objc private func onAppActive() {
        if statusPoll == nil { startStatusPoll() }
        refreshIP()
        gateway.refreshStatus { [weak self] in
            self?.refreshDeviceInfo()
            self?.refreshHero()
        }
    }

    @objc private func openRunLog() {
        let vc = RunLogViewController()
        let nav = UINavigationController(rootViewController: vc)
        nav.navigationBar.prefersLargeTitles = false
        nav.modalPresentationStyle = .fullScreen
        nav.modalTransitionStyle = .coverVertical
        present(nav, animated: true)
    }

    private func refreshHero() {
        let state = gateway.state
        let canStop = state != .stopped && state != .stopping
        statusDot.backgroundColor = (state == .local || state == .helper) ? BaseChrome.accent : BaseChrome.textMuted
        statusTitle.text = state.rawValue
        statusTitle.numberOfLines = 0
        toggleButton.isEnabled = state != .stopping
        BaseChrome.applyFilled(
            toggleButton,
            title: canStop ? "停止服务" : "启动服务",
            color: canStop ? BaseChrome.danger : BaseChrome.accent,
            ink: canStop ? .white : BaseChrome.accentInk
        )
        if lastServiceState != state {
            lastServiceState = state
            AppRunLog.shared.append("服务状态：\(state.rawValue) · 端口 \(gateway.port) · UI PID \(ProcessInfo.processInfo.processIdentifier)")
        }
        switch state {
        case .local: statusDetail.text = "主程序正在提供投屏。划掉应用会断开连接。"
        case .helper: statusDetail.text = "Helper 正在提供投屏服务"
        case .starting: statusDetail.text = "正在检查投屏服务…"
        case .stopping: statusDetail.text = "正在停止服务…"
        case .stopped: statusDetail.text = "点「启动服务」后电脑可连接"
        case .unavailable: statusDetail.text = "本机服务暂时无响应，可停止后重新启动"
        }
    }

    @objc private func toggleRuntimeDetails() {
        runtimeLabel.isHidden.toggle()
        detailsButton.setTitle(runtimeLabel.isHidden ? "展开运行详情 ▾" : "收起运行详情 ▴", for: .normal)
        if runtimeLabel.isHidden { cancelDetails() }
        else {
            runtimeLabel.text = "正在读取服务状态…"
            refreshDetails()
        }
    }

    private func cancelDetails() {
        detailGeneration &+= 1
        detailsTask?.cancel()
        detailsTask = nil
    }

    private func refreshDetails() {
        guard !runtimeLabel.isHidden, UIApplication.shared.applicationState == .active else { return }
        guard gateway.isRunning else {
            cancelDetails()
            runtimeLabel.text = gateway.state.rawValue
            return
        }
        guard detailsTask == nil, let url = URL(string: "http://127.0.0.1:\(gateway.port)/api/info") else { return }
        let token = detailGeneration
        let req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1.5)
        detailsTask = URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self, token == self.detailGeneration else { return }
                self.detailsTask = nil
                guard self.gateway.isRunning else { self.runtimeLabel.text = self.gateway.state.rawValue; return }
                guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let stats = obj["runtimeStats"] as? [String: Any],
                      let health = obj["videoHealth"] as? [String: Any] else {
                    self.runtimeLabel.text = "暂无统计，请检查服务版本或稍后重试"
                    return
                }
                let seconds = stats["uptime"] as? Int ?? 0
                let fps = stats["fps"] as? [Int] ?? []
                let rates = fps.map { String($0) }.joined(separator: " / ")
                let growth = (stats["mibPerHour"] as? NSNumber).map { String(format: "%+.2f MiB/小时", $0.doubleValue) } ?? "采样不足 5 分钟"
                func mib(_ key: String) -> String {
                    String(format: "%.1f", ((stats[key] as? NSNumber)?.doubleValue ?? 0) / 1048576)
                }
                let memory = obj["memoryGuard"] as? [String: Any]
                let events = stats["events"] as? [String] ?? []
                let clients = (health["clients"] as? Int).map { String($0) } ?? "采样中"
                let names = ["flowing":"正常", "idle":"空闲", "starting":"启动中", "parked":"小窗暂停",
                             "backpressure":"发送拥塞", "unchanged":"静止画面", "busy":"采样中",
                             "capture-errors":"采集出错", "capture-stalled":"采集停滞",
                             "encoder-input-stalled":"编码输入停滞", "encoder-output-stalled":"编码无输出",
                             "send-stalled":"发送停滞"]
                func localized(_ value: String) -> String {
                    names.reduce(value) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
                }
                let lines = [
                    String(format: "服务运行  %02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60),
                    "视频连接  \(clients)   ·   \(localized(health["state"] as? String ?? "busy"))",
                    "内存  \(mib("bytes")) MiB   ·   采样峰值  \(mib("peak")) MiB",
                    "启动以来平均变化  \(growth)",
                    "采集 / 编码 / 发送合计（帧/秒）  \(rates)",
                    "本次重建尝试  采集 \(stats["captureAttempts"] as? Int ?? 0)   编码 \(stats["encoderAttempts"] as? Int ?? 0)",
                    "累计重启记录（含手动）  \(memory?["restartCount"] as? Int ?? 0)",
                    "最近事件  ·  本次运行" + (events.isEmpty ? " 暂无" : "")
                ]
                self.runtimeLabel.text = (lines + events.map(localized)).joined(separator: "\n")
            }
        }
        detailsTask?.resume()
    }

    private func refreshDeviceInfo(light: Bool = false) {
        refreshDetails()
        let now = ProcessInfo.processInfo.systemUptime
        if light, lastDeviceRunning == gateway.isRunning, now - lastDeviceRefresh < 15 { return }
        lastDeviceRunning = gateway.isRunning
        lastDeviceRefresh = now
        let rows = DeviceStatusInfo.rows(runtimeRunning: gateway.isRunning)
        deviceStack.arrangedSubviews.forEach {
            deviceStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        deviceStack.spacing = 12
        for (i, r) in rows.enumerated() {
            switch r.kind {
            case .status:
                deviceStack.addArrangedSubview(
                    BaseChrome.statusRow(title: r.title, value: r.value, on: r.statusOn)
                )
            case .meter:
                deviceStack.addArrangedSubview(
                    BaseChrome.meterRow(title: r.title, value: r.value, fraction: r.fraction)
                )
            case .plain:
                deviceStack.addArrangedSubview(BaseChrome.kvRow(title: r.title, value: r.value))
            }
            if i < rows.count - 1 {
                deviceStack.addArrangedSubview(BaseChrome.divider())
            }
        }
    }

    @objc private func onUpdateButton() {
        if let m = pendingManifest {
            let guide = TipaInstallGuideViewController(manifest: m)
            guide.modalPresentationStyle = .fullScreen
            present(guide, animated: true)
            updateHint.text = "正在打开巨魔安装 \(m.version)…"
            return
        }
        checkUpdate(silent: false)
    }

    private func checkUpdate(silent: Bool) {
        if !silent {
            // 不禁用整页其它按钮；更新键保持可点，避免「半天点不动」体感
            updateHint.text = "正在检查更新…"
            AppRunLog.shared.append("开始检查更新")
        }
        TipaSelfUpdate.check { [weak self] result in
            guard let self else { return }
            switch result {
            case let .upToDate(local, remote):
                self.pendingManifest = nil
                BaseChrome.applyAction(self.updateButton, title: "检查更新", color: BaseChrome.actionUpdate)
                self.updateHint.text = "已是最新 · 本机 \(local) · 线上 \(remote)"
                AppRunLog.shared.append("已是最新 local=\(local) remote=\(remote)")
            case let .available(local, manifest):
                self.pendingManifest = manifest
                BaseChrome.applyAction(
                    self.updateButton,
                    title: "去安装 \(manifest.version)",
                    color: BaseChrome.warn
                )
                var text = "有新版 \(manifest.version)（本机 \(local)）"
                if !manifest.notes.isEmpty { text += "\n\(manifest.notes)" }
                if silent {
                    text += "\n正在自动跳转巨魔安装…"
                    self.updateHint.text = text
                    AppRunLog.shared.append("发现新版 \(manifest.version)（本机 \(local)），自动安装")
                    // ponytail: 仅启动时 silent 一次；用户点「稍后」不会再弹
                    if self.presentedViewController == nil {
                        let guide = TipaInstallGuideViewController(manifest: manifest)
                        guide.modalPresentationStyle = .fullScreen
                        self.present(guide, animated: true)
                    }
                } else {
                    text += "\n点上方按钮将自动跳转巨魔安装"
                    self.updateHint.text = text
                    AppRunLog.shared.append("发现新版 \(manifest.version)（本机 \(local)）")
                }
            case let .failed(msg):
                if silent {
                    self.updateHint.text = "当前版本 \(TipaSelfUpdate.localVersion)\n检查失败：\(msg)"
                } else {
                    self.updateHint.text = "检查失败：\(msg)\n可稍后重试"
                }
                AppRunLog.shared.append("检查更新失败：\(msg)")
            }
        }
    }

    private func refreshIP() {
        let ips = LanAddress.ipv4List()
        let first = ips.first ?? ""
        if first.isEmpty {
            connectValue.text = "等待 Wi‑Fi 地址…"
            connectValue.textColor = BaseChrome.textMuted
        } else {
            connectValue.text = "\(first):\(gateway.port)"
            connectValue.textColor = BaseChrome.textPrimary
        }
    }

    @objc private func toggle() {
        if gateway.state != .stopped {
            gateway.stop()
            refreshIP()
            refreshDeviceInfo()
            refreshHero()
            // 停止也在后台；多刷几次状态
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.gateway.refreshStatus {
                    self?.refreshDeviceInfo()
                    self?.refreshHero()
                }
            }
        } else {
            statusDetail.text = "正在启动服务…"
            _ = gateway.start()
            // Helper 探活约数秒，失败会主进程兜底；拉长刷新避免一直显示已停止
            for delay in [1.5, 4.0, 8.0, 12.0, 16.0, 22.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.refreshIP()
                    self?.gateway.refreshStatus {
                        self?.refreshDeviceInfo()
                        self?.refreshHero()
                    }
                }
            }
        }
    }

    private func showTestResult(_ message: String) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: "连接自检", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }

    private func runSelfTest(silent: Bool) {
        selfTestButton.isEnabled = false
        let port = gateway.port
        let lan = LanAddress.ipv4List().first
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.gateway.refreshStatus()
            let oursRunning = self?.gateway.isRunning ?? false
            let local = Self.fetchSummary("http://127.0.0.1:\(port)/api/health")
            let lanResult: String
            if let lan {
                lanResult = Self.fetchSummary("http://\(lan):\(port)/api/health")
            } else {
                lanResult = "无局域网 IP"
            }
            let warn = Self.conflictHint(localBody: local, oursRunning: oursRunning)
            DispatchQueue.main.async {
                let summary =
                    "自检\n127.0.0.1 → \(local)\nLAN → \(lanResult)\(warn)"
                AppRunLog.shared.append(summary)
                if !silent {
                    self?.showTestResult(warn.isEmpty
                        ? "自检完成，详情见运行日志"
                        : "自检发现问题，详情见运行日志")
                }
                self?.selfTestButton.isEnabled = true
                self?.gateway.refreshStatus {
                    self?.refreshHero()
                }
            }
        }
    }

    private static func conflictHint(localBody: String, oursRunning: Bool) -> String {
        let lower = localBody.lowercased()
        let foreign =
            lower.contains("phone-direct")
            || lower.contains("cloud-wss")
            || lower.contains("dtls-srtp")
            || (lower.contains("foreign") || lower.contains("其它基座"))
            || (lower.contains("\"protocol\"") && !lower.contains("lan-phonebase") && lower.contains("http 200"))
        if foreign || lower.contains("其它基座") {
            return "\n\n11019 被其它 PhoneBase/Direct 占用\n请到 TrollStore 卸载 Direct / 旧基座后重开"
        }
        if !oursRunning, lower.contains("http 200") {
            return "\n\n11019 被 Direct 助手占用\n请到 TrollStore 卸载 Direct 后重开本应用"
        }
        return ""
    }

    private static func fetchSummary(_ url: String) -> String {
        guard let u = URL(string: url) else { return "bad-url" }
        var req = URLRequest(url: u, timeoutInterval: 2.5)
        req.httpMethod = "GET"
        let sem = DispatchSemaphore(value: 0)
        var out = "timeout"
        URLSession.shared.dataTask(with: req) { data, resp, err in
            defer { sem.signal() }
            if let err {
                out = "err:\(err.localizedDescription)"
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(data: data ?? Data(), encoding: .utf8) ?? ""
            out = summarize(code: code, body: body)
        }.resume()
        _ = sem.wait(timeout: .now() + 3)
        return out
    }

    private static func summarize(code: Int, body: String) -> String {
        guard code == 200, let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            let short = body.count > 120 ? String(body.prefix(120)) + "…" : body
            return "HTTP \(code) \(short)"
        }
        let proto = String(describing: obj["protocol"] ?? "")
        let publisher = String(describing: obj["publisherType"] ?? "")
        let ok = obj["ok"] as? Bool
        if proto == "lan-phonebase" || (ok == true && publisher.isEmpty) {
            let accept = obj["accept"] ?? "-"
            return "HTTP 200 lan-phonebase accept=\(accept)"
        }
        if !publisher.isEmpty || body.contains("cloud-wss") || body.contains("phone-direct") {
            return "HTTP 200 其它基座 publisher=\(publisher.isEmpty ? "?" : publisher)"
        }
        let short = body.count > 120 ? String(body.prefix(120)) + "…" : body
        return "HTTP \(code) \(short)"
    }
}
