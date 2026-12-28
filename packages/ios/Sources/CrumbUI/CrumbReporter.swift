import CrumbCore
#if canImport(UIKit)
import UIKit

private extension CrumbTheme {
    var uiStyle: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
}

public extension Crumb {
    @MainActor
    @discardableResult
    static func show(trigger: CrumbInvocation = .programmatic, screenContextJSON: String? = nil) -> Bool {
        CrumbWorkspacePolicyCoordinator.shared.install()
        return CrumbReporterPresenter.shared.show(trigger: trigger, screenContextJSON: screenContextJSON)
    }
}

@MainActor
private final class CrumbReporterPresenter: NSObject, UIAdaptivePresentationControllerDelegate {
    static let shared = CrumbReporterPresenter()

    private weak var presentedController: UIViewController?
    private var accessibilityHiddenHostViews: [(view: UIView, wasHidden: Bool)] = []
    private var activeSessionID: UUID?
    private var isTransitioningFromShakePrompt = false

    private struct PresentationContext {
        let screenshotArtifact: CrumbScreenshotArtifact?
        let screenshotCapture: CrumbScreenshotCaptureState
        let screenshotMasking: CrumbScreenshotMaskingState
        let settings: CrumbReportSettings
        let location: String
        let trigger: CrumbInvocation
        let triggeredAt: Date
        let invocationStartedAtNanoseconds: UInt64
    }

    func show(trigger: CrumbInvocation, screenContextJSON: String? = nil) -> Bool {
        let invocationStartedAtNanoseconds = DispatchTime.now().uptimeNanoseconds
        reconcilePresentationState()
        guard activeSessionID == nil else { return false }
        guard let presenter = Self.topViewController() else { return false }
        guard var settings = try? Crumb.reportSettings() else { return false }
        if let screenContextJSON {
            settings.screenContext = settings.evidence.contains(.customContext) ? CrumbScreenContext.decode(screenContextJSON) : nil
        }
        guard settings.invocation.contains(trigger) else { return false }
        let triggeredAt = Date()
        let sessionID = UUID()

        let screenshotArtifact: CrumbScreenshotArtifact?
        if settings.evidence.contains(.screenshot),
           settings.capture.screenshot,
           let window = presenter.view.window {
            screenshotArtifact = CrumbScreenshotArtifactPipeline.capture(
                window: window,
                capture: settings.capture,
                privacy: settings.privacy
            )
        } else {
            screenshotArtifact = nil
        }
        CrumbQualityInstrumentation.record(
            kind: .screenshotReady,
            startedAtNanoseconds: invocationStartedAtNanoseconds
        )
        let screenshotCapture: CrumbScreenshotCaptureState = if !settings.capture.screenshot {
            .disabledByConfiguration
        } else if !settings.evidence.contains(.screenshot) {
            .disabledByPolicy
        } else if screenshotArtifact != nil {
            .enabled
        } else {
            .unavailable
        }
        let screenshotMasking: CrumbScreenshotMaskingState = if let screenshotArtifact {
            screenshotArtifact.maskingState
        } else if settings.evidence.contains(.screenshot)
                    && settings.capture.screenshot
                    && settings.privacy.maskScreenshotsBeforeUpload
                    && settings.privacy.maskAllTextInputs {
            .failed
        } else {
            .notApplicable
        }

        let context = PresentationContext(
            screenshotArtifact: screenshotArtifact,
            screenshotCapture: screenshotCapture,
            screenshotMasking: screenshotMasking,
            settings: settings,
            location: String(reflecting: type(of: presenter)),
            trigger: trigger,
            triggeredAt: triggeredAt,
            invocationStartedAtNanoseconds: invocationStartedAtNanoseconds
        )

        activeSessionID = sessionID
        accessibilityHiddenHostViews = [
            presenter.view,
            presenter.navigationController?.navigationBar,
            presenter.tabBarController?.tabBar
        ].compactMap { $0 }.map { ($0, $0.accessibilityElementsHidden) }
        accessibilityHiddenHostViews.forEach { $0.view.accessibilityElementsHidden = true }
        CrumbReporterLifecycle.shared.reporterPresentationDidBegin()

        if trigger == .shake {
            presentShakePrompt(context: context, from: presenter, sessionID: sessionID)
        } else {
            presentReporter(context: context, from: presenter, sessionID: sessionID)
        }
        return true
    }

    private func presentReporter(
        context: PresentationContext,
        from presenter: UIViewController,
        sessionID: UUID
    ) {
        guard activeSessionID == sessionID else { return }
        let reporter = ReporterViewController(
            screenshotArtifact: context.screenshotArtifact,
            screenshotCapture: context.screenshotCapture,
            screenshotMasking: context.screenshotMasking,
            settings: context.settings,
            location: context.location,
            trigger: context.trigger,
            triggeredAt: context.triggeredAt,
            invocationStartedAtNanoseconds: context.invocationStartedAtNanoseconds,
            onFinish: { [weak self] in self?.finish(sessionID: sessionID) }
        )
        let navigationController = UINavigationController(rootViewController: reporter)
        // A system page sheet promotes itself for the keyboard. The reporter owns
        // its content-sized panel instead, coordinating one keyboard transition.
        navigationController.modalPresentationStyle = .overFullScreen
        navigationController.modalTransitionStyle = .crossDissolve
        navigationController.view.backgroundColor = .clear
        navigationController.overrideUserInterfaceStyle = context.settings.reporter.theme.uiStyle
        navigationController.setNavigationBarHidden(true, animated: false)
        let appearance = CrumbDesign.navigationAppearance()
        navigationController.navigationBar.standardAppearance = appearance
        navigationController.navigationBar.scrollEdgeAppearance = appearance
        navigationController.navigationBar.compactAppearance = appearance
        navigationController.navigationBar.tintColor = CrumbDesign.Color.accentDark
        navigationController.view.accessibilityViewIsModal = true
        presentedController = navigationController
        navigationController.presentationController?.delegate = self
        presenter.present(navigationController, animated: true)
        CrumbQualityInstrumentation.record(
            kind: .formReady,
            startedAtNanoseconds: context.invocationStartedAtNanoseconds
        )
        navigationController.presentationController?.delegate = self
        isTransitioningFromShakePrompt = false
    }

    private func presentShakePrompt(
        context: PresentationContext,
        from presenter: UIViewController,
        sessionID: UUID
    ) {
        let prompt = ShakePromptViewController()
        prompt.overrideUserInterfaceStyle = context.settings.reporter.theme.uiStyle
        prompt.modalPresentationStyle = .overFullScreen
        prompt.modalTransitionStyle = .crossDissolve
        prompt.onReport = { [weak self, weak prompt, weak presenter] in
            guard let self, let prompt, let presenter,
                  self.activeSessionID == sessionID else { return }
            self.isTransitioningFromShakePrompt = true
            self.presentedController = nil
            prompt.dismiss(animated: true) { [weak self, weak presenter] in
                guard let self, let presenter,
                      self.activeSessionID == sessionID else { return }
                self.presentReporter(context: context, from: presenter, sessionID: sessionID)
            }
        }
        prompt.onDismiss = { [weak self, weak prompt] in
            guard let self, let prompt,
                  self.activeSessionID == sessionID else { return }
            self.presentedController = nil
            prompt.dismiss(animated: true) { [weak self] in
                self?.finish(sessionID: sessionID)
            }
        }
        presentedController = prompt
        presenter.present(prompt, animated: true)
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard presentationController.presentedViewController === presentedController else { return }
        if let activeSessionID {
            finish(sessionID: activeSessionID)
        }
    }

    func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool {
        guard let navigation = presentationController.presentedViewController as? UINavigationController,
              let reporter = navigation.viewControllers.first as? ReporterViewController else {
            return true
        }
        return !reporter.hasMeaningfulInput
    }

    func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
        guard let navigation = presentationController.presentedViewController as? UINavigationController,
              let reporter = navigation.viewControllers.first as? ReporterViewController else {
            return
        }
        reporter.requestCancel()
    }

    private func finish(sessionID: UUID) {
        guard activeSessionID == sessionID else { return }
        activeSessionID = nil
        presentedController = nil
        isTransitioningFromShakePrompt = false
        accessibilityHiddenHostViews.forEach {
            $0.view.accessibilityElementsHidden = $0.wasHidden
        }
        accessibilityHiddenHostViews = []
        CrumbReporterLifecycle.shared.reporterPresentationDidEnd()
        CrumbQualityInstrumentation.record(
            kind: .reporterClosed,
            startedAtNanoseconds: DispatchTime.now().uptimeNanoseconds
        )
    }

    private func reconcilePresentationState() {
        guard activeSessionID != nil,
              presentedController == nil,
              !isTransitioningFromShakePrompt else { return }
        activeSessionID = nil
    }

    private static func topViewController() -> UIViewController? {
        let window = CrumbWindowSelection.presentationWindow(
            scenes: UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .map { (isForegroundActive: $0.activationState == .foregroundActive, windows: $0.windows) },
            isKeyWindow: { $0.isKeyWindow }
        )

        var current = window?.rootViewController
        while true {
            if let presented = current?.presentedViewController {
                current = presented
            } else if let navigation = current as? UINavigationController {
                current = navigation.visibleViewController
            } else if let tabs = current as? UITabBarController {
                current = tabs.selectedViewController
            } else {
                return current
            }
        }
    }
}

@MainActor
private final class ShakePromptViewController: UIViewController {
    var onReport: (() -> Void)?
    var onDismiss: (() -> Void)?

    private let titleLabel = UILabel()
    private var didMoveInitialAccessibilityFocus = false
    private weak var promptCard: UIStackView?
    private weak var promptReport: UIButton?
    private var accessibilityWidthConstraints: [NSLayoutConstraint] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.accessibilityViewIsModal = true

        let dismissSurface = UIButton(type: .custom)
        dismissSurface.backgroundColor = .clear
        dismissSurface.accessibilityLabel = crumbLocalized("Cancel")
        dismissSurface.accessibilityIdentifier = "crumb.shake-dismiss"
        dismissSurface.addAction(UIAction { [weak self] _ in self?.onDismiss?() }, for: .touchUpInside)
        dismissSurface.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(dismissSurface)

