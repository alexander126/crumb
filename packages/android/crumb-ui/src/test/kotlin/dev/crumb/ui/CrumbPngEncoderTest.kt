package dev.crumb.ui

import android.app.Activity
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.ColorSpace
import android.view.View
import dev.crumb.core.CrumbCaptureOptions
import dev.crumb.core.CrumbPrivacyOptions
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.InputStream
import java.util.Random
import java.util.zip.CRC32
import java.util.zip.Inflater
import kotlin.math.abs
import kotlin.math.sin

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [26, 35])
class CrumbPngEncoderTest {
    @Test
    fun everyDecoderReturnsTheSourcePixels() {
        // Heights around 16 cross the encoder's row batches; the large random image crosses its
        // 64 KiB data chunks.
        val sizes = listOf(1 to 1, 1 to 40, 40 to 1, 7 to 15, 7 to 16, 7 to 17, 31 to 32, 33 to 33, 301 to 211)
        for ((width, height) in sizes) {
            for ((name, pixel) in images) {
                val random = Random(width * 1_000L + height)
                val pixels = IntArray(width * height) { pixel(it % width, it / width, random) }
                val encoded = requireNotNull(CrumbPngEncoder.encode(bitmap(pixels, width, height), LIMIT))
                val message = "$name ${width}x$height"

                assertArrayEquals("strict $message", pixels, decodeStrictly(encoded, width, height))

                val platform = BitmapFactory.decodeByteArray(encoded, 0, encoded.size)
                val platformPixels = IntArray(pixels.size)
                platform.getPixels(platformPixels, 0, width, 0, 0, width, height)
                assertArrayEquals("platform $message", pixels, platformPixels)

                assertArrayEquals("ImageIO $message", pixels, decodeWithImageIo(encoded, width, height))
            }
        }
    }

    @Test
    fun recordsTheSameColorChunksAsThePlatformEncoder() {
        val source = bitmap(IntArray(64) { Color.rgb(it, 2 * it, 3 * it) }, 8, 8)
        val platform = ByteArrayOutputStream().also { source.compress(Bitmap.CompressFormat.PNG, 100, it) }
        val colorChunks = setOf("sRGB", "iCCP", "gAMA", "cHRM", "cICP")

        fun colors(png: ByteArray) = chunks(png).filter { it.first in colorChunks }
            .map { it.first to it.second.toList() }

        assertEquals(
            colors(platform.toByteArray()),
            colors(requireNotNull(CrumbPngEncoder.encode(source, LIMIT))),
        )
    }

    @Test
    fun declinesEveryBitmapItCannotRepresentExactly() {
        val opaque = IntArray(20 * 40) { Color.RED }
        for (index in listOf(0, 399, opaque.lastIndex)) {
            for (alpha in listOf(0, 254)) {
                val pixels = opaque.copyOf().also { it[index] = Color.argb(alpha, 255, 0, 0) }
                assertNull("alpha $alpha at $index", CrumbPngEncoder.encode(bitmap(pixels, 20, 40), LIMIT))
            }
        }
        for (config in listOf(Bitmap.Config.RGB_565, Bitmap.Config.RGBA_F16)) {
            val other = bitmap(opaque, 20, 40).copy(config, false)
            assertNull("$config", CrumbPngEncoder.encode(other, LIMIT))
        }
        val wide = Bitmap.createBitmap(
            20, 40, Bitmap.Config.ARGB_8888, true, ColorSpace.get(ColorSpace.Named.DISPLAY_P3),
        ).apply { eraseColor(Color.RED) }
        assertNull("wide gamut", CrumbPngEncoder.encode(wide, LIMIT))
        assertNull("recycled", CrumbPngEncoder.encode(bitmap(opaque, 20, 40).apply { recycle() }, LIMIT))
    }

    @Test
    fun declinesAResultOverTheByteLimit() {
        val random = Random(3)
        val source = bitmap(IntArray(200 * 200) { random.nextInt() or OPAQUE }, 200, 200)
        val size = requireNotNull(CrumbPngEncoder.encode(source, LIMIT)).size

        assertNotNull(CrumbPngEncoder.encode(source, size))
        assertNull(CrumbPngEncoder.encode(source, size - 1))
    }

