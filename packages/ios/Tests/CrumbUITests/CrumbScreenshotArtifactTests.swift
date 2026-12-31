#if canImport(UIKit)
import CryptoKit
import CrumbCore
import Testing
import UIKit
@testable import CrumbUI

struct CrumbScreenshotArtifactTests {
    @MainActor
    @Test
    func customMaskIsAppliedBeforeTheBoundedPngIsHashed() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 480))
        let host = UIViewController()
        host.view.backgroundColor = .systemRed
        let sensitive = UIView(frame: CGRect(x: 40, y: 120, width: 160, height: 80))
        sensitive.backgroundColor = .systemGreen
        sensitive.crumbMaskInScreenshots = true
        host.view.addSubview(sensitive)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true }

        let artifact = try #require(CrumbScreenshotArtifactPipeline.capture(
            window: window,
            capture: CrumbCaptureOptions(
                maximumScreenshotDimension: 320,
                maximumScreenshotBytes: 262_144
            ),
            // Automatic text-input masking is off; an explicit host mark still fails closed.
            privacy: CrumbPrivacyOptions(maskAllTextInputs: false)
        ))

        let cgImage = try #require(artifact.preview.cgImage)
        #expect(max(cgImage.width, cgImage.height) <= 320)
        #expect(artifact.encodedData.count <= 262_144)
        #expect(artifact.manifest.byteSize == artifact.encodedData.count)
        #expect(artifact.manifest.mimeType == "image/png")
        #expect(artifact.manifest.redactionState == "masked")
        #expect(artifact.maskingState == .applied)

        let digest = SHA256.hash(data: artifact.encodedData)
            .map { String(format: "%02x", $0) }
            .joined()
        #expect(artifact.manifest.sha256 == digest)

        let sample = sampleColor(
            in: artifact.preview,
            at: CGPoint(x: 120.0 / 1.5, y: 160.0 / 1.5)
        )
        #expect(sample.red < 0.03)
        #expect(sample.green < 0.03)
        #expect(sample.blue < 0.03)
        #expect(sample.alpha > 0.99)
    }

    @MainActor
    @Test
    func screenshotsAreFullUnlessTheHostAsksForMasking() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 480))
        let host = UIViewController()
        host.view.backgroundColor = .red
        let marked = UIView(frame: CGRect(x: 40, y: 120, width: 160, height: 80))
        marked.backgroundColor = .green
        marked.crumbMaskInScreenshots = true
        host.view.addSubview(marked)
        let input = UITextField(frame: CGRect(x: 40, y: 280, width: 160, height: 80))
        host.view.addSubview(input)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true }

        let options = CrumbCaptureOptions(
            maximumScreenshotDimension: 480,
            maximumScreenshotBytes: 262_144
        )
        let markedPoint = CGPoint(x: 120, y: 160)
        let inputPoint = CGPoint(x: 120, y: 320)

        func capture(_ privacy: CrumbPrivacyOptions) throws -> CrumbScreenshotArtifact {
            try #require(CrumbScreenshotArtifactPipeline.capture(
                window: window,
                capture: options,
                privacy: privacy
            ))
        }
        func markedIsGreen(_ artifact: CrumbScreenshotArtifact) -> Bool {
            let sample = sampleColor(in: artifact.preview, at: scaled(markedPoint, in: artifact.preview))
            return sample.green > 0.8 && sample.red < 0.2
        }
        func isMasked(_ point: CGPoint, in artifact: CrumbScreenshotArtifact) -> Bool {
            isBlack(sampleColor(in: artifact.preview, at: scaled(point, in: artifact.preview)))
        }

        // The defaults attach the full screenshot and do not claim it was masked.
        marked.crumbMaskInScreenshots = false
        let full = try capture(CrumbPrivacyOptions())
        #expect(full.manifest.redactionState == "not_applicable")
        #expect(full.maskingState == .notApplicable)
        #expect(full.maskedViewCount == 0)
        #expect(markedIsGreen(full))
        #expect(!isMasked(inputPoint, in: full))

        // A region the host marked is masked with the defaults; text inputs stay visible.
        marked.crumbMaskInScreenshots = true
        let markedOnly = try capture(CrumbPrivacyOptions())
        #expect(markedOnly.manifest.redactionState == "masked")
        #expect(markedOnly.maskingState == .applied)
        #expect(markedOnly.maskedViewCount == 1)
        #expect(isMasked(markedPoint, in: markedOnly))
        #expect(!isMasked(inputPoint, in: markedOnly))

        // Text-input masking is opt-in.
        let everything = try capture(CrumbPrivacyOptions(maskAllTextInputs: true))
        #expect(everything.maskingState == .applied)
        #expect(everything.maskedViewCount == 2)
        #expect(isMasked(markedPoint, in: everything))
        #expect(isMasked(inputPoint, in: everything))

        // The master switch wins over text-input masking and over host marks.
        let unmasked = try capture(
            CrumbPrivacyOptions(maskAllTextInputs: true, maskScreenshotsBeforeUpload: false)
        )
        #expect(unmasked.manifest.redactionState == "not_applicable")
        #expect(unmasked.maskingState == .notApplicable)
        #expect(unmasked.maskedViewCount == 0)
        #expect(markedIsGreen(unmasked))
        #expect(!isMasked(inputPoint, in: unmasked))
    }

    @MainActor
    @Test
    func secureEntryFieldsAreMaskedUnlessScreenshotMaskingIsOff() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 480))
        let host = UIViewController()
        host.view.backgroundColor = .red
        let secure = UITextField(frame: CGRect(x: 40, y: 120, width: 160, height: 80))
        secure.isSecureTextEntry = true
        host.view.addSubview(secure)
        let plain = UITextField(frame: CGRect(x: 40, y: 280, width: 160, height: 80))
        host.view.addSubview(plain)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true }

        let options = CrumbCaptureOptions(
            maximumScreenshotDimension: 480,
            maximumScreenshotBytes: 262_144
        )
        let securePoint = CGPoint(x: 120, y: 160)
        let plainPoint = CGPoint(x: 120, y: 320)

        func capture(_ privacy: CrumbPrivacyOptions) throws -> CrumbScreenshotArtifact {
            try #require(CrumbScreenshotArtifactPipeline.capture(
                window: window,
                capture: options,
                privacy: privacy
            ))
        }
        func isMasked(_ point: CGPoint, in artifact: CrumbScreenshotArtifact) -> Bool {
            isBlack(sampleColor(in: artifact.preview, at: scaled(point, in: artifact.preview)))
        }

        // The defaults mask the secure-entry field and nothing else.
        let masked = try capture(CrumbPrivacyOptions())
        #expect(masked.manifest.redactionState == "masked")
        #expect(masked.maskingState == .applied)
        #expect(masked.maskedViewCount == 1)
        #expect(isMasked(securePoint, in: masked))
        #expect(!isMasked(plainPoint, in: masked))

        // Turning screenshot masking off is the only way to show it.
        let unmasked = try capture(CrumbPrivacyOptions(maskScreenshotsBeforeUpload: false))
        #expect(unmasked.manifest.redactionState == "not_applicable")
        #expect(unmasked.maskingState == .notApplicable)
        #expect(unmasked.maskedViewCount == 0)
        #expect(!isMasked(securePoint, in: unmasked))

        // A field the host switched to plain text is no longer in secure-entry mode.
        secure.isSecureTextEntry = false
        let shown = try capture(CrumbPrivacyOptions())
        #expect(shown.manifest.redactionState == "not_applicable")
        #expect(shown.maskedViewCount == 0)
        #expect(!isMasked(securePoint, in: shown))
    }

    /// React Native draws a border as a tiny image on a layer and stretches only
    /// its middle with `contentsCenter`.
    @MainActor
    @Test(arguments: [2.0, 3.0])
    func stretchableBorderLayersAreCapturedAsTheyAppear(imageScale: CGFloat) throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 480))
        let host = UIViewController()
        host.view.backgroundColor = .white
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let format = UIGraphicsImageRendererFormat()
        format.scale = imageScale
        format.opaque = false
        let border = UIGraphicsImageRenderer(size: CGSize(width: 3, height: 3), format: format).image { renderer in
            UIColor.black.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 3, height: 3))
            renderer.cgContext.clear(CGRect(x: 1, y: 1, width: 1, height: 1))
        }
        let borderImage = try #require(border.cgImage)
        let contentsCenter = CGRect(x: 1.0 / 3, y: 1.0 / 3, width: 1.0 / 3, height: 1.0 / 3)

        func borderedView(_ frame: CGRect) -> (view: UIView, layer: CALayer) {
            let view = UIView(frame: frame)
            let layer = CALayer()
            layer.frame = view.bounds
            layer.contents = borderImage
            layer.contentsScale = imageScale
            layer.contentsCenter = contentsCenter
            view.layer.addSublayer(layer)
            host.view.addSubview(view)
            return (view, layer)
        }
        let plain = borderedView(CGRect(x: 20, y: 100, width: 200, height: 60))
        let marked = borderedView(CGRect(x: 20, y: 200, width: 200, height: 60))
        marked.view.crumbMaskInScreenshots = true
        host.view.layoutIfNeeded()

        let artifact = try #require(CrumbScreenshotArtifactPipeline.capture(
            window: window,
            capture: CrumbCaptureOptions(maximumScreenshotDimension: 1_440, maximumScreenshotBytes: 1_048_576),
            privacy: CrumbPrivacyOptions()
        ))
        let pixels = try #require(EncodedPixels(artifact.encodedData))
        let pixelsPerPoint = CGFloat(pixels.width) / 240
        func color(_ x: CGFloat, _ y: CGFloat) -> ColorComponents {
            pixels.color(x: Int(x * pixelsPerPoint), y: Int(y * pixelsPerPoint))
        }

        // The border itself is drawn, one point wide, on every side.
        #expect(isBlack(color(20.5, 130)))
        #expect(isBlack(color(219.5, 130)))
        #expect(isBlack(color(120, 100.5)))
        #expect(isBlack(color(120, 159.5)))
        // Everything inside it keeps the background, right up to the border.
        for point in [(24.0, 130.0), (40, 130), (70, 130), (120, 130), (200, 130), (216, 130), (120, 104), (120, 156)] {
            let sample = color(point.0, point.1)
            let isBackground = sample.red > 0.97 && sample.green > 0.97 && sample.blue > 0.97
            #expect(isBackground, "banding at \(point)")
        }
        // A marked region is still covered completely.
        #expect(artifact.maskedViewCount == 1)
        for point in [(21.0, 230.0), (40, 230), (120, 230), (219, 230)] {
            #expect(isBlack(color(point.0, point.1)))
        }
        // The application's own layers are left exactly as they were.
        for layer in [plain.layer, marked.layer] {
            let keepsItsImage = CFEqual(layer.contents as CFTypeRef, borderImage)
            #expect(keepsItsImage)
            #expect(layer.contentsCenter == contentsCenter)
            #expect(layer.contentsScale == imageScale)
        }
    }

    /// iOS 17 leaves stray pixels when it scales a greyscale image, and picks
    /// greyscale by itself for black and grey borders.
    @MainActor
    @Test(arguments: [0.0, 0.8])
    func greyBordersLeaveNoStrayPixelsInside(white: CGFloat) throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 480))
        let host = UIViewController()
        host.view.backgroundColor = .white
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        // One border below the other: every line width with every corner radius.
        var frames: [(frame: CGRect, lineWidth: CGFloat)] = []
        for lineWidth in [1.0, 2, 3] as [CGFloat] {
            for radius in [0.0, 4, 8] as [CGFloat] {
                let inset = max(lineWidth, radius)
                let size = CGSize(width: inset * 2 + 1, height: inset * 2 + 1)
                let format = UIGraphicsImageRendererFormat()
                format.scale = window.screen.scale
                format.opaque = false
                let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    let outer = CGRect(origin: .zero, size: size)
                    let ring = UIBezierPath(roundedRect: outer, cornerRadius: radius)
                    ring.append(UIBezierPath(
                        roundedRect: outer.insetBy(dx: lineWidth, dy: lineWidth),
                        cornerRadius: max(0, radius - lineWidth)
                    ))
                    ring.usesEvenOddFillRule = true
                    UIColor(white: white, alpha: 1).setFill()
                    ring.fill()
                }
                let frame = CGRect(x: 20, y: 20 + frames.count * 50, width: 200, height: 40)
                let layer = CALayer()
                layer.frame = frame
                layer.contents = image.cgImage
                layer.contentsScale = format.scale
                layer.contentsCenter = CGRect(
                    x: inset / size.width, y: inset / size.height, width: 1 / size.width, height: 1 / size.height
                )
                host.view.layer.addSublayer(layer)
                frames.append((frame, lineWidth))
            }
        }

        let pixels = try capturePixels(of: window)
        for (frame, lineWidth) in frames {
            let edge = pixels.color(at: CGPoint(x: frame.minX + 0.5, y: frame.midY))
            #expect(abs(edge.red - white) < 0.02, "no border at \(frame)")
            // Half a point away from the line, all the way across and down.
            let inside = frame.insetBy(dx: lineWidth + 0.5, dy: lineWidth + 0.5)
            let across = stride(from: inside.minX, to: inside.maxX, by: 0.5).map { CGPoint(x: $0, y: frame.midY) }
            let down = stride(from: inside.minY, to: inside.maxY, by: 0.5).map { CGPoint(x: frame.midX, y: $0) }
            let stray = (across + down).filter { !isWhite(pixels.color(at: $0)) }
            #expect(stray.isEmpty, "stray pixels inside \(frame): \(stray.prefix(3))")
        }
    }

    /// `render(in:)` runs pending display and layout. Content the application
    /// assigns there has to reach the screenshot and stay on screen.
    @MainActor
    @Test
    func contentTheApplicationIsStillUpdatingIsNotOverwritten() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 480))
        let host = UIViewController()
        host.view.backgroundColor = .white
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let displayed = DisplayedBorderView(frame: CGRect(x: 20, y: 100, width: 200, height: 60))
        let laidOut = LaidOutBorderView(frame: CGRect(x: 20, y: 200, width: 200, height: 60))
        // Displaying asks for another layout, which only runs during the render.
        let late = LateBorderView(frame: CGRect(x: 20, y: 300, width: 200, height: 60))
        for view in [displayed, laidOut, late] as [UIView] {
            host.view.addSubview(view)
            view.layer.setNeedsDisplay()
        }
        host.view.layoutIfNeeded()
        displayed.layer.displayIfNeeded()
        late.layer.displayIfNeeded()

        displayed.color = .red
        displayed.layer.setNeedsDisplay()
        laidOut.color = .red
        laidOut.setNeedsLayout()
        late.color = .red
        late.layer.setNeedsDisplay()

        let pixels = try capturePixels(of: window)
        for y in [130.0, 230, 330] {
            let edge = pixels.color(at: CGPoint(x: 20.5, y: y))
            let isRed = edge.red > 0.9 && edge.green < 0.1
            #expect(isRed, "old border at \(y)")
        }
        for y in [130.0, 230] {
            #expect(isWhite(pixels.color(at: CGPoint(x: 24, y: y))), "banding at \(y)")
        }
        for (layer, latest) in [
            (displayed.layer, displayed.latest), (laidOut.layer, laidOut.latest), (late.layer, late.latest)
        ] {
            let showsLatest = CFEqual(layer.contents as CFTypeRef, latest)
            #expect(showsLatest)
            #expect(layer.contentsCenter == borderCenter)
        }
    }

    /// Nothing else in the window asks for layout or display here.
    @MainActor
    @Test
    func pendingLayoutRunsBeforeTheScreenshotIsTaken() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 480))
        let host = UIViewController()
        host.view.backgroundColor = .white
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let bordered = LaidOutBorderView(frame: CGRect(x: 20, y: 100, width: 200, height: 60))
        let container = LateSecureFieldView(frame: CGRect(x: 20, y: 200, width: 200, height: 60))
        host.view.addSubview(bordered)
        host.view.addSubview(container)
        window.layoutIfNeeded()

        bordered.color = .red
        bordered.setNeedsLayout()
        container.showsField = true
        container.setNeedsLayout()

        let artifact = try #require(CrumbScreenshotArtifactPipeline.capture(
            window: window,
            capture: CrumbCaptureOptions(maximumScreenshotDimension: 1_440, maximumScreenshotBytes: 1_048_576),
            privacy: CrumbPrivacyOptions()
        ))
        let pixels = try #require(EncodedPixels(artifact.encodedData))
        #expect(isWhite(pixels.color(at: CGPoint(x: 24, y: 130))))
        // The password field did not exist before the capture started.
        #expect(artifact.maskedViewCount == 1)
        #expect(artifact.maskingState == .applied)
        #expect(isBlack(pixels.color(at: CGPoint(x: 120, y: 230))))
    }

    /// Drawing code can add a view after the window was laid out.
    @MainActor
    @Test
    func sensitiveViewsAddedWhileDrawingAreMasked() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 480))
        let host = UIViewController()
        host.view.backgroundColor = .white
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let earlier = UIView(frame: CGRect(x: 20, y: 100, width: 200, height: 60))
        let drawn = DisplayedBorderView(frame: CGRect(x: 20, y: 200, width: 200, height: 60))
        host.view.addSubview(earlier)
        host.view.addSubview(drawn)
        window.layoutIfNeeded()
        drawn.onDisplay = {
            guard earlier.subviews.isEmpty else { return }
            let field = UITextField(frame: earlier.bounds)
            field.isSecureTextEntry = true
            field.backgroundColor = .green
            earlier.addSubview(field)
        }
        drawn.layer.setNeedsDisplay()

        let artifact = try #require(CrumbScreenshotArtifactPipeline.capture(
            window: window,
            capture: CrumbCaptureOptions(maximumScreenshotDimension: 1_440, maximumScreenshotBytes: 1_048_576),
            privacy: CrumbPrivacyOptions()
        ))
        #expect(earlier.subviews.count == 1)
        #expect(artifact.maskedViewCount == 1)
        #expect(artifact.maskingState == .applied)
        #expect(artifact.manifest.redactionState == "masked")
        let pixels = try #require(EncodedPixels(artifact.encodedData))
        #expect(isBlack(pixels.color(at: CGPoint(x: 120, y: 130))))
    }

    /// One view's drawing can ask an earlier view to draw again.
    @MainActor
    @Test
    func displayRequestedDuringTheCaptureStillHappens() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 480))
        let host = UIViewController()
        host.view.backgroundColor = .white
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let first = DisplayedBorderView(frame: CGRect(x: 20, y: 100, width: 200, height: 60))
        let second = DisplayedBorderView(frame: CGRect(x: 20, y: 200, width: 200, height: 60))
        for view in [first, second] {
            host.view.addSubview(view)
            view.layer.setNeedsDisplay()
            view.layer.displayIfNeeded()
        }
        let old = first.latest
        second.onDisplay = {
            first.color = .red
            first.layer.setNeedsDisplay()
        }
        second.layer.setNeedsDisplay()

        _ = try capturePixels(of: window)
        first.layer.displayIfNeeded()
        let drewAgain = first.latest !== old
        #expect(drewAgain)
        let showsLatest = CFEqual(first.layer.contents as CFTypeRef, first.latest)
        #expect(showsLatest)
        #expect(first.layer.contentsCenter == borderCenter)
    }

    /// A container in a scroll view can be far taller than the screen.
    @MainActor
    @Test
    func veryTallAndVerySmallBordersAreCapturedAsTheyAppear() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 480))
        let host = UIViewController()
        host.view.backgroundColor = .white
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        for frame in [
            CGRect(x: 20, y: 100, width: 200, height: 100_000),
            CGRect(x: 100, y: 150, width: 12, height: 12)
        ] {
            let layer = CALayer()
            layer.frame = frame
            setBorder(try #require(borderImage(.black)), on: layer)
            host.view.layer.addSublayer(layer)
        }

        let pixels = try capturePixels(of: window)
        for point in [CGPoint(x: 20.5, y: 300), CGPoint(x: 120, y: 100.5), CGPoint(x: 100.5, y: 156)] {
            #expect(isBlack(pixels.color(at: point)), "no border at \(point)")
        }
        for point in [
            CGPoint(x: 24, y: 300), CGPoint(x: 60, y: 300), CGPoint(x: 60, y: 104), CGPoint(x: 60, y: 140),
            CGPoint(x: 104, y: 156), CGPoint(x: 106, y: 156)
        ] {
            #expect(isWhite(pixels.color(at: point)), "banding at \(point)")
        }
    }

    /// Pixels outside `contentsRect` are not on screen, so they must never
    /// reach a screenshot.
    @MainActor
    @Test
    func imagePixelsOutsideTheContentsRectStayHidden() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 480))
        let host = UIViewController()
        host.view.backgroundColor = .white
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let atlas = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10), format: format).image { renderer in
            UIColor.red.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
            UIColor.white.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 5, height: 10))
        }
        let layer = CALayer()
        layer.frame = CGRect(x: 20, y: 100, width: 200, height: 60)
        layer.contents = atlas.cgImage
        layer.contentsScale = 1
        layer.contentsRect = CGRect(x: 0, y: 0, width: 0.4, height: 1)
        layer.contentsCenter = CGRect(x: 0.5, y: 0.5, width: 0.1, height: 0.1)
        host.view.layer.addSublayer(layer)

        let pixels = try capturePixels(of: window)
        for x in Array(stride(from: 22.0, to: 217, by: 12)) + [218.5, 219.5] {
            #expect(isWhite(pixels.color(at: CGPoint(x: x, y: 130))), "hidden pixels at \(x)")
        }
    }

    @MainActor
    private func capturePixels(of window: UIWindow) throws -> EncodedPixels {
        let artifact = try #require(CrumbScreenshotArtifactPipeline.capture(
            window: window,
            capture: CrumbCaptureOptions(maximumScreenshotDimension: 1_440, maximumScreenshotBytes: 1_048_576),
            privacy: CrumbPrivacyOptions()
        ))
        return try #require(EncodedPixels(artifact.encodedData))
    }

    private func isWhite(_ color: ColorComponents) -> Bool {
        color.red > 0.97 && color.green > 0.97 && color.blue > 0.97
    }

    /// Maps a point in the 240-point-wide test window onto the encoded preview.
    private func scaled(_ point: CGPoint, in image: UIImage) -> CGPoint {
        let scale = image.size.width / 240
        return CGPoint(x: point.x * scale, y: point.y * scale)
    }

    private func isBlack(_ color: ColorComponents) -> Bool {
        color.red < 0.03 && color.green < 0.03 && color.blue < 0.03
    }

    @MainActor
    private func sampleColor(in image: UIImage, at point: CGPoint) -> ColorComponents {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let sampled = UIGraphicsImageRenderer(
            size: CGSize(width: 1, height: 1),
            format: format
        ).image { _ in
            image.draw(at: CGPoint(x: -point.x, y: -point.y))
        }
        let data = sampled.cgImage!.dataProvider!.data!
        let pixel = CFDataGetBytePtr(data)!
        return ColorComponents(
            red: Double(pixel[0]) / 255,
            green: Double(pixel[1]) / 255,
            blue: Double(pixel[2]) / 255,
            alpha: Double(pixel[3]) / 255
        )
    }

    /// Reads single pixels of the encoded PNG, without resampling it.
    private struct EncodedPixels {
        let width: Int
        private let bytes: [UInt8]

        init?(_ data: Data) {
            guard let image = UIImage(data: data)?.cgImage,
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            var buffer = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
                guard let context = CGContext(
                    data: raw.baseAddress,
                    width: image.width,
                    height: image.height,
                    bitsPerComponent: 8,
                    bytesPerRow: image.width * 4,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                return true
            }
            guard drawn else { return nil }
            width = image.width
            bytes = buffer
        }

        /// Takes a point in the 240-point-wide test window.
        func color(at point: CGPoint) -> ColorComponents {
            let scale = CGFloat(width) / 240
            return color(x: Int(point.x * scale), y: Int(point.y * scale))
        }

        func color(x: Int, y: Int) -> ColorComponents {
            let offset = (y * width + x) * 4
            return ColorComponents(
                red: Double(bytes[offset]) / 255,
                green: Double(bytes[offset + 1]) / 255,
                blue: Double(bytes[offset + 2]) / 255,
                alpha: Double(bytes[offset + 3]) / 255
            )
        }
    }

    private struct ColorComponents {
        let red: Double
        let green: Double
        let blue: Double
        let alpha: Double
    }
}