        let card = UIStackView()
        card.axis = .horizontal
        card.alignment = .center
        card.spacing = CrumbDesign.Spacing.row
        card.layoutMargins = UIEdgeInsets(
            top: CrumbDesign.Spacing.inset,
            left: CrumbDesign.Spacing.inset,
            bottom: CrumbDesign.Spacing.inset,
            right: CrumbDesign.Spacing.inset
        )
        card.isLayoutMarginsRelativeArrangement = true
        let surface = CrumbGlassSurfaceView(
            fallbackColor: CrumbDesign.Color.canvas.withAlphaComponent(0.94),
            isInteractive: true,
            showsFallbackShadow: true
        )
        surface.layer.cornerRadius = CrumbDesign.Radius.prompt
        surface.layer.cornerCurve = .continuous
        surface.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(surface)
        card.translatesAutoresizingMaskIntoConstraints = false
        surface.contentView.addSubview(card)
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: surface.contentView.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: surface.contentView.trailingAnchor),
            card.topAnchor.constraint(equalTo: surface.contentView.topAnchor),
            card.bottomAnchor.constraint(equalTo: surface.contentView.bottomAnchor)
        ])

        let mark = CrumbMarkView(showsTile: true)
        mark.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            mark.widthAnchor.constraint(equalToConstant: CrumbDesign.Size.tapTarget),
            mark.heightAnchor.constraint(equalToConstant: CrumbDesign.Size.tapTarget)
        ])
        card.addArrangedSubview(mark)

        let copy = UIStackView()
        copy.axis = .vertical
        copy.spacing = CrumbDesign.Spacing.tight
        copy.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        titleLabel.text = crumbLocalized("Report a problem?")
        titleLabel.font = .preferredFont(forTextStyle: .headline).withWeight(.semibold)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        titleLabel.textColor = CrumbDesign.Color.ink
        titleLabel.accessibilityIdentifier = "crumb.shake-prompt-title"
        copy.addArrangedSubview(titleLabel)

        let message = UILabel()
        message.text = crumbLocalized("We noticed a shake on this screen.")
        message.font = .preferredFont(forTextStyle: .subheadline)
        message.adjustsFontForContentSizeCategory = true
        message.textColor = CrumbDesign.Color.secondaryText
        message.numberOfLines = 0
        copy.addArrangedSubview(message)
        card.addArrangedSubview(copy)

        let report = UIButton(type: .system)
        var reportConfiguration = UIButton.Configuration.plain()
        reportConfiguration.title = crumbLocalized("Report")
        reportConfiguration.baseForegroundColor = CrumbDesign.Color.accentDark
        reportConfiguration.contentInsets = NSDirectionalEdgeInsets(
            top: 10,
            leading: 12,
            bottom: 10,
            trailing: 12
        )
        reportConfiguration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            attributes in
            var updated = attributes
            updated.font = .preferredFont(forTextStyle: .headline).withWeight(.semibold)
            return updated
        }
        report.configuration = reportConfiguration
        report.accessibilityIdentifier = "crumb.shake-report"
        report.setContentHuggingPriority(.required, for: .horizontal)
        report.setContentCompressionResistancePriority(.required, for: .horizontal)
        report.addAction(UIAction { [weak self] _ in self?.onReport?() }, for: .touchUpInside)
        card.addArrangedSubview(report)
        promptCard = card
        promptReport = report
        accessibilityWidthConstraints = [
            copy.widthAnchor.constraint(equalTo: card.layoutMarginsGuide.widthAnchor),
            report.widthAnchor.constraint(equalTo: card.layoutMarginsGuide.widthAnchor)
        ]
        updatePromptLayout()

        NSLayoutConstraint.activate([
            dismissSurface.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dismissSurface.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            dismissSurface.topAnchor.constraint(equalTo: view.topAnchor),
            dismissSurface.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: CrumbDesign.Spacing.row),
            surface.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -CrumbDesign.Spacing.row),
            surface.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            surface.heightAnchor.constraint(greaterThanOrEqualToConstant: 74)
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didMoveInitialAccessibilityFocus else { return }
        didMoveInitialAccessibilityFocus = true
        UIAccessibility.post(notification: .screenChanged, argument: titleLabel)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            updatePromptLayout()
        }
    }

    private func updatePromptLayout() {
        let accessibility = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        promptCard?.axis = accessibility ? .vertical : .horizontal
        promptCard?.alignment = accessibility ? .leading : .center
        promptReport?.setContentHuggingPriority(accessibility ? .defaultLow : .required, for: .horizontal)
        accessibilityWidthConstraints.forEach { $0.isActive = accessibility }
    }
}

private final class CrumbMarkView: UIView {
    private let showsTile: Bool

    init(showsTile: Bool = false) {
        self.showsTile = showsTile
        super.init(frame: .zero)
        backgroundColor = showsTile ? CrumbDesign.Color.markTile : .clear
        if showsTile {
            layer.cornerRadius = CrumbDesign.Radius.control
            layer.cornerCurve = .continuous
            // draw(_:) fills the whole square, so the corners need clipping.
            clipsToBounds = true
        }
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        super.draw(rect)
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let glyphSize = min(24, min(bounds.width, bounds.height))
        let scale = glyphSize / 64
        let offset = CGPoint(
            x: (bounds.width - glyphSize) / 2,
            y: (bounds.height - glyphSize) / 2
        )
        let dotColor = showsTile ? UIColor.white : CrumbDesign.Color.ink
        context.setFillColor(dotColor.cgColor)
        let points: [CGPoint] = [
            CGPoint(x: 12, y: 12), CGPoint(x: 32, y: 12), CGPoint(x: 52, y: 12),
            CGPoint(x: 12, y: 32), CGPoint(x: 52, y: 32),
            CGPoint(x: 12, y: 52), CGPoint(x: 32, y: 52), CGPoint(x: 52, y: 52)
        ]
        for point in points {
            let center = CGPoint(x: offset.x + point.x * scale, y: offset.y + point.y * scale)
            let radius = 5.5 * scale
            context.fillEllipse(in: CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            ))
        }
        context.setStrokeColor(CrumbDesign.Color.accent.cgColor)
        context.setLineWidth(6 * scale)
        let center = CGPoint(x: offset.x + 32 * scale, y: offset.y + 32 * scale)
        let radius = 8.5 * scale
        context.strokeEllipse(in: CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        ))
    }
}

private final class CrumbCategoryControl: UIControl {
    private static let inset: CGFloat = 3
    private let buttons: [UIButton]
    private let stack = UIStackView()
    private(set) var selectedSegmentIndex = 0

    init(items: [String]) {
        buttons = items.enumerated().map { index, title in
            let button = UIButton(type: .custom)
            button.tag = index
            button.setTitle(title, for: .normal)
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.titleLabel?.minimumScaleFactor = 0.75
            button.heightAnchor.constraint(
                greaterThanOrEqualToConstant: CrumbDesign.Size.tapTarget - 2 * Self.inset
            ).isActive = true
            button.setTitleColor(CrumbDesign.Color.secondaryText, for: .normal)
            button.accessibilityLabel = title
            return button
        }
        super.init(frame: .zero)

        backgroundColor = CrumbDesign.Color.mutedSurface
        layer.cornerRadius = CrumbDesign.Radius.control
        layer.cornerCurve = .continuous
        accessibilityIdentifier = "crumb.category"

        buttons.forEach(stack.addArrangedSubview)
        stack.distribution = .fillEqually
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Self.inset),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.inset),
            heightAnchor.constraint(greaterThanOrEqualToConstant: CrumbDesign.Size.tapTarget)
        ])
        buttons.forEach { button in
            button.addAction(UIAction { [weak self, weak button] _ in
                guard let self, let button else { return }
                self.setSelectedSegmentIndex(button.tag, sendsEvent: true)
            }, for: .touchUpInside)
        }
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setSelectedSegmentIndex(_ index: Int, sendsEvent: Bool = false) {
        guard buttons.indices.contains(index) else { return }
        selectedSegmentIndex = index
        updateAppearance()
        if sendsEvent { sendActions(for: .valueChanged) }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateAppearance()
    }

    private func updateAppearance() {
        // Three long words don't fit side by side at the largest text sizes.
        stack.axis = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
            ? .vertical
            : .horizontal
        for (index, button) in buttons.enumerated() {
            let selected = index == selectedSegmentIndex
            button.backgroundColor = selected ? CrumbDesign.Color.elevatedSurface : .clear
            button.layer.cornerRadius = selected ? CrumbDesign.Radius.control - Self.inset : 0
            button.layer.cornerCurve = .continuous
            button.layer.shadowColor = selected ? CrumbDesign.Color.ink.cgColor : nil
            button.layer.shadowOpacity = selected ? 0.10 : 0
            button.layer.shadowRadius = selected ? 3 : 0
            button.layer.shadowOffset = selected ? CGSize(width: 0, height: 1) : .zero
            button.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
                .withWeight(selected ? .semibold : .regular)
            button.setTitleColor(
                selected ? CrumbDesign.Color.ink : CrumbDesign.Color.secondaryText,
                for: .normal
            )
            button.accessibilityTraits = selected ? [.button, .selected] : .button
        }
    }
}

@MainActor
private final class ReporterViewController: UIViewController, UITextViewDelegate, UIGestureRecognizerDelegate {
    private var screenshotArtifact: CrumbScreenshotArtifact?
    private let screenshotCapture: CrumbScreenshotCaptureState
    private let screenshotMasking: CrumbScreenshotMaskingState
    private let settings: CrumbReportSettings
    private let location: String
    private let trigger: CrumbInvocation
    private let triggeredAt: Date
    private let invocationStartedAtNanoseconds: UInt64
    private let onFinish: () -> Void

