import UIKit

/// 武装 Helper → 样板式 apple-magnifier 直跳巨魔（不弹「打开方式」）。
final class TipaInstallGuideViewController: UIViewController {
    private let manifest: TipaSelfUpdate.Manifest
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let statusLabel = UILabel()
    private let openButton = UIButton(type: .system)
    private let closeButton = UIButton(type: .system)
    private var didAutoStart = false
    /// 用户点「稍后」后置位，丢弃在途 arm / 打开回调，避免标记被写回
    private var cancelled = false
    /// 已发起跳进巨魔：保留装后标记（含 open 回调未归的竞态）
    private var trollStoreOpenStarted = false
    /// 至少成功打开过一次巨魔（重试失败时勿清标记）
    private var didOpenTrollStoreOk = false
    private var installInFlight = false
    /// arm 前的开服意图；取消安装时还原，避免把用户「已停止」冲掉
    private var serveIntentBeforeArm: Bool?

    init(manifest: TipaSelfUpdate.Manifest) {
        self.manifest = manifest
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = BaseChrome.bg

        titleLabel.text = "安装基座 \(manifest.version)"
        titleLabel.font = .systemFont(ofSize: 24, weight: .semibold)
        titleLabel.textColor = BaseChrome.textPrimary
        titleLabel.textAlignment = .center

        detailLabel.text = manifest.notes.isEmpty
            ? "将自动跳转巨魔（TrollStore）安装。\n装完自动开投屏服务并回桌面，不用再打开基座。"
            : "\(manifest.notes)\n\n将自动跳转巨魔安装。装完自动开服并回桌面。"
        detailLabel.font = .systemFont(ofSize: 15, weight: .regular)
        detailLabel.textColor = BaseChrome.textSecondary
        detailLabel.textAlignment = .center
        detailLabel.numberOfLines = 0

        statusLabel.text = "准备跳转…"
        statusLabel.font = .systemFont(ofSize: 13, weight: .regular)
        statusLabel.textColor = BaseChrome.textMuted
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0

        BaseChrome.applyFilled(openButton, title: "打开巨魔安装", color: BaseChrome.warn, ink: UIColor(red: 0.18, green: 0.10, blue: 0.02, alpha: 1))
        openButton.addTarget(self, action: #selector(startInstall), for: .touchUpInside)

        BaseChrome.applyBordered(closeButton, title: "稍后")
        closeButton.addTarget(self, action: #selector(close), for: .touchUpInside)

        let card = BaseChrome.card()
        let inner = UIStackView(arrangedSubviews: [titleLabel, detailLabel, statusLabel])
        inner.axis = .vertical
        inner.spacing = 12
        inner.alignment = .fill
        inner.setCustomSpacing(16, after: titleLabel)
        inner.setCustomSpacing(20, after: detailLabel)
        inner.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(inner)

        let stack = UIStackView(arrangedSubviews: [card, openButton, closeButton])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            inner.topAnchor.constraint(equalTo: card.topAnchor, constant: 24),
            inner.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            inner.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
            inner.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -24),

            openButton.heightAnchor.constraint(equalToConstant: 50),
            closeButton.heightAnchor.constraint(equalToConstant: 48),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !didAutoStart {
            didAutoStart = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, !self.cancelled else { return }
                self.startInstall()
            }
        }
    }

    @objc private func startInstall() {
        guard !cancelled, !installInFlight else { return }
        // 已武装过：只重试打开巨魔（「再次打开巨魔」）
        if trollStoreOpenStarted {
            openTrollStore(tipaURL: manifest.url, isRetry: true)
            return
        }
        installInFlight = true
        openButton.isEnabled = false
        statusLabel.text = "正在武装 Helper 并跳转巨魔…"
        let version = manifest.version
        let tipaURL = manifest.url
        // arm / spawn 可能干等数秒，必须离开主线程
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            guard !self.cancelled else {
                self.abortArmBeforeOpen()
                return
            }
            self.serveIntentBeforeArm = ServeIntent.shouldServe
            HelperLauncher.armPostUpdate(expectVersion: version)
            if self.cancelled {
                self.abortArmBeforeOpen()
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard !self.cancelled else {
                    self.abortArmBeforeOpen()
                    return
                }
                self.openTrollStore(tipaURL: tipaURL, isRetry: false)
            }
        }
    }

    private func openTrollStore(tipaURL: String, isRetry: Bool) {
        statusLabel.text = isRetry ? "再次打开巨魔…" : "正在打开巨魔…"
        openButton.isEnabled = false
        installInFlight = true
        // 先置位再 open：避免「稍后」卡在回调前把标记清掉
        trollStoreOpenStarted = true
        TipaSelfUpdate.openTrollStoreInstall(tipaHttpsURL: tipaURL) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                self.installInFlight = false
                if self.cancelled {
                    // 已发起 open 则保留标记；仅从未成功打开且本次失败时清
                    if !ok, !self.didOpenTrollStoreOk {
                        self.trollStoreOpenStarted = false
                        self.abortArmBeforeOpen()
                    }
                    return
                }
                self.openButton.isEnabled = true
                BaseChrome.applyFilled(
                    self.openButton,
                    title: "再次打开巨魔",
                    color: BaseChrome.warn,
                    ink: UIColor(red: 0.18, green: 0.10, blue: 0.02, alpha: 1)
                )
                if ok {
                    self.didOpenTrollStoreOk = true
                    self.statusLabel.text = "已跳转巨魔。确认安装后会自动开服并回桌面。"
                } else if self.didOpenTrollStoreOk {
                    self.statusLabel.text = "再次打开失败。若巨魔已在安装可等待；否则再试一次。"
                } else {
                    self.trollStoreOpenStarted = false
                    self.statusLabel.text = "无法打开巨魔。请打开 TrollStore → 设置 → 打开 URL Scheme，再点「再次打开巨魔」。"
                    // 从没进过巨魔就别留装后标记，否则之后会误交班
                    self.abortArmBeforeOpen()
                }
            }
        }
    }

    @objc private func close() {
        cancelled = true
        dismiss(animated: true)
        if trollStoreOpenStarted {
            // 已发起跳转：只关引导页，保留标记给装后开服
            return
        }
        // 还没进巨魔就放弃：清标记并还原开服意图
        abortArmBeforeOpen()
    }

    private func abortArmBeforeOpen() {
        UpdateMarker.clear()
        if let prev = serveIntentBeforeArm {
            ServeIntent.set(prev)
        }
        installInFlight = false
        Self.restoreServeIfNeeded()
    }

    private static func restoreServeIfNeeded() {
        DispatchQueue.global(qos: .userInitiated).async {
            guard ServeIntent.shouldServe, !HelperLauncher.tipaHealthy(expectVersion: "") else { return }
            AppRunLog.shared.append("安装中断后听口丢失，重新开服")
            _ = ServiceGateway.shared.start()
        }
    }
}