    @Test
    fun capturesUseItForOpaqueScreensAndThePlatformEncoderOtherwise() {
        fun colorType(background: Int): Int {
            val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
            val root = activity.window.decorView.rootView
            root.setBackgroundColor(background)
            root.measure(
                View.MeasureSpec.makeMeasureSpec(120, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(240, View.MeasureSpec.EXACTLY),
            )
            root.layout(0, 0, 120, 240)
            val artifact = requireNotNull(
                CrumbScreenshotArtifactPipeline.capture(activity, CrumbCaptureOptions(), CrumbPrivacyOptions()),
            )
            val decoded = BitmapFactory.decodeByteArray(artifact.encodedBytes, 0, artifact.encodedBytes.size)
            assertEquals(120, decoded.width)
            assertEquals(240, decoded.height)
            assertEquals(artifact.preview.getPixel(60, 120), decoded.getPixel(60, 120))
            return chunks(artifact.encodedBytes).first().second[9].toInt()
        }

        assertEquals("opaque screens are RGB", 2, colorType(Color.WHITE))
        assertEquals("transparency is kept as RGBA", 6, colorType(Color.argb(128, 255, 0, 0)))
    }

    private fun bitmap(pixels: IntArray, width: Int, height: Int): Bitmap =
        Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888).apply {
            setPixels(pixels, 0, width, 0, 0, width, height)
        }

    /** Chunk names and data, with the signature, lengths, CRCs and trailing bytes checked. */
    private fun chunks(png: ByteArray): List<Pair<String, ByteArray>> {
        val input = DataInputStream(ByteArrayInputStream(png))
        assertEquals(-0x76afb1b8f2f5e5f6L, input.readLong())
        val chunks = mutableListOf<Pair<String, ByteArray>>()
        while (chunks.lastOrNull()?.first != "IEND") {
            val body = ByteArray(input.readInt() + 4).also(input::readFully)
            assertEquals(CRC32().apply { update(body) }.value.toInt(), input.readInt())
            chunks += String(body, 0, 4, Charsets.US_ASCII) to body.copyOfRange(4, body.size)
        }
        assertEquals("nothing follows IEND", 0, input.available())
        return chunks
    }

    /** The JDK's own PNG reader. Reflection, because the Android compile classpath leaves it out. */
    private fun decodeWithImageIo(png: ByteArray, width: Int, height: Int): IntArray {
        val int = Int::class.javaPrimitiveType
        val image = Class.forName("javax.imageio.ImageIO").getMethod("read", InputStream::class.java)
            .invoke(null, ByteArrayInputStream(png))
        return image.javaClass
            .getMethod("getRGB", int, int, int, int, IntArray::class.java, int, int)
            .invoke(image, 0, 0, width, height, null, 0, width) as IntArray
    }

    private fun decodeStrictly(png: ByteArray, width: Int, height: Int): IntArray {
        val chunks = chunks(png)
        assertEquals(listOf("IHDR", "sRGB", "IDAT", "IEND"), chunks.map { it.first }.distinct())
        val header = DataInputStream(ByteArrayInputStream(chunks.first().second))
        assertEquals(width, header.readInt())
        assertEquals(height, header.readInt())
        assertEquals(listOf<Byte>(8, 2, 0, 0, 0), List(5) { header.readByte() })
        assertEquals(0, header.available())

        val data = ByteArrayOutputStream()
        chunks.filter { it.first == "IDAT" }.forEach { data.write(it.second) }
        val stride = width * 3
        val rows = ByteArray((stride + 1) * height)
        val inflater = Inflater().apply { setInput(data.toByteArray()) }
        var inflated = 0
        while (inflated < rows.size) {
            val count = inflater.inflate(rows, inflated, rows.size - inflated)
            assertTrue("the zlib stream holds every row", count > 0)
            inflated += count
        }
        // Reading past the last row makes the inflater verify the zlib checksum.
        assertEquals(0, inflater.inflate(ByteArray(1)))
        assertTrue("the zlib stream is complete", inflater.finished())
        assertEquals("nothing follows the zlib stream", 0, inflater.remaining)
        inflater.end()

        val previous = IntArray(stride)
        val pixels = IntArray(width * height)
        for (y in 0 until height) {
            val start = y * (stride + 1)
            val filter = rows[start].toInt()
            assertTrue("filter $filter", filter == 1 || filter == 2)
            val current = IntArray(stride)
            for (x in 0 until stride) {
                val predicted = if (filter == 2) previous[x] else if (x >= 3) current[x - 3] else 0
                current[x] = (rows[start + 1 + x] + predicted) and 0xff
            }
            for (x in 0 until width) {
                pixels[y * width + x] = Color.rgb(current[x * 3], current[x * 3 + 1], current[x * 3 + 2])
            }
            current.copyInto(previous)
        }
        return pixels
    }

    private companion object {
        const val LIMIT = 5_242_880
        const val OPAQUE = 0xff shl 24

        val images = listOf<Pair<String, (Int, Int, Random) -> Int>>(
            "random" to { _, _, random -> random.nextInt() or OPAQUE },
            "photo" to { x, y, random ->
                fun channel(phase: Int) =
                    abs(128 + 90 * sin((x + phase) / 17.0 + y / 23.0) + random.nextInt(13) - 6).toInt()
                Color.rgb(channel(0), channel(20), channel(40))
            },
            "flat" to { _, _, _ -> Color.rgb(250, 128, 3) },
            "rows" to { _, y, _ -> if (y % 3 == 0) Color.BLACK else Color.WHITE },
        )
    }
}