private let borderCenter = CGRect(x: 1.0 / 3, y: 1.0 / 3, width: 1.0 / 3, height: 1.0 / 3)

@MainActor
private func borderImage(_ color: UIColor) -> CGImage? {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 3
    format.opaque = false
    return UIGraphicsImageRenderer(size: CGSize(width: 3, height: 3), format: format).image { renderer in
        color.setFill()
        renderer.fill(CGRect(x: 0, y: 0, width: 3, height: 3))
        renderer.cgContext.clear(CGRect(x: 1, y: 1, width: 1, height: 1))
    }.cgImage
}

@MainActor
private func setBorder(_ image: CGImage, on layer: CALayer) {
    layer.contents = image
    layer.contentsScale = 3
    layer.contentsCenter = borderCenter
}

/// Assigns its border when the layer displays, like React Native's older views.
private final class DisplayedBorderView: UIView {
    var color = UIColor.black
    var onDisplay: (() -> Void)?
    private(set) var latest: CGImage?

    override func display(_ layer: CALayer) {
        guard let image = borderImage(color) else { return }
        latest = image
        setBorder(image, on: layer)
        onDisplay?()
    }
}

/// Displays its old border first, and the new one in the layout that follows.
private final class LateBorderView: UIView {
    var color = UIColor.black
    private(set) var latest: CGImage?

    override func display(_ layer: CALayer) {
        guard let image = borderImage(.black) else { return }
        setBorder(image, on: layer)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let image = borderImage(color) else { return }
        latest = image
        setBorder(image, on: layer)
    }
}

/// Assigns its border while it lays itself out.
private final class LaidOutBorderView: UIView {
    var color = UIColor.black
    private(set) var latest: CGImage?

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let image = borderImage(color) else { return }
        latest = image
        setBorder(image, on: layer)
    }
}

/// Adds a password field while it lays itself out, like a list that reloads.
private final class LateSecureFieldView: UIView {
    var showsField = false

    override func layoutSubviews() {
        super.layoutSubviews()
        guard showsField, subviews.isEmpty else { return }
        let field = UITextField(frame: bounds)
        field.isSecureTextEntry = true
        field.backgroundColor = .green
        addSubview(field)
    }
}
#endif
