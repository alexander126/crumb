import CrumbCore
#if canImport(UIKit)
import CryptoKit
import ObjectiveC
import UIKit

private enum CrumbScreenshotMaskAssociation {
    nonisolated(unsafe) static var key: UInt8 = 0
}

public extension UIView {
    /// Marks this view's visible bounds as an opaque region in Crumb screenshots.
    var crumbMaskInScreenshots: Bool {
        get {
            (objc_getAssociatedObject(self, &CrumbScreenshotMaskAssociation.key) as? Bool) == true
        }
        set {
            objc_setAssociatedObject(
                self,
                &CrumbScreenshotMaskAssociation.key,
                newValue,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
    }
}

package struct CrumbScreenshotArtifact {
    package let preview: UIImage
    package let encodedData: Data
    package let manifest: CrumbArtifactManifest
    package let maskingState: CrumbScreenshotMaskingState
    /// Views actually filled over in this capture. The reporter tells the user
    /// what was hidden, so the number has to come from the capture itself.
    package let maskedViewCount: Int
}

@MainActor
package enum CrumbScreenshotArtifactPipeline {
    package static func capture(
        window: UIWindow,
        capture: CrumbCaptureOptions,
        privacy: CrumbPrivacyOptions
    ) -> CrumbScreenshotArtifact? {
        guard window.bounds.width > 0, window.bounds.height > 0 else { return nil }

        // Rendering runs pending layout, which can add views. It has to come
        // first, so that a sensitive view added there is masked as well.
        window.layoutIfNeeded()

        // `maskScreenshotsBeforeUpload` is the master switch. A host that turns
        // it off asked for the full screenshot, so secure-entry fields,
        // automatic text-input regions and host-marked regions all stay visible.
        func viewsToMask() -> [UIView] {
            privacy.maskScreenshotsBeforeUpload
                ? sensitiveViews(in: window, includeTextInputs: privacy.maskAllTextInputs)
                : []
        }
        var maskViews = viewsToMask()
        let format = UIGraphicsImageRendererFormat()
        format.scale = window.screen.scale
        format.opaque = true
        var maskedViewCount = 0
        let rendered = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { renderer in
            renderWithCrispBorders(window.layer, in: renderer.cgContext)
            // The application's drawing code runs during the render and can
            // add views too. The first list stays, because a view that is no
            // longer sensitive may have been drawn while it was.
            for view in viewsToMask() where !maskViews.contains(where: { $0 === view }) {
                maskViews.append(view)
            }
            renderer.cgContext.setFillColor(UIColor.black.cgColor)
            for view in maskViews where isVisible(view) {
                let frame = view.convert(view.bounds, to: window)
                    .insetBy(dx: -3, dy: -3)
                    .intersection(window.bounds)
                guard !frame.isNull, !frame.isEmpty else { continue }
                renderer.cgContext.fill(frame)
                maskedViewCount += 1
            }
        }

        // The recorded state is a claim about this image. It says "masked"
        // only when something was to be hidden here: every text input, a
        // secure-entry field, or a region the host marked on this screen. A
        // full screenshot taken with the defaults is recorded as not masked.
        let maskingConfigured = privacy.maskScreenshotsBeforeUpload
            && (privacy.maskAllTextInputs || !maskViews.isEmpty)

        guard let encoded = encode(
            rendered,
            maximumDimension: capture.maximumScreenshotDimension,
            maximumBytes: capture.maximumScreenshotBytes
        ) else { return nil }

        let digest = SHA256.hash(data: encoded.data).map { String(format: "%02x", $0) }.joined()
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let maskingState: CrumbScreenshotMaskingState = maskingConfigured ? .applied : .notApplicable
        return CrumbScreenshotArtifact(
            preview: encoded.image,
            encodedData: encoded.data,
            manifest: CrumbArtifactManifest(
                id: "art_\(token)",
                kind: "screenshot",
                mimeType: "image/png",
                byteSize: encoded.data.count,
                sha256: digest,
                redactionState: maskingConfigured ? "masked" : "not_applicable",
                uploadID: "upl_\(token)"
            ),
            maskingState: maskingState,
            maskedViewCount: maskedViewCount
        )
    }

    private struct StretchableBorder {
        let layer: CALayer
        let image: CGImage
        let center: CGRect
    }

    /// Renders the layer tree without smearing stretchable borders.
    ///
    /// React Native, among others, draws a border as a tiny image whose middle
    /// point is stretched with `contentsCenter`. On screen the middle stays
    /// clean, but `CALayer.render(in:)` interpolates it with the border pixels
    /// next to it and leaves grey bands inside the box. For this synchronous
    /// render those layers get the same image with a few copies of the middle
    /// between it and the border, so there is nothing else to blend in. The
    /// original contents are back before the transaction ends, so nothing
    /// changes on screen.
    private static func renderWithCrispBorders(_ root: CALayer, in context: CGContext) {
        // Collecting runs the pending displays that `render(in:)` would run.
        // Assigning `contents` cancels a pending display, and the application
        // would keep showing its old content, so a layer that was invalidated
        // again in the meantime is left alone.
        var borders: [StretchableBorder] = []
        collectStretchableBorders(in: root, root: root, into: &borders)
        borders.removeAll { $0.layer.needsDisplay() }
        let originals = borders.map { (contents: $0.layer.contents, center: $0.layer.contentsCenter) }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer {
            for (border, original) in zip(borders, originals) {
                // Rendering can run application code. Whatever it assigned is
                // newer than the original, so only our own values are undone,
                // and a display it asked for still has to happen.
                let needsDisplay = border.layer.needsDisplay()
                if let contents = border.layer.contents as AnyObject?, contents === border.image {
                    border.layer.contents = original.contents
                }
                if border.layer.contentsCenter == border.center {
                    border.layer.contentsCenter = original.center
                }
                if needsDisplay { border.layer.setNeedsDisplay() }
            }
            CATransaction.commit()
        }
        for border in borders {
            border.layer.contents = border.image
            border.layer.contentsCenter = border.center
        }
        root.render(in: context)
    }

    private static func collectStretchableBorders(
        in layer: CALayer,
        root: CALayer,
        into borders: inout [StretchableBorder]
    ) {
        guard !layer.isHidden, layer.opacity > 0 else { return }
        // A pending display can turn any layer into a stretchable one. The
        // position is worked out last, because it walks up the whole tree.
        if layer.needsDisplay() || isStretchable(layer),
           layer.convert(layer.bounds, to: root).intersects(root.bounds) {
            layer.displayIfNeeded()
            if let border = paddedBorder(of: layer) {
                borders.append(border)
            }
        }
        for child in layer.sublayers ?? [] {
            collectStretchableBorders(in: child, root: root, into: &borders)
        }
    }

    private static let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    private static func isStretchable(_ layer: CALayer) -> Bool {
        // With a `contentsRect` only part of the image belongs to this layer.
        layer.contentsCenter != unitRect
            && layer.contentsRect == unitRect
            && layer.contentsGravity == .resize
    }

    /// Returns a layer's stretchable image with its middle repeated on both
    /// sides, or nil when the layer does not hold one. Only a middle of at most
    /// one point qualifies: a larger one can hold a texture or gradient that
    /// needs the system's smoothing. The size of the result does not depend on
    /// the size of the layer.
    private static func paddedBorder(of layer: CALayer) -> StretchableBorder? {
        let scale = layer.contentsScale
        guard isStretchable(layer),
              scale > 0,
              let contents = layer.contents as CFTypeRef?,
              CFGetTypeID(contents) == CGImage.typeID else { return nil }
        let image = contents as! CGImage

        typealias Span = (source: Range<CGFloat>, target: Range<CGFloat>)
        // Spans of one axis, in pixels: the fixed start, copies of the first
        // middle pixel, the middle, copies of its last pixel, the fixed end.
        func spans(
            _ imageLength: Int,
            _ middleStart: CGFloat,
            _ middleLength: CGFloat,
            _ layerLength: CGFloat
        ) -> (all: [Span], middle: Range<CGFloat>)? {
            let total = CGFloat(imageLength)
            let start = (middleStart * total).rounded()
            let end = ((middleStart + middleLength) * total).rounded()
            guard start >= 0, end > start, end <= total, end - start <= scale.rounded(.up) else { return nil }
            // The copies belong to the fixed parts, which have to fit the layer.
            let room = (layerLength * scale - start - (total - end) - 1) / 2
            let padding = min(4, room.rounded(.down))
            guard padding >= 1 else { return nil }
            let middle = (start + padding)..<(end + padding)
            let paddedEnd = middle.upperBound + padding
            return ([
                (0..<start, 0..<start),
                (start..<(start + 1), start..<middle.lowerBound),
                (start..<end, middle),
                ((end - 1)..<end, middle.upperBound..<paddedEnd),
                (end..<total, paddedEnd..<(paddedEnd + total - end))
            ], middle)
        }
        let center = layer.contentsCenter
        guard let columns = spans(image.width, center.minX, center.width, layer.bounds.width),
              let rows = spans(image.height, center.minY, center.height, layer.bounds.height),
              let width = columns.all.last?.target.upperBound,
              let height = rows.all.last?.target.upperBound else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        // The automatic range picks a greyscale bitmap for a black or grey
        // border, and iOS 17 leaves stray pixels when it scales into one. They
        // would be stretched across the view. Wide colors keep their range.
        let isWide = image.bitsPerComponent > 8 || image.colorSpace?.isWideGamutRGB == true
        format.preferredRange = isWide ? .extended : .standard
        let padded = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height),
            format: format
        ).image { renderer in
            renderer.cgContext.interpolationQuality = .none
            for row in rows.all where !row.source.isEmpty {
                for column in columns.all where !column.source.isEmpty {
                    // Cropping first keeps every pixel outside the span out of the result.
                    guard let piece = image.cropping(to: rect(column.source, row.source)) else { continue }
                    UIImage(cgImage: piece).draw(in: rect(column.target, row.target))
                }
            }
        }.cgImage
        guard let padded else { return nil }
        return StretchableBorder(
            layer: layer,
            image: padded,
            center: CGRect(
                x: columns.middle.lowerBound / width,
                y: rows.middle.lowerBound / height,
                width: (columns.middle.upperBound - columns.middle.lowerBound) / width,
                height: (rows.middle.upperBound - rows.middle.lowerBound) / height
            )
        )
    }

