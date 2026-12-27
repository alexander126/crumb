package dev.crumb.ui

import android.app.Activity
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.text.InputType
import android.text.method.HideReturnsTransformationMethod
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
class CrumbScreenshotPasswordFieldTest {
    private val textPassword = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD

    @Test
    fun theDefaultsMaskAPasswordFieldAndLeaveOtherInputsVisible() {
        val capture = capture(CrumbPrivacyOptions()) { inputType = textPassword }

        assertEquals(0, capture.visiblePasswordPixels)
        assertEquals(capture.renderedPlainInputPixels, capture.visiblePlainInputPixels)
        assertEquals("masked", capture.artifact.manifest.redactionState)
        assertEquals(CrumbScreenshotMaskingState.APPLIED, capture.artifact.maskingState)
    }

    @Test
    fun aPasswordFieldStaysMaskedWhileItsTextIsShown() {
        // A "show password" toggle that only swaps the transformation leaves the text readable.
        val capture = capture(CrumbPrivacyOptions()) {
            inputType = textPassword
            transformationMethod = HideReturnsTransformationMethod.getInstance()
        }

        assertEquals(0, capture.visiblePasswordPixels)
        assertEquals("masked", capture.artifact.manifest.redactionState)
    }

    @Test
    fun webAndNumericPasswordFieldsAreMasked() {
        val variations = listOf(
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD,
            InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_PASSWORD,
        )
        for (variation in variations) {
            val capture = capture(CrumbPrivacyOptions()) { inputType = variation }

            assertEquals("input type $variation", 0, capture.visiblePasswordPixels)
            assertEquals("masked", capture.artifact.manifest.redactionState)
        }
    }

    @Test
    fun aFieldDeclaredAsVisibleTextIsNotTreatedAsAPassword() {
        val capture = capture(CrumbPrivacyOptions()) {
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD
        }

        assertEquals(capture.renderedPasswordPixels, capture.visiblePasswordPixels)
        assertEquals("not_applicable", capture.artifact.manifest.redactionState)
        assertEquals(CrumbScreenshotMaskingState.NOT_APPLICABLE, capture.artifact.maskingState)
    }

    @Test
    fun turningScreenshotMaskingOffLeavesAPasswordFieldVisible() {
        val capture = capture(CrumbPrivacyOptions(maskScreenshotsBeforeUpload = false)) {
            inputType = textPassword
        }

        assertEquals(capture.renderedPasswordPixels, capture.visiblePasswordPixels)
        assertEquals("not_applicable", capture.artifact.manifest.redactionState)
        assertEquals(CrumbScreenshotMaskingState.NOT_APPLICABLE, capture.artifact.maskingState)
    }

    private class Capture(
        val artifact: CrumbScreenshotArtifact,
        val renderedPasswordPixels: Int,
        val visiblePasswordPixels: Int,
        val renderedPlainInputPixels: Int,
        val visiblePlainInputPixels: Int,
    )

    private fun capture(privacy: CrumbPrivacyOptions, configure: EditText.() -> Unit): Capture {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().visible().get()
        val content = FrameLayout(activity).apply { setBackgroundColor(Color.RED) }
        // The field under test is left empty: the fixture tells regions apart by background color.
        val password = EditText(activity).apply {
            setBackgroundColor(Color.GREEN)
            configure()
        }
        content.addView(password, FrameLayout.LayoutParams(160, 80).apply {
            leftMargin = 40
            topMargin = 120
        })
        val plain = EditText(activity).apply { setBackgroundColor(Color.BLUE) }
        content.addView(plain, FrameLayout.LayoutParams(160, 80).apply {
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
        var renderedPassword = 0
        var visiblePassword = 0
        var renderedPlain = 0
        var visiblePlain = 0
        for (y in 0 until reference.height) {
            for (x in 0 until reference.width) {
                val before = reference.getPixel(x, y)
                val after = encoded.getPixel(x, y)
                if (before == Color.GREEN) {
                    renderedPassword += 1
                    if (after == Color.GREEN) visiblePassword += 1
                }
                if (before == Color.BLUE) {
                    renderedPlain += 1
                    if (after == Color.BLUE) visiblePlain += 1
                }
            }
        }
        assertTrue("fixture must render the field under test", renderedPassword > 1_000)
        assertTrue("fixture must render the plain text input", renderedPlain > 1_000)
        return Capture(artifact, renderedPassword, visiblePassword, renderedPlain, visiblePlain)
    }
}