    private var diagnostics: CrumbDiagnosticsSnapshot?
    private let categoryControl = CrumbCategoryControl(
        items: ["Bug", "Feedback", "Other"].map(crumbLocalized)
    )
    private let descriptionView = UITextView()
    private let descriptionPlaceholder = UILabel()
    private let submitButton = UIButton(type: .system)
    private let reviewHeaderButton = UIButton(type: .system)
    private let keyboardStatusRow = UIStackView()
    private let screenshotStatusLabel = UILabel()
    private let formSurfaceView = CrumbGlassSurfaceView(fallbackColor: CrumbDesign.Color.canvas)
    private var composerHeightConstraint: NSLayoutConstraint?
    private var composerBottomConstraint: NSLayoutConstraint?
    private var keyboardFrameInScreen: CGRect?
    private var isEditingDescription = false
    private weak var formScrollView: UIScrollView?
    private weak var contentStack: UIStackView?
    private weak var descriptionCard: CrumbCardView?
    private weak var screenshotCard: UIView?
    private var diagnosticsTask: Task<Void, Never>?
    private var didNotifyFinish = false
    private var didMoveInitialAccessibilityFocus = false
    private let backdropControl = UIControl()
    private var composerAnimator: UIViewPropertyAnimator?
    private var composerDragOrigin: CGFloat = 0
    private var isDraggingFromGrabber = false
    private var isSending = false
    private weak var privacyNote: UILabel?

    private var reviewsBeforeSending: Bool { settings.reporter.reviewBeforeSending }

    var hasMeaningfulInput: Bool {
        (settings.reporter.visibleFields.contains(.category) && categoryControl.selectedSegmentIndex != 0)
            || !descriptionView.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(
        screenshotArtifact: CrumbScreenshotArtifact?,
        screenshotCapture: CrumbScreenshotCaptureState,
        screenshotMasking: CrumbScreenshotMaskingState,
        settings: CrumbReportSettings,
        location: String,
        trigger: CrumbInvocation,
        triggeredAt: Date,
        invocationStartedAtNanoseconds: UInt64,
        onFinish: @escaping () -> Void
    ) {
        self.screenshotArtifact = screenshotArtifact
        self.screenshotCapture = screenshotCapture
        self.screenshotMasking = screenshotMasking
        self.settings = settings
        self.location = location
        self.trigger = trigger
        self.triggeredAt = triggeredAt
        self.invocationStartedAtNanoseconds = invocationStartedAtNanoseconds
        self.onFinish = onFinish
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        diagnosticsTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = crumbLocalized("Report a problem")
        view.backgroundColor = UIColor.black.withAlphaComponent(0.2)
        backdropControl.accessibilityLabel = crumbLocalized("Cancel")
        backdropControl.accessibilityIdentifier = "crumb.reporter-backdrop"
        backdropControl.isAccessibilityElement = true
        backdropControl.accessibilityTraits = .button
        backdropControl.translatesAutoresizingMaskIntoConstraints = false
        backdropControl.addAction(UIAction { [weak self] _ in self?.requestCancel() }, for: .touchUpInside)
        view.addSubview(backdropControl)
        NSLayoutConstraint.activate([
            backdropControl.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdropControl.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backdropControl.topAnchor.constraint(equalTo: view.topAnchor)
        ])

        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragComposer(_:)))
        drag.delegate = self
        view.addGestureRecognizer(drag)

        formSurfaceView.layer.cornerRadius = CrumbDesign.Radius.sheet
        formSurfaceView.layer.cornerCurve = .continuous
        formSurfaceView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(formSurfaceView)