    private static func rect(_ x: Range<CGFloat>, _ y: Range<CGFloat>) -> CGRect {
        CGRect(
            x: x.lowerBound,
            y: y.lowerBound,
            width: x.upperBound - x.lowerBound,
            height: y.upperBound - y.lowerBound
        )
    }

    private static func sensitiveViews(
        in view: UIView,
        includeTextInputs: Bool
    ) -> [UIView] {
        var matches: [UIView] = []
        if view.crumbMaskInScreenshots
            || isSecureEntry(view)
            || (includeTextInputs && (view is UITextField || view is UITextView)) {
            matches.append(view)
        }
        for child in view.subviews {
            matches.append(contentsOf: sensitiveViews(in: child, includeTextInputs: includeTextInputs))
        }
        return matches
    }

    /// A field in secure-entry mode holds a password or a similar secret, so
    /// it is masked without the host asking. The system already draws dots for
    /// it, but those still show the length and, briefly, the last character
    /// typed. A field the host switched to plain text ("show password") is no
    /// longer in secure-entry mode and is not matched here.
    private static func isSecureEntry(_ view: UIView) -> Bool {
        (view as? UITextInputTraits)?.isSecureTextEntry == true
    }

    private static func isVisible(_ view: UIView) -> Bool {
        !view.isHidden && view.alpha > 0 && view.window != nil && view.bounds.width > 0 && view.bounds.height > 0
    }

