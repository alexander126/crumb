package dev.crumb.ui

import android.app.Activity
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.view.View
import android.widget.EditText
import android.widget.FrameLayout
import dev.crumb.core.CrumbCaptureOptions
import dev.crumb.core.CrumbPrivacyOptions
import dev.crumb.core.CrumbScreenshotMaskingState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [26, 35])
class CrumbScreenshotMaskingSwitchTest {
    @Test
    fun theDefaultsAttachTheFullScreenshot() {
        val capture = capture(CrumbPrivacyOptions(), markView = false)

        assertEquals(capture.renderedMarkedPixels, capture.visibleMarkedPixels)
        assertEquals(capture.renderedTextInputPixels, capture.visibleTextInputPixels)
        // Nothing was hidden, so the report must not claim the screenshot was masked.
        assertEquals("not_applicable", capture.artifact.manifest.redactionState)
        assertEquals(CrumbScreenshotMaskingState.NOT_APPLICABLE, capture.artifact.maskingState)
    }

    @Test
    fun theDefaultsStillMaskAViewTheHostMarked() {
        val capture = capture(CrumbPrivacyOptions())

        assertEquals(0, capture.visibleMarkedPixels)
        assertEquals(capture.renderedTextInputPixels, capture.visibleTextInputPixels)
        assertEquals("masked", capture.artifact.manifest.redactionState)
        assertEquals(CrumbScreenshotMaskingState.APPLIED, capture.artifact.maskingState)
    }

    @Test
    fun turningTextInputMaskingOnMasksEveryTextInput() {
        val capture = capture(CrumbPrivacyOptions(maskAllTextInputs = true), markView = false)

        assertEquals(capture.renderedMarkedPixels, capture.visibleMarkedPixels)
        assertEquals(0, capture.visibleTextInputPixels)
        assertEquals("masked", capture.artifact.manifest.redactionState)
        assertEquals(CrumbScreenshotMaskingState.APPLIED, capture.artifact.maskingState)
    }

    @Test
    fun turningScreenshotMaskingOffAttachesTheFullScreenshot() {
        // The master switch wins over text-input masking and over host marks.
        val capture = capture(
            CrumbPrivacyOptions(maskAllTextInputs = true, maskScreenshotsBeforeUpload = false),
        )

        assertEquals(capture.renderedMarkedPixels, capture.visibleMarkedPixels)
        assertEquals(capture.renderedTextInputPixels, capture.visibleTextInputPixels)
        assertEquals("not_applicable", capture.artifact.manifest.redactionState)
        assertEquals(CrumbScreenshotMaskingState.NOT_APPLICABLE, capture.artifact.maskingState)
    }

    private class Capture(
        val artifact: CrumbScreenshotArtifact,
        val renderedMarkedPixels: Int,
        val visibleMarkedPixels: Int,
        val renderedTextInputPixels: Int,
        val visibleTextInputPixels: Int,
    )

    private fun capture(privacy: CrumbPrivacyOptions, markView: Boolean = true): Capture {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().visible().get()
        val content = FrameLayout(activity).apply { setBackgroundColor(Color.RED) }
        val marked = View(activity).apply {
            setBackgroundColor(Color.GREEN)
            if (markView) maskInCrumbScreenshots()
        }
        content.addView(marked, FrameLayout.LayoutParams(160, 80).apply {
            leftMargin = 40
            topMargin = 120
        })
        val input = EditText(activity).apply { setBackgroundColor(Color.BLUE) }
        content.addView(input, FrameLayout.LayoutParams(160, 80).apply {
            leftMargin = 40
            topMargin = 320
        })
        activity.setContentView(content)
        val widthSpec = View.MeasureSpec.makeMeasureSpec(320, View.MeasureSpec.EXACTLY)
        val heightSpec = View.MeasureSpec.makeMeasureSpec(640, View.MeasureSpec.EXACTLY)
        val root = activity.window.decorView.rootView
        root.measure(widthSpec, heightSpec)
        root.layout(0, 0, 320, 640)
        content.measure(widthSpec, heightSpec)
        content.layout(0, 0, 320, 640)

        // This synthetic reference stays in memory and is never encoded or made into an artifact.
        val reference = Bitmap.createBitmap(root.width, root.height, Bitmap.Config.ARGB_8888)
        root.draw(Canvas(reference))
        val artifact = requireNotNull(CrumbScreenshotArtifactPipeline.capture(
            activity = activity,
            capture = CrumbCaptureOptions(maximumScreenshotDimension = 4_096),
            privacy = privacy,
        ))
        val encoded = requireNotNull(BitmapFactory.decodeByteArray(
            artifact.encodedBytes,
            0,
            artifact.encodedBytes.size,
        ))
        assertEquals(reference.width, encoded.width)
        assertEquals(reference.height, encoded.height)
        var renderedMarked = 0
        var visibleMarked = 0
        var renderedInput = 0
        var visibleInput = 0
        for (y in 0 until reference.height) {
            for (x in 0 until reference.width) {
                val before = reference.getPixel(x, y)
                val after = encoded.getPixel(x, y)
                if (before == Color.GREEN) {
                    renderedMarked += 1
                    if (after == Color.GREEN) visibleMarked += 1
                }
                if (before == Color.BLUE) {
                    renderedInput += 1
                    if (after == Color.BLUE) visibleInput += 1
                }
            }
        }
        assertTrue("fixture must render the marked view", renderedMarked > 1_000)
        assertTrue("fixture must render the text input", renderedInput > 1_000)
        return Capture(artifact, renderedMarked, visibleMarked, renderedInput, visibleInput)
    }
}