        NSLayoutConstraint.activate([
            backdropControl.bottomAnchor.constraint(equalTo: formSurfaceView.topAnchor),
            formSurfaceView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            formSurfaceView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            formSurfaceView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        let grabber = UIButton(type: .system)
        grabber.accessibilityLabel = crumbLocalized("Cancel")
        grabber.accessibilityIdentifier = "crumb.reporter-grabber"
        grabber.translatesAutoresizingMaskIntoConstraints = false
        grabber.addAction(UIAction { [weak self] _ in self?.requestCancel() }, for: .touchUpInside)
        formSurfaceView.addSubview(grabber)
        let grabberLine = UIView()
        grabberLine.isUserInteractionEnabled = false
        grabberLine.backgroundColor = CrumbDesign.Color.disabled
        grabberLine.layer.cornerRadius = 2.5
        grabberLine.translatesAutoresizingMaskIntoConstraints = false
        grabber.addSubview(grabberLine)
        NSLayoutConstraint.activate([
            grabber.topAnchor.constraint(equalTo: formSurfaceView.topAnchor),
            grabber.centerXAnchor.constraint(equalTo: formSurfaceView.centerXAnchor),
            grabber.widthAnchor.constraint(equalToConstant: 76),
            grabber.heightAnchor.constraint(equalToConstant: 27),
            grabberLine.centerXAnchor.constraint(equalTo: grabber.centerXAnchor),
            grabberLine.centerYAnchor.constraint(equalTo: grabber.centerYAnchor),
            grabberLine.widthAnchor.constraint(equalToConstant: 38),
            grabberLine.heightAnchor.constraint(equalToConstant: 5)
        ])

        let content = UIStackView()
        content.axis = .vertical
        content.spacing = CrumbDesign.Spacing.section
        content.translatesAutoresizingMaskIntoConstraints = false
        contentStack = content

        let scrollView = UIScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        scrollView.addSubview(content)

        formScrollView = scrollView
        let composerHeight = scrollView.heightAnchor.constraint(equalToConstant: 580)
        composerHeight.priority = UILayoutPriority(999)
        composerHeightConstraint = composerHeight

        let composerBottom = scrollView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        composerBottomConstraint = composerBottom
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            composerHeight,
            scrollView.topAnchor.constraint(equalTo: formSurfaceView.topAnchor, constant: 27),
            formSurfaceView.topAnchor.constraint(
                greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor,
                constant: CrumbDesign.Spacing.compact
            ),
            composerBottom,
            content.leadingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.leadingAnchor,
                constant: CrumbDesign.Spacing.page
            ),
            content.trailingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.trailingAnchor,
                constant: -CrumbDesign.Spacing.page
            ),
            content.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: CrumbDesign.Spacing.compact),
            content.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -CrumbDesign.Spacing.section),
            content.widthAnchor.constraint(
                equalTo: scrollView.frameLayoutGuide.widthAnchor,
                constant: -2 * CrumbDesign.Spacing.page
            )
        ])

        let header = UIStackView()
        header.axis = .horizontal
        header.alignment = .center
        header.heightAnchor.constraint(greaterThanOrEqualToConstant: CrumbDesign.Size.tapTarget).isActive = true
        // Like system navigation bars, the header stops growing before its buttons clip.
        header.maximumContentSizeCategory = .extraExtraExtraLarge

        let cancel = UIButton(type: .system)
        cancel.setTitle(crumbLocalized("Cancel"), for: .normal)
        cancel.setTitleColor(CrumbDesign.Color.secondaryText, for: .normal)
        cancel.titleLabel?.font = .preferredFont(forTextStyle: .body)
        cancel.titleLabel?.adjustsFontForContentSizeCategory = true
        cancel.contentHorizontalAlignment = .leading
        cancel.addAction(UIAction { [weak self] _ in self?.requestCancel() }, for: .touchUpInside)
        cancel.widthAnchor.constraint(equalToConstant: 72).isActive = true
        cancel.heightAnchor.constraint(greaterThanOrEqualToConstant: CrumbDesign.Size.tapTarget).isActive = true
        cancel.titleLabel?.adjustsFontSizeToFitWidth = true
        cancel.titleLabel?.minimumScaleFactor = 0.75
        header.addArrangedSubview(cancel)

        let headerTitle = UILabel()
        headerTitle.text = crumbLocalized("Report a problem")
        headerTitle.font = .preferredFont(forTextStyle: .headline).withWeight(.semibold)
        headerTitle.adjustsFontForContentSizeCategory = true
        headerTitle.textColor = CrumbDesign.Color.ink
        headerTitle.textAlignment = .center
        headerTitle.accessibilityIdentifier = "crumb.reporter-title"
        header.addArrangedSubview(headerTitle)

        reviewHeaderButton.setTitle(
            crumbLocalized(reviewsBeforeSending ? "Review" : "Send"),
            for: .normal
        )
        reviewHeaderButton.setTitleColor(CrumbDesign.Color.accentDark, for: .normal)
        reviewHeaderButton.setTitleColor(CrumbDesign.Color.disabled, for: .disabled)
        reviewHeaderButton.titleLabel?.font = .preferredFont(forTextStyle: .headline).withWeight(.semibold)
        reviewHeaderButton.titleLabel?.adjustsFontForContentSizeCategory = true
        reviewHeaderButton.contentHorizontalAlignment = .trailing
        reviewHeaderButton.isEnabled = false
        reviewHeaderButton.addAction(UIAction { [weak self] _ in self?.continueDraft() }, for: .touchUpInside)
        reviewHeaderButton.widthAnchor.constraint(equalToConstant: 72).isActive = true
        reviewHeaderButton.heightAnchor.constraint(greaterThanOrEqualToConstant: CrumbDesign.Size.tapTarget)
            .isActive = true
        reviewHeaderButton.titleLabel?.adjustsFontSizeToFitWidth = true
        reviewHeaderButton.titleLabel?.minimumScaleFactor = 0.75
        header.addArrangedSubview(reviewHeaderButton)
        content.addArrangedSubview(header)

        categoryControl.addAction(
            UIAction { [weak self] _ in self?.updateSubmitButton() },
            for: .valueChanged
        )
        categoryControl.isHidden = !settings.reporter.visibleFields.contains(.category)
        content.addArrangedSubview(categoryControl)

        let descriptionCard = CrumbCardView()
        descriptionCard.axis = .vertical
        descriptionCard.spacing = CrumbDesign.Spacing.tight
        descriptionCard.layoutMargins = .zero
        descriptionCard.isLayoutMarginsRelativeArrangement = true
        CrumbDesign.styleCard(descriptionCard, fill: CrumbDesign.Color.elevatedSurface)
        self.descriptionCard = descriptionCard

        descriptionView.font = .preferredFont(forTextStyle: .body)
        descriptionView.adjustsFontForContentSizeCategory = true
        descriptionView.backgroundColor = .clear
        descriptionView.textColor = CrumbDesign.Color.ink
        descriptionView.isScrollEnabled = false
        descriptionView.textContainerInset = UIEdgeInsets(
            top: CrumbDesign.Spacing.inset,
            left: CrumbDesign.Spacing.inset,
            bottom: CrumbDesign.Spacing.inset,
            right: CrumbDesign.Spacing.inset
        )
        descriptionView.textContainer.lineFragmentPadding = 0
        descriptionView.accessibilityLabel = crumbLocalized("Problem description")
        descriptionView.accessibilityIdentifier = "crumb.description"
        descriptionView.delegate = self
        descriptionPlaceholder.text = crumbLocalized("What happened?")
        descriptionPlaceholder.font = .preferredFont(forTextStyle: .body)
        descriptionPlaceholder.adjustsFontForContentSizeCategory = true
        descriptionPlaceholder.textColor = CrumbDesign.Color.tertiaryText
        descriptionPlaceholder.isAccessibilityElement = false
        descriptionPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        descriptionView.addSubview(descriptionPlaceholder)
        NSLayoutConstraint.activate([
            descriptionPlaceholder.leadingAnchor.constraint(equalTo: descriptionView.leadingAnchor, constant: CrumbDesign.Spacing.inset),
            descriptionPlaceholder.topAnchor.constraint(equalTo: descriptionView.topAnchor, constant: CrumbDesign.Spacing.inset)
        ])
        let descriptionHeightConstraint = descriptionView.heightAnchor.constraint(
            greaterThanOrEqualToConstant: 118
        )
        descriptionHeightConstraint.isActive = true
        descriptionCard.addArrangedSubview(descriptionView)

        content.addArrangedSubview(descriptionCard)

        keyboardStatusRow.axis = .horizontal
        keyboardStatusRow.alignment = .center
        keyboardStatusRow.spacing = CrumbDesign.Spacing.compact
        keyboardStatusRow.isHidden = true

        let screenshotChip = UIStackView()
        screenshotChip.axis = .horizontal
        screenshotChip.layoutMargins = UIEdgeInsets(
            top: CrumbDesign.Spacing.compact,
            left: CrumbDesign.Spacing.row,
            bottom: CrumbDesign.Spacing.compact,
            right: CrumbDesign.Spacing.row
        )
        screenshotChip.isLayoutMarginsRelativeArrangement = true
        screenshotChip.backgroundColor = CrumbDesign.Color.mutedSurface
        screenshotChip.layer.cornerRadius = 16
        screenshotChip.layer.cornerCurve = .continuous
        screenshotStatusLabel.text = crumbLocalized(screenshotArtifact == nil ? "Screenshot off" : "Screenshot on")
        screenshotStatusLabel.font = .preferredFont(forTextStyle: .caption1)
        screenshotStatusLabel.adjustsFontForContentSizeCategory = true
        screenshotStatusLabel.textColor = CrumbDesign.Color.secondaryText
        screenshotStatusLabel.accessibilityIdentifier = "crumb.keyboard-screenshot-status"
        screenshotChip.addArrangedSubview(screenshotStatusLabel)
        screenshotChip.setContentHuggingPriority(.required, for: .horizontal)
        keyboardStatusRow.addArrangedSubview(screenshotChip)
        keyboardStatusRow.addArrangedSubview(UIView())
        content.addArrangedSubview(keyboardStatusRow)

        if let screenshot = screenshotArtifact?.preview {
            let screenshotCard = CrumbCardView()
            screenshotCard.stackAtLargestText(rowAlignment: .center)
            screenshotCard.spacing = CrumbDesign.Spacing.row
            screenshotCard.layoutMargins = UIEdgeInsets(
                top: CrumbDesign.Spacing.inset,
                left: CrumbDesign.Spacing.inset,
                bottom: CrumbDesign.Spacing.inset,
                right: CrumbDesign.Spacing.inset
            )
            screenshotCard.isLayoutMarginsRelativeArrangement = true
            CrumbDesign.styleCard(screenshotCard, fill: CrumbDesign.Color.surface)
            self.screenshotCard = screenshotCard

            let imageView = UIImageView(image: screenshot)
            imageView.contentMode = .scaleAspectFill
            imageView.backgroundColor = CrumbDesign.Color.darkSurface
            imageView.layer.cornerRadius = CrumbDesign.Radius.thumbnail
            imageView.layer.cornerCurve = .continuous
            imageView.clipsToBounds = true
            imageView.accessibilityLabel = screenshotMasking == .applied
                ? crumbLocalized("Masked screenshot preview")
                : crumbLocalized("Screenshot preview")
            imageView.accessibilityTraits = [.image, .button]
            imageView.isAccessibilityElement = true
            imageView.widthAnchor.constraint(equalToConstant: 44).isActive = true
            imageView.heightAnchor.constraint(equalToConstant: 58).isActive = true
            screenshotCard.addArrangedSubview(imageView)

            let screenshotCopy = UIStackView()
            screenshotCopy.axis = .vertical
            screenshotCopy.spacing = CrumbDesign.Spacing.tight
            screenshotCopy.addArrangedSubview(CrumbDesign.label(
                crumbLocalized("Screenshot attached"),
                style: .subheadline,
                weight: .medium
            ))
            screenshotCopy.addArrangedSubview(CrumbDesign.label(
                screenshotMasking == .applied
                    ? crumbLocalized("Sensitive fields masked · tap to preview")
                    : crumbLocalized("Tap to preview"),
                style: .caption1,
                color: CrumbDesign.Color.mutedText
            ))
            screenshotCard.addArrangedSubview(screenshotCopy)

            imageView.isUserInteractionEnabled = true
            imageView.addGestureRecognizer(
                UITapGestureRecognizer(target: self, action: #selector(previewScreenshot))
            )
            screenshotCopy.isUserInteractionEnabled = true
            screenshotCopy.addGestureRecognizer(
                UITapGestureRecognizer(target: self, action: #selector(previewScreenshot))
            )
            imageView.accessibilityHint = crumbLocalized("Opens the screenshot preview")

            let remove = UIButton(type: .system)
            remove.setTitle(crumbLocalized("Remove"), for: .normal)
            remove.setTitleColor(CrumbDesign.Color.accentDark, for: .normal)
            remove.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
            remove.titleLabel?.adjustsFontForContentSizeCategory = true
            remove.setContentCompressionResistancePriority(.required, for: .horizontal)
            remove.addAction(UIAction { [weak self] _ in self?.removeScreenshot() }, for: .touchUpInside)
            remove.heightAnchor.constraint(greaterThanOrEqualToConstant: CrumbDesign.Size.tapTarget).isActive = true
            screenshotCard.addArrangedSubview(remove)
            content.addArrangedSubview(screenshotCard)
        }

        submitButton.configuration = CrumbDesign.primaryButton(
            title: crumbLocalized(reviewsBeforeSending ? "Review report" : "Send report")
        )
        submitButton.isEnabled = false
        submitButton.accessibilityIdentifier = reviewsBeforeSending
            ? "crumb.review-draft"
            : "crumb.submit-report"
        submitButton.addAction(UIAction { [weak self] _ in self?.continueDraft() }, for: .touchUpInside)
        submitButton.heightAnchor.constraint(greaterThanOrEqualToConstant: CrumbDesign.Size.primaryAction).isActive = true
        // Keeps the title on one line; it is already about twice its usual size.
        submitButton.maximumContentSizeCategory = .accessibilityMedium
        content.addArrangedSubview(submitButton)

        if !reviewsBeforeSending {
            // Without the review step this is the only privacy note the user
            // sees. It must stay true for a full, unmasked screenshot.
            let privacyNote = CrumbDesign.label(
                crumbLocalized("Crumb doesn’t record keystrokes or location. If a screenshot is attached, check it for private details."),
                style: .caption1,
                color: CrumbDesign.Color.mutedText
            )
            privacyNote.textAlignment = .center
            content.addArrangedSubview(privacyNote)
            self.privacyNote = privacyNote
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillChangeFrame(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil
        )
        gatherDiagnostics()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !descriptionView.isFirstResponder {
            isEditingDescription = false
            keyboardFrameInScreen = nil
            composerBottomConstraint?.constant = 0
            setKeyboardLayout(false)
            setExpandedControlsVisible(true)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updateComposerHeight()
        guard !didMoveInitialAccessibilityFocus else { return }
        didMoveInitialAccessibilityFocus = true
        UIAccessibility.post(notification: .screenChanged, argument: navigationController?.navigationBar)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            notifyFinish()
        }
    }

    func textViewDidChange(_ textView: UITextView) {
        let isEmpty = textView.text.isEmpty
        descriptionPlaceholder.isHidden = !isEmpty
        updateSubmitButton()
        updateComposerHeight()
        view.layoutIfNeeded()
        if let caret = descriptionView.selectedTextRange.map({ descriptionView.caretRect(for: $0.end) }),
           let formScrollView {
            let visibleCaret = descriptionView.convert(caret, to: formScrollView).insetBy(dx: 0, dy: -12)
            formScrollView.scrollRectToVisible(visibleCaret, animated: false)
        }
    }

    func textViewShouldBeginEditing(_ textView: UITextView) -> Bool {
        isEditingDescription = true
        setExpandedControlsVisible(false)
        UIView.performWithoutAnimation { self.keyboardStatusRow.alpha = 1 }
        return true
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        descriptionCard?.setBorder(CrumbDesign.Color.accent, width: CrumbDesign.Border.focus)
    }

    func textViewShouldEndEditing(_ textView: UITextView) -> Bool {
        // Capture intent before keyboard notifications: isFirstResponder can still
        // be true during dismissal, especially after rotation.
        isEditingDescription = false
        UIView.performWithoutAnimation { self.keyboardStatusRow.alpha = 0 }
        return true
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        setExpandedControlsVisible(true)
        descriptionCard?.setBorder(CrumbDesign.Color.divider, width: CrumbDesign.Border.hairline)
    }

    private func setExpandedControlsVisible(_ visible: Bool) {
        // Remove these pixels as soon as focus changes, but retain their layout
        // until keyboardWillChangeFrame coordinates the panel's size and position.
        let controls: [UIView?] = [categoryControl, screenshotCard, submitButton, privacyNote]
        UIView.performWithoutAnimation {
            for control in controls.compactMap({ $0 }) {
                control.alpha = visible ? 1 : 0
                control.isUserInteractionEnabled = visible
                control.accessibilityElementsHidden = !visible
            }
        }
    }

    private func setKeyboardLayout(_ editing: Bool) {
        categoryControl.isHidden = editing || !settings.reporter.visibleFields.contains(.category)
        screenshotCard?.isHidden = editing || screenshotArtifact == nil
        submitButton.isHidden = editing
        privacyNote?.isHidden = editing
        keyboardStatusRow.isHidden = !editing
        updateSubmitButton()
        updateComposerHeight()
    }

    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        guard navigationController?.topViewController === self,
              view.window != nil,
              let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        view.layoutIfNeeded()
        keyboardFrameInScreen = frame
        let overlap = keyboardOverlap()
        // Collapse the form and move it above the keyboard in the SAME transaction.
        // Updating the form in didBeginEditing first would move it down, then up.
        setKeyboardLayout(isEditingDescription && overlap > 0)
        composerBottomConstraint?.constant = -overlap
        let duration = notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
        let curve = notification.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 0
        UIView.animate(withDuration: duration, delay: 0,
                       options: [UIView.AnimationOptions(rawValue: curve << 16), .beginFromCurrentState, .allowUserInteraction]) {
            self.view.layoutIfNeeded()
        }
    }

    private func keyboardOverlap() -> CGFloat {
        guard let keyboardFrameInScreen, let window = view.window else { return 0 }
        let windowFrame = window.convert(keyboardFrameInScreen, from: window.screen.coordinateSpace)
        let frame = view.convert(windowFrame, from: window)
        let intersection = view.bounds.intersection(frame)
        // Undocked keyboards do not determine the panel's bottom edge.
        guard !intersection.isNull, intersection.maxY >= view.bounds.maxY - 1,
              intersection.width >= view.bounds.width * 0.8 else { return 0 }
        return max(0, view.bounds.maxY - view.safeAreaInsets.bottom - intersection.minY)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        composerBottomConstraint?.constant = -keyboardOverlap()
        updateComposerHeight()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        isDraggingFromGrabber = false
        guard navigationController?.topViewController === self,
              touch.location(in: view).y >= formSurfaceView.frame.minY else { return false }
        var touchedView = touch.view
        while let current = touchedView, current !== view {
            if current is UITextView { return false }
            if current is UIControl {
                isDraggingFromGrabber = current.accessibilityIdentifier == "crumb.reporter-grabber"
                return isDraggingFromGrabber
            }
            touchedView = current.superview
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
              let scrollView = formScrollView else { return false }
        let velocity = pan.velocity(in: view)
        return velocity.y > abs(velocity.x)
            && (isDraggingFromGrabber || scrollView.contentOffset.y <= -scrollView.adjustedContentInset.top + 1)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        otherGestureRecognizer === formScrollView?.panGestureRecognizer
    }

    @objc private func dragComposer(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            composerDragOrigin = formSurfaceView.layer.presentation()?.affineTransform().ty
                ?? formSurfaceView.transform.ty
            composerAnimator?.stopAnimation(true)
            composerAnimator = nil
            setComposerTranslation(composerDragOrigin)
        case .changed:
            if !isDraggingFromGrabber {
                formScrollView?.contentOffset.y = -(formScrollView?.adjustedContentInset.top ?? 0)
            }
            setComposerTranslation(max(0, composerDragOrigin + gesture.translation(in: view).y))
        case .ended:
            let distance = formSurfaceView.transform.ty
            let shouldDismiss = distance > max(80, formSurfaceView.bounds.height * 0.2)
                || (distance > 20 && gesture.velocity(in: view).y > 650)
            if shouldDismiss && !hasMeaningfulInput {
                let animator = UIViewPropertyAnimator(duration: 0.25, dampingRatio: 1) { [weak self] in
                    guard let self else { return }
                    self.setComposerTranslation(self.view.bounds.height)
                }
                animator.addCompletion { [weak self] position in
                    if position == .end { self?.cancelImmediately(animated: false) }
                }
                composerAnimator = animator
                animator.startAnimation()
            } else {
                restoreComposerPosition()
                if shouldDismiss { requestCancel() }
            }
        case .cancelled, .failed:
            restoreComposerPosition()
        default:
            break
        }
    }

    private func setComposerTranslation(_ translation: CGFloat) {
        let transform = CGAffineTransform(translationX: 0, y: translation)
        formSurfaceView.transform = transform
        formScrollView?.transform = transform
        let dimming = max(0, 1 - translation / max(1, formSurfaceView.bounds.height))
        view.backgroundColor = UIColor.black.withAlphaComponent(0.2 * dimming)
    }

    private func restoreComposerPosition() {
        let animator = UIViewPropertyAnimator(duration: 0.3, dampingRatio: 1) { [weak self] in
            self?.setComposerTranslation(0)
        }
        composerAnimator = animator
        animator.startAnimation()
    }

    private func updateComposerHeight() {
        guard let contentStack, view.bounds.width > 2 * CrumbDesign.Spacing.page else { return }
        let fittingSize = contentStack.systemLayoutSizeFitting(
            CGSize(
                width: view.bounds.width - 2 * CrumbDesign.Spacing.page,
                height: UIView.layoutFittingCompressedSize.height
            ),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        // Top/bottom scroll-content padding. The required safe-area constraint
        // caps this preferred height; longer forms scroll rather than overflowing.
        let requestedHeight = ceil(fittingSize.height)
            + CrumbDesign.Spacing.compact + CrumbDesign.Spacing.section
        guard let composerHeightConstraint,
              abs(composerHeightConstraint.constant - requestedHeight) > 0.5 else { return }
        composerHeightConstraint.constant = requestedHeight
    }

    func textView(
        _ textView: UITextView,
        shouldChangeTextIn range: NSRange,
        replacementText text: String
    ) -> Bool {
        if text == "\n" {
            textView.resignFirstResponder()
            return false
        }
        guard let current = textView.text,
              let swiftRange = Range(range, in: current) else { return false }
        return current.replacingCharacters(in: swiftRange, with: text).unicodeScalars.count <= 4_000
    }

    @objc private func previewScreenshot() {
        guard let screenshot = screenshotArtifact?.preview else { return }
        present(
            ScreenshotPreviewViewController(image: screenshot, masked: screenshotMasking == .applied),
            animated: true
        )
    }

    private func gatherDiagnostics() {
        let options = settings.diagnostics
        let evidence = settings.evidence
        let location = location
        let screenContext = settings.screenContext
        diagnosticsTask = Task { [weak self] in
            let diagnostics = await Task.detached(priority: .userInitiated) {
                OnDemandDiagnosticsCollector.capture(
                    location: location,
                    options: options,
                    evidence: evidence,
                    screenContext: screenContext
                )
            }.value
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.diagnostics = diagnostics
            CrumbQualityInstrumentation.record(
                kind: .diagnosticsReady,
                startedAtNanoseconds: self.invocationStartedAtNanoseconds
            )
            self.updateSubmitButton()
        }
    }

    private func updateSubmitButton() {
        let hasDescription = !descriptionView.text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
        let isReady = hasDescription && diagnostics != nil && !isSending
        submitButton.isEnabled = isReady
        reviewHeaderButton.isEnabled = isReady
    }

    private func removeScreenshot() {
        screenshotArtifact = nil
        screenshotStatusLabel.text = crumbLocalized("Screenshot off")
        guard let screenshotCard else { return }
        contentStack?.removeArrangedSubview(screenshotCard)
        screenshotCard.removeFromSuperview()
    }

    private struct Draft {
        let category: String
        let description: String
        let diagnostics: CrumbDiagnosticsSnapshot
        let envelope: CrumbSerializedReportEnvelope
    }

    private func continueDraft() {
        if reviewsBeforeSending { reviewDraft() } else { sendDraft() }
    }

    private func buildDraft() -> Draft? {
        guard let diagnostics else { return nil }
        let categoryIndex = max(0, min(categoryControl.selectedSegmentIndex, 2))
        let category = ["Bug", "Feedback", "Other"][categoryIndex]
        let description = descriptionView.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = CrumbReportBuildInput(
            reportID: Crumb.newReportID(),
            trigger: trigger,
            triggeredAt: triggeredAt,
            submittedAt: Date(),
            runtime: CrumbReportRuntime(
                osVersion: UIDevice.current.systemVersion,
                deviceFamily: UIDevice.current.model,
                locale: Locale.current.identifier,
                timezone: TimeZone.current.identifier
            ),
            category: category,
            description: description,
            diagnostics: diagnostics,
            screenshotCapture: screenshotCapture,
            screenshotMasking: screenshotMasking,
            artifacts: screenshotArtifact.map { [$0.manifest] } ?? [],
            customContext: settings.customContext,
            policyStatus: settings.policyStatus,
            workspacePolicyVersion: settings.workspacePolicyVersion
        )

        do {
            return Draft(
                category: category,
                description: description,
                diagnostics: diagnostics,
                envelope: try Crumb.buildReport(input)
            )
        } catch {
            let alert = UIAlertController(
                title: crumbLocalized("Couldn’t create draft"),
                message: crumbLocalized("The local report envelope could not be serialized."),
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: crumbLocalized("OK"), style: .default))
            present(alert, animated: true)
            return nil
        }
    }

    private func reviewDraft() {
        guard let draft = buildDraft() else { return }
        let summary = DraftSummaryViewController(
            category: draft.category,
            description: draft.description,
            screenshotArtifact: screenshotArtifact,
            screenshotWasMasked: screenshotArtifact != nil && screenshotMasking == .applied,
            diagnostics: draft.diagnostics,
            envelope: draft.envelope,
            onRemoveScreenshot: { [weak self] in self?.removeScreenshot() },
            onDone: { [weak self] in self?.finish() }
        )
        // End editing explicitly so navigation does not restore keyboard focus
        // before the expanded form is restored when returning from review.
        descriptionView.resignFirstResponder()
        navigationController?.pushViewController(summary, animated: true)
    }

    /// Saves the report to the durable queue straight from the form.
    private func sendDraft() {
        guard !isSending, let draft = buildDraft() else { return }
        descriptionView.resignFirstResponder()
        setSending(true)
        UIAccessibility.post(
            notification: .announcement,
            argument: crumbLocalized("Saving report locally")
        )

        let envelope = draft.envelope
        let artifacts = screenshotArtifact.map {
            [CrumbQueueArtifact(manifest: $0.manifest, data: $0.encodedData)]
        } ?? []
        Task { [weak self] in
            do {
                _ = try await CrumbReportQueue.shared.enqueue(
                    envelope: envelope,
                    artifacts: artifacts
                )
                guard let self else { return }
                CrumbReporterLifecycle.shared.reportDidQueue()
                UIAccessibility.post(
                    notification: .announcement,
                    argument: crumbLocalized("Report saved")
                )
                self.finish()
            } catch {
                guard let self else { return }
                self.setSending(false, failed: true)
                let message = error as? CrumbReportQueueError == .queueFull
                    ? crumbLocalized("The on-device queue is full. No existing report was deleted.")
                    : crumbLocalized("The report was not saved. Nothing was sent; please try again.")
                let alert = UIAlertController(
                    title: crumbLocalized("Couldn’t save report"),
                    message: message,
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: crumbLocalized("OK"), style: .default))
                self.present(alert, animated: true)
            }
        }
    }

    private func setSending(_ sending: Bool, failed: Bool = false) {
        isSending = sending
        let title = sending ? "Saving locally…" : (failed ? "Try again" : "Send report")
        submitButton.configuration = CrumbDesign.primaryButton(title: crumbLocalized(title))
        descriptionView.isEditable = !sending
        categoryControl.isUserInteractionEnabled = !sending
        screenshotCard?.isUserInteractionEnabled = !sending
        backdropControl.isEnabled = !sending
        updateSubmitButton()
    }

    func requestCancel() {
        guard presentedViewController == nil, !isSending else { return }
        guard hasMeaningfulInput else {
            cancelImmediately()
            return
        }

        let alert = UIAlertController(
            title: crumbLocalized("Discard this report?"),
            message: crumbLocalized("Your description and category changes will be lost."),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: crumbLocalized("Keep editing"), style: .cancel))
        alert.addAction(UIAlertAction(title: crumbLocalized("Discard report"), style: .destructive) { [weak self] _ in
            self?.cancelImmediately()
        })
        descriptionView.resignFirstResponder()
        present(alert, animated: true)
    }

    private func cancelImmediately(animated: Bool = true) {
        dismiss(animated: animated) { [weak self] in self?.notifyFinish() }
    }

    private func finish() {
        dismiss(animated: true) { [weak self] in self?.notifyFinish() }
    }

    private func notifyFinish() {
        guard !didNotifyFinish else { return }
        didNotifyFinish = true
        diagnosticsTask?.cancel()
        onFinish()
    }
}

