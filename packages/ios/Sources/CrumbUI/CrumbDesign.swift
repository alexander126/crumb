#if canImport(UIKit)
import UIKit

@MainActor
enum CrumbDesign {
    enum Color {
        static let ink = UIColor(crumbLight: 0x16181D, dark: 0xF4F5F7)
        static let accent = UIColor(crumbLight: 0x0FB489, dark: 0x2DD4A7)
        static let accentDark = UIColor(crumbLight: 0x077056, dark: 0x72E2C1)
        static let actionFill = UIColor(crumbLight: 0x0FB489, dark: 0x2DD4A7)
        /// Text on `actionFill`. White on jade is too faint to read.
        static let onAction = UIColor(crumb: 0x062A21)
        static let canvas = UIColor(crumbLight: 0xFBFBFD, dark: 0x121419)
        static let elevatedSurface = UIColor(crumbLight: 0xFFFFFF, dark: 0x191C22)
        static let surface = UIColor(crumbLight: 0xF7F8FB, dark: 0x191C22)
        static let mutedSurface = UIColor(crumbLight: 0xEEF0F5, dark: 0x22262E)
        static let readySurface = UIColor(crumbLight: 0xE4F6F0, dark: 0x18392F)
        static let divider = UIColor(crumbLight: 0xE4E6EC, dark: 0x323842)
        static let secondaryText = UIColor(crumbLight: 0x4C535F, dark: 0xB9C0CB)
        static let mutedText = UIColor(crumbLight: 0x6E7684, dark: 0xA3ACB9)
        static let tertiaryText = UIColor(crumbLight: 0x9AA1AE, dark: 0x8993A2)
        static let disabled = UIColor(crumbLight: 0xC6CBD5, dark: 0x59616D)
        static let danger = UIColor(crumbLight: 0xD2543C, dark: 0xFF8D78)
        static let paleDanger = UIColor(crumbLight: 0xFBEBE7, dark: 0x3A201B)
        static let warning = UIColor(crumbLight: 0x9A6500, dark: 0xF4C15D)
        static let paleWarning = UIColor(crumbLight: 0xFBF3E2, dark: 0x352B17)
        static let darkSurface = UIColor(crumbLight: 0x22252C, dark: 0x090B0F)
        static let textOnDark = UIColor(crumbLight: 0xD5D8E0, dark: 0xE4E7ED)
        static let markTile = UIColor(crumb: 0x16181D)
    }

    // Layout tokens. docs/design-system.md explains when to use each one, and
    // CrumbDesign.kt holds the same values for Android.
    enum Spacing {
        /// Edge of the screen to content.
        static let page: CGFloat = 20
        /// Between separate blocks.
        static let section: CGFloat = 16
        /// Edge of a card or field to its content.
        static let inset: CGFloat = 16
        /// Between items that belong together.
        static let row: CGFloat = 12
        static let compact: CGFloat = 8
        /// Between a title and its caption.
        static let tight: CGFloat = 4
    }

    enum Radius {
        static let thumbnail: CGFloat = 8
        static let control: CGFloat = 12
        static let card: CGFloat = 14
        static let button: CGFloat = 14
        static let prompt: CGFloat = 20
        static let sheet: CGFloat = 28
    }

    enum Border {
        static let hairline: CGFloat = 1
        static let focus: CGFloat = 2
    }

    enum Size {
        /// Smallest area a person can reliably hit.
        static let tapTarget: CGFloat = 44
        static let primaryAction: CGFloat = 52
    }

    /// Names a card. Sentence case and secondary text keep it readable.
    static func sectionLabel(_ value: String) -> UILabel {
        label(value, style: .caption1, weight: .semibold, color: Color.secondaryText)
    }

    /// Technical values line up in monospace and still follow the text-size setting.
    static func monospacedFont() -> UIFont {
        UIFontMetrics(forTextStyle: .caption1).scaledFont(
            for: .monospacedSystemFont(ofSize: 12, weight: .regular)
        )
    }

    static func label(
        _ value: String? = nil,
        style: UIFont.TextStyle = .body,
        weight: UIFont.Weight = .regular,
        color: UIColor = Color.ink
    ) -> UILabel {
        let label = UILabel()
        label.text = value
        label.font = .preferredFont(forTextStyle: style).withWeight(weight)
        label.textColor = color
        label.numberOfLines = 0
        label.adjustsFontForContentSizeCategory = true
        return label
    }

    static func styleCard(
        _ view: CrumbCardView,
        fill: UIColor = Color.surface
    ) {
        view.backgroundColor = fill
        view.layer.cornerRadius = Radius.card
        view.layer.cornerCurve = .continuous
        view.setBorder(Color.divider, width: Border.hairline)
    }

    static func primaryButton(title: String) -> UIButton.Configuration {
        var configuration = UIButton.Configuration.filled()
        configuration.title = title
        configuration.baseBackgroundColor = Color.actionFill
        configuration.baseForegroundColor = Color.onAction
        configuration.cornerStyle = .fixed
        configuration.background.cornerRadius = Radius.button
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .preferredFont(forTextStyle: .headline).withWeight(.semibold)
            return outgoing
        }
        return configuration
    }

    static func navigationAppearance() -> UINavigationBarAppearance {
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = Color.canvas
        appearance.shadowColor = .clear
        appearance.titleTextAttributes = [
            .foregroundColor: Color.ink,
            .font: UIFont.preferredFont(forTextStyle: .headline).withWeight(.semibold)
        ]
        return appearance
    }
}

/// A row that becomes a column at the accessibility text sizes, where words
/// no longer fit side by side.
@MainActor
class CrumbRowView: UIStackView {
    private var rowAlignment: UIStackView.Alignment?

    func stackAtLargestText(rowAlignment: UIStackView.Alignment) {
        self.rowAlignment = rowAlignment
        updateAxis()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateAxis()
    }

    private func updateAxis() {
        guard let rowAlignment else { return }
        let stacks = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        axis = stacks ? .vertical : .horizontal
        alignment = stacks ? .leading : rowAlignment
    }
}

/// A bordered stack that keeps its border in step with light and dark mode.
/// Layer colors are fixed when set, so they need refreshing by hand.
@MainActor
final class CrumbCardView: CrumbRowView {
    private var borderColor = CrumbDesign.Color.divider

    func setBorder(_ color: UIColor, width: CGFloat) {
        borderColor = color
        layer.borderWidth = width
        updateBorderColor()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateBorderColor()
    }

    private func updateBorderColor() {
        layer.borderColor = borderColor.resolvedColor(with: traitCollection).cgColor
    }
}

private extension UIColor {
    convenience init(crumb hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xff) / 255,
            green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255,
            alpha: 1
        )
    }

    convenience init(crumbLight light: UInt32, dark: UInt32) {
        self.init { traits in
            UIColor(crumb: traits.userInterfaceStyle == .dark ? dark : light)
        }
    }
}

extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let traits = [UIFontDescriptor.TraitKey.weight: weight]
        let descriptor = fontDescriptor.addingAttributes([.traits: traits])
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}
#endif
