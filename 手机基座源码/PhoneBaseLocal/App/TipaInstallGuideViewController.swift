import UIKit

/// 下载并验证安装包，提供巨魔安装和文件分享两种入口。
final class TipaInstallGuideViewController: UIViewController {
    private let manifest: TipaSelfUpdate.Manifest
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let statusLabel = UILabel()
    private let openButton = UIButton(type: .system)
    private var verifiedFile: URL?
    private let shareButton = UIButton(type: .system)
    private let closeButton = UIButton(type: .system)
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
        titleLabel.font = BaseChrome.scaledFont(size: 24, weight: .semibold)
        titleLabel.textColor = BaseChrome.textPrimary
        titleLabel.textAlignment = .center
        titleLabel.adjustsFontForContentSizeCategory = true

        let guide = "先下载并校验安装包，再到巨魔确认安装。若出现 166，回到这里点「分享已校验安装包」，选择巨魔。"
        detailLabel.text = manifest.notes.isEmpty ? guide : "\(manifest.notes)\n\n\(guide)"
        detailLabel.font = BaseChrome.scaledFont(size: 15, weight: .regular)
        detailLabel.textColor = BaseChrome.textSecondary
        detailLabel.textAlignment = .center
        detailLabel.numberOfLines = 0
        detailLabel.adjustsFontForContentSizeCategory = true

        statusLabel.text = "下载可能使用蜂窝数据。"
        statusLabel.font = BaseChrome.scaledFont(size: 13, weight: .regular)
        statusLabel.textColor = BaseChrome.textMuted
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0
        statusLabel.adjustsFontForContentSizeCategory = true

        BaseChrome.applyFilled(openButton, title: "下载并打开巨魔", color: BaseChrome.warn, ink: UIColor(red: 0.18, green: 0.10, blue: 0.02, alpha: 1))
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

        shareButton.setTitle("备用方式 · 分享已校验安装包", for: .normal)
        shareButton.isHidden = true
        shareButton.addTarget(self, action: #selector(shareFile), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [card, openButton, shareButton, closeButton])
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

            openButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 50),
            closeButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
        ])
    }

    @objc private func shareFile() {
        guard let verifiedFile else { return }
        let sheet = UIActivityViewController(activityItems: [verifiedFile], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = shareButton
        sheet.popoverPresentationController?.sourceRect = shareButton.bounds
        present(sheet, animated: true)
    }

    @objc private func startInstall() {
        guard !cancelled, !installInFlight else { return }
        installInFlight = true
        openButton.isEnabled = false
        VerifiedUpdate.prepare(version: manifest.version, lan: manifest.url, progress: { [weak self] message in
            self?.statusLabel.text = message
        }) { [weak self] result in
            guard let self, !self.cancelled else { return }
            switch result {
            case .failure(let error):
                self.statusLabel.text = error.localizedDescription
                self.installInFlight = false
                self.openButton.isEnabled = true
            case .success(let package):
                self.verifiedFile = package.file
                self.shareButton.isHidden = false
                if self.trollStoreOpenStarted {
                    self.openTrollStore(tipaURL: package.url, isRetry: true)
                } else {
                    self.startVerified(package.url)
                }
            }
        }
    }

    private func startVerified(_ tipaURL: String) {
        statusLabel.text = "安装包已校验，正在准备安装…"
        let version = manifest.version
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
        guard serveIntentBeforeArm != nil else { return }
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
            _ = ServiceGateway.shared.start(automatic: true)
        }
    }
}