@MainActor
private final class ScreenshotPreviewViewController: UIViewController {
    private let image: UIImage
    private let masked: Bool
    private let close = UIButton(type: .system)

    init(image: UIImage, masked: Bool) {
        self.image = image
        self.masked = masked
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = masked
            ? crumbLocalized("Masked screenshot preview")
            : crumbLocalized("Screenshot preview")
        imageView.accessibilityTraits = .image
        view.addSubview(imageView)

        updateCloseAppearance()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateCloseAppearance),
            name: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            object: nil
        )
        close.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        close.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(close)

        NSLayoutConstraint.activate([
            close.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: CrumbDesign.Spacing.row),
            close.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -CrumbDesign.Spacing.page),
            close.heightAnchor.constraint(greaterThanOrEqualToConstant: CrumbDesign.Size.tapTarget),
            close.widthAnchor.constraint(greaterThanOrEqualToConstant: 76),
            imageView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: CrumbDesign.Spacing.row),
            imageView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -CrumbDesign.Spacing.row),
            imageView.topAnchor.constraint(equalTo: close.bottomAnchor, constant: CrumbDesign.Spacing.compact),
            imageView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -CrumbDesign.Spacing.row)
        ])
    }

    @objc private func updateCloseAppearance() {
        view.backgroundColor = UIAccessibility.isReduceTransparencyEnabled
            ? .black
            : UIColor.black.withAlphaComponent(0.96)
        // Keep the popup on native controls so the system owns glass rendering.
        #if compiler(>=6.2)
        if #available(iOS 26.0, *),
           !UIAccessibility.isReduceTransparencyEnabled,
           Bundle.main.object(forInfoDictionaryKey: "UIDesignRequiresCompatibility") as? Bool != true {
            var configuration = UIButton.Configuration.glass()
            configuration.title = crumbLocalized("Close")
            configuration.baseForegroundColor = .white
            configuration.cornerStyle = .capsule
            configuration.contentInsets = NSDirectionalEdgeInsets(
                top: 10, leading: 16, bottom: 10, trailing: 16
            )
            close.configuration = configuration
            return
        }
        #endif
        close.configuration = nil
        close.setTitle(crumbLocalized("Close"), for: .normal)
        close.setTitleColor(.white, for: .normal)
        close.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        close.titleLabel?.adjustsFontForContentSizeCategory = true
    }
}