    private static func encode(
        _ image: UIImage,
        maximumDimension: Int,
        maximumBytes: Int
    ) -> (image: UIImage, data: Data)? {
        var current = resized(image, maximumDimension: maximumDimension)
        for _ in 0..<10 {
            guard let data = current.pngData() else { return nil }
            if data.count <= maximumBytes {
                return (current, data)
            }

            let pixelSize = pixels(of: current)
            guard pixelSize.width > 160, pixelSize.height > 160 else { return nil }
            let ratio = sqrt(Double(maximumBytes) / Double(data.count)) * 0.9
            let nextMaximum = max(160, Int(max(pixelSize.width, pixelSize.height) * min(0.9, ratio)))
            guard nextMaximum < Int(max(pixelSize.width, pixelSize.height)) else { return nil }
            current = resized(current, maximumDimension: nextMaximum)
        }
        return nil
    }

    private static func resized(_ image: UIImage, maximumDimension: Int) -> UIImage {
        let pixelSize = pixels(of: image)
        let longest = max(pixelSize.width, pixelSize.height)
        guard longest > CGFloat(maximumDimension) else { return image }

        let scale = CGFloat(maximumDimension) / longest
        let target = CGSize(
            width: max(1, floor(pixelSize.width * scale)),
            height: max(1, floor(pixelSize.height * scale))
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    private static func pixels(of image: UIImage) -> CGSize {
        if let cgImage = image.cgImage {
            return CGSize(width: cgImage.width, height: cgImage.height)
        }
        return CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
    }
}

#if canImport(SwiftUI)
import SwiftUI

public extension SwiftUI.View {
    /// Marks this SwiftUI view's rendered bounds as an opaque region in Crumb screenshots.
    func crumbMaskInScreenshots(_ masked: Bool = true) -> some SwiftUI.View {
        overlay(CrumbScreenshotMaskRegion(masked: masked).allowsHitTesting(false))
    }
}

private struct CrumbScreenshotMaskRegion: UIViewRepresentable {
    let masked: Bool

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        view.isUserInteractionEnabled = false
        view.crumbMaskInScreenshots = masked
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        uiView.crumbMaskInScreenshots = masked
    }
}
#endif
#endif
