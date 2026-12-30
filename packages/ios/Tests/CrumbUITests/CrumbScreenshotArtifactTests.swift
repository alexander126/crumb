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
#endif