private enum DiagnosticsFormatting {
    static func byteCount(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .memory)
    }
}

@MainActor
private final class DraftSummaryViewController: UIViewController {
    private let onDone: () -> Void
    private let onRemoveScreenshot: () -> Void
    private let envelope: CrumbSerializedReportEnvelope
    private let screenshotArtifact: CrumbScreenshotArtifact?
    private var submissionControls: [UIControl] = []

    init(
        category: String,
        description: String,
        screenshotArtifact: CrumbScreenshotArtifact?,
        screenshotWasMasked: Bool,
        diagnostics: CrumbDiagnosticsSnapshot,
        envelope: CrumbSerializedReportEnvelope,
        onRemoveScreenshot: @escaping () -> Void,
        onDone: @escaping () -> Void
    ) {
        self.onDone = onDone
        self.onRemoveScreenshot = onRemoveScreenshot
        self.envelope = envelope
        self.screenshotArtifact = screenshotArtifact
        super.init(nibName: nil, bundle: nil)

        let screenshot = screenshotArtifact?.preview

        view.backgroundColor = CrumbDesign.Color.canvas

        let scrollView = UIScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)

        let content = UIStackView()
        content.axis = .vertical
        content.spacing = CrumbDesign.Spacing.section
        content.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(content)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            content.leadingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.leadingAnchor,
                constant: CrumbDesign.Spacing.page
            ),
            content.trailingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.trailingAnchor,
                constant: -CrumbDesign.Spacing.page
            ),
            content.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: CrumbDesign.Spacing.compact),
            content.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -CrumbDesign.Spacing.page),
            content.widthAnchor.constraint(
                equalTo: scrollView.frameLayoutGuide.widthAnchor,
                constant: -2 * CrumbDesign.Spacing.page
            )
        ])

        let header = UIStackView()
        header.axis = .horizontal
        header.alignment = .center
        header.heightAnchor.constraint(greaterThanOrEqualToConstant: CrumbDesign.Size.tapTarget).isActive = true
        // Like system navigation bars, the header stops growing before its buttons clip.
        header.maximumContentSizeCategory = .extraExtraExtraLarge

        let back = UIButton(type: .system)
        back.setTitle(crumbLocalized("Back"), for: .normal)
        back.setTitleColor(CrumbDesign.Color.accentDark, for: .normal)
        back.titleLabel?.font = .preferredFont(forTextStyle: .body)
        back.titleLabel?.adjustsFontForContentSizeCategory = true
        back.contentHorizontalAlignment = .leading
        back.addAction(UIAction { [weak self] _ in
            self?.navigationController?.popViewController(animated: true)
        }, for: .touchUpInside)
        submissionControls.append(back)
        back.widthAnchor.constraint(equalToConstant: 72).isActive = true
        back.heightAnchor.constraint(greaterThanOrEqualToConstant: CrumbDesign.Size.tapTarget).isActive = true
        back.titleLabel?.adjustsFontSizeToFitWidth = true
        back.titleLabel?.minimumScaleFactor = 0.75
        header.addArrangedSubview(back)

        let headerTitle = UILabel()
        headerTitle.text = crumbLocalized("Review")
        headerTitle.font = .preferredFont(forTextStyle: .headline).withWeight(.semibold)
        headerTitle.adjustsFontForContentSizeCategory = true
        headerTitle.textColor = CrumbDesign.Color.ink
        headerTitle.textAlignment = .center
        headerTitle.accessibilityIdentifier = "crumb.review-title"
        header.addArrangedSubview(headerTitle)

        let cancel = UIButton(type: .system)
        cancel.setTitle(crumbLocalized("Cancel"), for: .normal)
        cancel.setTitleColor(CrumbDesign.Color.secondaryText, for: .normal)
        cancel.titleLabel?.font = .preferredFont(forTextStyle: .body)
        cancel.titleLabel?.adjustsFontForContentSizeCategory = true
        cancel.contentHorizontalAlignment = .trailing
        cancel.addAction(UIAction { [weak self] _ in self?.onDone() }, for: .touchUpInside)
        submissionControls.append(cancel)
        cancel.widthAnchor.constraint(equalToConstant: 72).isActive = true
        cancel.heightAnchor.constraint(greaterThanOrEqualToConstant: CrumbDesign.Size.tapTarget).isActive = true
        cancel.titleLabel?.adjustsFontSizeToFitWidth = true
        cancel.titleLabel?.minimumScaleFactor = 0.75
        header.addArrangedSubview(cancel)
        content.addArrangedSubview(header)

        let reportCard = CrumbCardView()
        reportCard.axis = .vertical
        reportCard.spacing = 0
        // The Edit row is a full tap target, so its own height supplies the top inset.
        reportCard.layoutMargins = UIEdgeInsets(
            top: CrumbDesign.Spacing.tight,
            left: CrumbDesign.Spacing.inset,
            bottom: CrumbDesign.Spacing.inset,
            right: CrumbDesign.Spacing.inset
        )
        reportCard.isLayoutMarginsRelativeArrangement = true
        CrumbDesign.styleCard(reportCard, fill: CrumbDesign.Color.elevatedSurface)
        let reportHeader = UIStackView()
        reportHeader.axis = .horizontal
        reportHeader.alignment = .center
        reportHeader.addArrangedSubview(CrumbDesign.sectionLabel("Your report · \(category)"))
        let editButton = UIButton(type: .system)
        editButton.setTitle(crumbLocalized("Edit"), for: .normal)
        editButton.tintColor = CrumbDesign.Color.accentDark
        editButton.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
        editButton.titleLabel?.adjustsFontForContentSizeCategory = true
        editButton.contentHorizontalAlignment = .trailing
        editButton.setContentHuggingPriority(.required, for: .horizontal)
        editButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        editButton.addAction(UIAction { [weak self] _ in
            self?.navigationController?.popViewController(animated: true)
        }, for: .touchUpInside)
        submissionControls.append(editButton)
        editButton.heightAnchor.constraint(greaterThanOrEqualToConstant: CrumbDesign.Size.tapTarget).isActive = true
        reportHeader.addArrangedSubview(editButton)
        reportCard.addArrangedSubview(reportHeader)
        let reportDescription = CrumbDesign.label(description, style: .body)
        reportCard.addArrangedSubview(reportDescription)
        content.addArrangedSubview(reportCard)

        let evidenceCard = CrumbCardView()
        evidenceCard.axis = .vertical
        evidenceCard.spacing = 0
        CrumbDesign.styleCard(evidenceCard, fill: CrumbDesign.Color.elevatedSurface)
        evidenceCard.clipsToBounds = true

        if let screenshot {
            let screenshotCard = CrumbRowView()
            screenshotCard.stackAtLargestText(rowAlignment: .center)
            screenshotCard.spacing = CrumbDesign.Spacing.row
            screenshotCard.layoutMargins = UIEdgeInsets(
                top: CrumbDesign.Spacing.row,
                left: CrumbDesign.Spacing.inset,
                bottom: CrumbDesign.Spacing.row,
                right: CrumbDesign.Spacing.inset
            )
            screenshotCard.isLayoutMarginsRelativeArrangement = true

            let imageView = UIImageView(image: screenshot)
            imageView.contentMode = .scaleAspectFill
            imageView.backgroundColor = CrumbDesign.Color.darkSurface
            imageView.layer.cornerRadius = CrumbDesign.Radius.thumbnail
            imageView.layer.cornerCurve = .continuous
            imageView.clipsToBounds = true
            imageView.widthAnchor.constraint(equalToConstant: 34).isActive = true
            imageView.heightAnchor.constraint(equalToConstant: 46).isActive = true
            imageView.isAccessibilityElement = true
            imageView.accessibilityLabel = screenshotWasMasked
                ? crumbLocalized("Screenshot attached. Text fields masked.")
                : crumbLocalized("Screenshot attached. Text-field masking is off.")
            screenshotCard.addArrangedSubview(imageView)

            let screenshotCopy = UIStackView()
            screenshotCopy.axis = .vertical
            screenshotCopy.spacing = CrumbDesign.Spacing.tight
            screenshotCopy.addArrangedSubview(CrumbDesign.label(
                screenshotWasMasked ? crumbLocalized("Screenshot · masked") : crumbLocalized("Screenshot attached"),
                style: .subheadline,
                weight: .semibold
            ))
            screenshotCopy.addArrangedSubview(CrumbDesign.label(
                CrumbEvidenceCounts.maskingCaption(
                    maskingApplied: screenshotWasMasked,
                    maskedViewCount: screenshotArtifact?.maskedViewCount ?? 0
                ),
                style: .caption1,
                color: CrumbDesign.Color.mutedText
            ))
            screenshotCard.addArrangedSubview(screenshotCopy)

            let removeButton = UIButton(type: .system)
            removeButton.setTitle(crumbLocalized("Remove"), for: .normal)
            removeButton.setTitleColor(CrumbDesign.Color.accentDark, for: .normal)
            removeButton.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
            removeButton.titleLabel?.adjustsFontForContentSizeCategory = true
            removeButton.contentHorizontalAlignment = .trailing
            removeButton.setContentHuggingPriority(.required, for: .horizontal)
            removeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
            removeButton.addAction(UIAction { [weak self] _ in
                self?.onRemoveScreenshot()
                self?.navigationController?.popViewController(animated: true)
            }, for: .touchUpInside)
            submissionControls.append(removeButton)
            removeButton.heightAnchor.constraint(greaterThanOrEqualToConstant: CrumbDesign.Size.tapTarget).isActive = true
            screenshotCard.addArrangedSubview(removeButton)
            evidenceCard.addArrangedSubview(screenshotCard)

            let screenshotDivider = UIView()
            screenshotDivider.backgroundColor = CrumbDesign.Color.divider
            screenshotDivider.heightAnchor.constraint(equalToConstant: CrumbDesign.Border.hairline).isActive = true
            evidenceCard.addArrangedSubview(screenshotDivider)
        }

        let attachmentCard = UIStackView()
        attachmentCard.axis = .vertical
        attachmentCard.spacing = 0
        // The disclosure button at the bottom supplies the rest of the bottom inset.
        attachmentCard.layoutMargins = UIEdgeInsets(
            top: CrumbDesign.Spacing.inset,
            left: CrumbDesign.Spacing.inset,
            bottom: CrumbDesign.Spacing.tight,
            right: CrumbDesign.Spacing.inset
        )
        attachmentCard.isLayoutMarginsRelativeArrangement = true
        let appVersion = [
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        ].compactMap { $0 }.joined(separator: " (")
        let version = appVersion.isEmpty ? crumbLocalized("Unavailable") : appVersion + (appVersion.contains("(") ? ")" : "")
        // Built as data first so the header counts the rows that are actually
        // rendered instead of stating a fixed number above them.
        var rows: [(title: String, value: String)] = [
            (crumbLocalized("App release"), version),
            (
                crumbLocalized("Screen at the time"),
                diagnostics.screenContext?.name ?? diagnostics.location
            ),
            (
                crumbLocalized("Device & OS"),
                "\(UIDevice.current.model) · iOS \(UIDevice.current.systemVersion)"
            ),
            (crumbLocalized("Network"), Self.compactNetworkSummary(diagnostics.network)),
            (crumbLocalized("Memory & CPU"), Self.compactPerformanceSummary(diagnostics)),
            (
                crumbLocalized("Recent app logs"),
                "\(diagnostics.logs.entries.count) lines · sanitized"
            )
        ]
        let unavailableItemCount = CrumbEvidenceCounts.unavailableItemCount(
            diagnostics: diagnostics,
            hasScreenshot: screenshot != nil
        )
        if unavailableItemCount > 0 {
            rows.append(
                (
                    crumbLocalized("Not available"),
                    CrumbEvidenceCounts.itemsValue(unavailableItemCount)
                )
            )
        }

        let attachmentTitle = CrumbDesign.sectionLabel(
            CrumbEvidenceCounts.attachedItemsTitle(rowCount: rows.count)
        )
        attachmentCard.addArrangedSubview(attachmentTitle)
        attachmentCard.setCustomSpacing(CrumbDesign.Spacing.compact, after: attachmentTitle)
        for (index, row) in rows.enumerated() {
            Self.addAttachmentRow(
                to: attachmentCard,
                title: row.title,
                value: row.value,
                isLast: index == rows.count - 1
            )
        }
        evidenceCard.addArrangedSubview(attachmentCard)
        content.addArrangedSubview(evidenceCard)

        let text = UITextView()
        text.isEditable = false
        text.isScrollEnabled = false
        text.backgroundColor = CrumbDesign.Color.darkSurface
        text.textColor = CrumbDesign.Color.textOnDark
        text.layer.cornerRadius = CrumbDesign.Radius.card
        text.layer.cornerCurve = .continuous
        text.textContainerInset = UIEdgeInsets(
            top: CrumbDesign.Spacing.inset,
            left: CrumbDesign.Spacing.inset,
            bottom: CrumbDesign.Spacing.inset,
            right: CrumbDesign.Spacing.inset
        )
        text.font = CrumbDesign.monospacedFont()
        text.adjustsFontForContentSizeCategory = true
        text.accessibilityIdentifier = "crumb.draft-summary"
        text.text = Self.summary(
            category: category,
            description: description,
            hasScreenshot: screenshot != nil,
            diagnostics: diagnostics,
            envelope: envelope
        )
        text.isHidden = true
        content.addArrangedSubview(text)

        var disclosureConfiguration = UIButton.Configuration.plain()
        disclosureConfiguration.title = crumbLocalized("See everything that’s attached")
        disclosureConfiguration.baseForegroundColor = CrumbDesign.Color.accentDark
        disclosureConfiguration.contentInsets = .zero
        disclosureConfiguration.titleAlignment = .leading
        // With no insets, the default rounded background cuts into the letters.
        disclosureConfiguration.cornerStyle = .fixed
        disclosureConfiguration.background.cornerRadius = 0
        disclosureConfiguration.imagePlacement = .trailing
        disclosureConfiguration.imagePadding = CrumbDesign.Spacing.tight
        disclosureConfiguration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            textStyle: .caption1,
            scale: .small
        )
        disclosureConfiguration.image = UIImage(systemName: "chevron.down")
        let disclosureButton = UIButton(configuration: disclosureConfiguration)
        disclosureButton.contentHorizontalAlignment = .leading
        disclosureButton.accessibilityIdentifier = "crumb.show-technical-detail"
        disclosureButton.addAction(UIAction { [weak text, weak disclosureButton] _ in
            guard let text, let disclosureButton else { return }
            text.isHidden.toggle()
            disclosureButton.configuration?.title = text.isHidden
                ? crumbLocalized("See everything that’s attached")
                : crumbLocalized("Hide technical detail")
            disclosureButton.configuration?.image = UIImage(
                systemName: text.isHidden ? "chevron.down" : "chevron.up"
            )
        }, for: .touchUpInside)
        disclosureButton.heightAnchor.constraint(greaterThanOrEqualToConstant: CrumbDesign.Size.tapTarget).isActive = true
        attachmentCard.addArrangedSubview(disclosureButton)

        let submitButton = UIButton(type: .system)
        submitButton.configuration = CrumbDesign.primaryButton(title: crumbLocalized("Send report"))
        submitButton.heightAnchor.constraint(greaterThanOrEqualToConstant: CrumbDesign.Size.primaryAction).isActive = true
        // Keeps the title on one line; it is already about twice its usual size.
        submitButton.maximumContentSizeCategory = .accessibilityMedium
        submitButton.accessibilityIdentifier = "crumb.submit-report"
        submitButton.addAction(UIAction { [weak self, weak submitButton] _ in
            guard let self, let submitButton else { return }
            self.submitReport(using: submitButton)
        }, for: .touchUpInside)
        content.addArrangedSubview(submitButton)
        submissionControls.append(submitButton)

        let privacyNote = CrumbDesign.label(
            crumbLocalized("Crumb doesn’t record keystrokes or location. If a screenshot is attached, check it for private details."),
            style: .caption1,
            color: CrumbDesign.Color.mutedText
        )
        privacyNote.textAlignment = .center
        content.addArrangedSubview(privacyNote)

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: crumbLocalized("Cancel"),
            primaryAction: UIAction { [weak self] _ in self?.onDone() }
        )
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard let sheet = navigationController?.sheetPresentationController else { return }
        sheet.detents = [.large()]
        sheet.selectedDetentIdentifier = .large
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func submitReport(using button: UIButton) {
        submissionControls.forEach { $0.isEnabled = false }
        button.configuration = CrumbDesign.primaryButton(title: crumbLocalized("Saving locally…"))
        isModalInPresentation = true
        navigationController?.isModalInPresentation = true
        UIAccessibility.post(
            notification: .announcement,
            argument: crumbLocalized("Saving report locally")
        )

        let envelope = envelope
        let artifacts = screenshotArtifact.map {
            [CrumbQueueArtifact(manifest: $0.manifest, data: $0.encodedData)]
        } ?? []
        Task { [weak self, weak button] in
            do {
                _ = try await CrumbReportQueue.shared.enqueue(
                    envelope: envelope,
                    artifacts: artifacts
                )
                guard let self else { return }
                CrumbReporterLifecycle.shared.reportDidQueue()
                self.isModalInPresentation = false
                self.navigationController?.isModalInPresentation = false
                UIAccessibility.post(
                    notification: .announcement,
                    argument: crumbLocalized("Report saved")
                )
                self.onDone()
            } catch {
                guard let self, let button else { return }
                self.isModalInPresentation = false
                self.navigationController?.isModalInPresentation = false
                self.submissionControls.forEach { $0.isEnabled = true }
                button.configuration = CrumbDesign.primaryButton(title: crumbLocalized("Try again"))
                let message = error as? CrumbReportQueueError == .queueFull
                    ? crumbLocalized("The on-device queue is full. No existing report was deleted.")
                    : crumbLocalized("The report was not saved. Nothing was sent; please try again.")
                let alert = UIAlertController(
                    title: crumbLocalized("Couldn’t save report"),
                    message: message,
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: crumbLocalized("OK"), style: .default))
                self.present(alert, animated: true)
            }
        }
    }

    private static func addAttachmentRow(
        to stack: UIStackView,
        title: String,
        value: String,
        isLast: Bool = false
    ) {
        if isLast {
            let divider = UIView()
            divider.backgroundColor = CrumbDesign.Color.divider
            divider.heightAnchor.constraint(equalToConstant: CrumbDesign.Border.hairline).isActive = true
            if let previous = stack.arrangedSubviews.last {
                stack.setCustomSpacing(CrumbDesign.Spacing.tight, after: previous)
            }
            stack.addArrangedSubview(divider)
            stack.setCustomSpacing(CrumbDesign.Spacing.tight, after: divider)
        }
        let row = CrumbRowView()
        row.stackAtLargestText(rowAlignment: .firstBaseline)
        row.spacing = CrumbDesign.Spacing.row
        row.layoutMargins = UIEdgeInsets(
            top: CrumbDesign.Spacing.tight,
            left: 0,
            bottom: CrumbDesign.Spacing.tight,
            right: 0
        )
        row.isLayoutMarginsRelativeArrangement = true
        row.addArrangedSubview(CrumbDesign.label(
            title,
            style: .subheadline,
            color: CrumbDesign.Color.secondaryText
        ))
        let valueLabel = CrumbDesign.label(value, style: .caption1)
        valueLabel.font = CrumbDesign.monospacedFont()
        let stacks = UITraitCollection.current.preferredContentSizeCategory.isAccessibilityCategory
        valueLabel.textAlignment = stacks ? .natural : .right
        valueLabel.numberOfLines = stacks ? 0 : 1
        valueLabel.adjustsFontSizeToFitWidth = true
        valueLabel.minimumScaleFactor = 0.78
        valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(valueLabel)
        stack.addArrangedSubview(row)
    }

    private static func summary(
        category: String,
        description: String,
        hasScreenshot: Bool,
        diagnostics: CrumbDiagnosticsSnapshot,
        envelope: CrumbSerializedReportEnvelope
    ) -> String {
        var lines = [
            "Envelope: \(envelope.reportID)",
            "Serialized size: \(envelope.data.count) bytes",
            "Category: \(category)",
            "Description: \(description)",
            "Screenshot: \(hasScreenshot ? "captured for this report" : "not captured")",
            "",
            "ON-DEMAND DIAGNOSTICS",
            "Captured: \(ISO8601DateFormatter().string(from: diagnostics.capturedAt))",
            "Location: \(diagnostics.location)",
            "Process: \(diagnostics.processName) (\(diagnostics.processID))",
            "CPU: \(diagnostics.cpuUsagePercent.map { String(format: "%.1f%%", $0) } ?? "unavailable")",
            "Resident memory: \(diagnostics.residentMemoryBytes.map(DiagnosticsFormatting.byteCount) ?? "unavailable")",
            "Physical footprint: \(diagnostics.physicalFootprintBytes.map(DiagnosticsFormatting.byteCount) ?? "unavailable")",
            "Thermal state: \(diagnostics.thermalState)",
            "Threads: \(CrumbEvidenceCounts.threadCountDescription(diagnostics.threadCount))",
            "GPU: \(diagnostics.gpuStatus)",
            "Network: \(networkSummary(diagnostics.network))"
        ]

        if let health = diagnostics.network.healthCheck {
            let outcome = health.succeeded ? "available" : "unavailable"
            let status = health.statusCode.map(String.init) ?? "no status"
            lines.append("Crumb API: \(health.host) · \(outcome) · \(status) · \(health.latencyMilliseconds) ms\(health.failure.map { " · \($0)" } ?? "")")
        } else {
            lines.append("Crumb API: not configured")
        }

        let logSources = diagnostics.logs.sources.isEmpty
            ? "none"
            : diagnostics.logs.sources.joined(separator: ", ")
        lines.append(
            "Logs: \(diagnostics.logs.status.rawValue) · \(diagnostics.logs.entries.count) entries · \(logSources)"
        )
        if diagnostics.logs.truncated {
            lines.append("Logs truncated: \(diagnostics.logs.droppedEntryCount) entries omitted")
        }
        diagnostics.logs.failures.forEach { lines.append("Log source warning: \($0)") }
        lines.append(
            "Live stacks: \(diagnostics.stackTraces.status.rawValue) · "
                + "\(diagnostics.stackTraces.scope) · \(diagnostics.stackTraces.threads.count) threads"
        )
        if let reason = diagnostics.stackTraces.unavailableReason {
            lines.append("Live stack reason: \(reason)")
        }

        if !diagnostics.busiestThreads.isEmpty {
            lines.append("")
            lines.append("BUSIEST APP THREADS")
            for thread in diagnostics.busiestThreads {
                let cpu = thread.cpuUsagePercent.map { String(format: "%.1f%%", $0) } ?? "unavailable"
                lines.append("#\(thread.id) \(thread.name) · \(thread.state) · \(cpu)")
            }
        }

        if !diagnostics.logs.entries.isEmpty {
            lines.append("")
            lines.append("RECENT APP LOGS")
            for entry in diagnostics.logs.entries {
                let timestamp = ISO8601DateFormatter().string(from: entry.timestamp)
                lines.append(
                    "\(timestamp) [\(entry.level.rawValue.uppercased())] "
                        + "\(entry.source)/\(entry.category) · \(entry.message)"
                )
            }
        }

        if !diagnostics.stackTraces.threads.isEmpty {
            lines.append("")
            lines.append("LIVE THREAD STACKS")
            for thread in diagnostics.stackTraces.threads {
                lines.append("#\(thread.id) \(thread.name) · \(thread.state)")
                lines.append(contentsOf: thread.frames.map { "  \($0)" })
            }
        }
        lines.append("")
        lines.append("SERIALIZED REPORT ENVELOPE")
        lines.append(envelope.json)
        return lines.joined(separator: "\n")
    }

    private static func networkSummary(_ network: CrumbNetworkDiagnostic) -> String {
        let generation = network.cellularGeneration.map { " · \($0)" } ?? ""
        let flags = [network.isExpensive ? "expensive" : nil, network.isConstrained ? "constrained" : nil]
            .compactMap { $0 }
        let suffix = flags.isEmpty ? "" : " · \(flags.joined(separator: ", "))"
        return "\(network.status) · \(network.transport)\(generation)\(suffix)"
    }

    private static func compactNetworkSummary(_ network: CrumbNetworkDiagnostic) -> String {
        let transport = network.transport.lowercased() == "wifi" ? "Wi-Fi" : network.transport
        return "\(transport) · \(network.status)"
    }

    private static func compactPerformanceSummary(_ diagnostics: CrumbDiagnosticsSnapshot) -> String {
        let memory = diagnostics.residentMemoryBytes.map(DiagnosticsFormatting.byteCount)
            ?? crumbLocalized("Unavailable")
        let cpu = diagnostics.cpuUsagePercent.map { String(format: "%.0f%%", $0) }
            ?? crumbLocalized("Unavailable")
        return "\(memory) · \(cpu)"
    }
}
#endif
