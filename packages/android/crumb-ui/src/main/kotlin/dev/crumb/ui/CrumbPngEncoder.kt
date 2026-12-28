package dev.crumb.ui

import android.graphics.Bitmap
import android.graphics.ColorSpace
import java.io.ByteArrayOutputStream
import java.io.DataOutputStream
import java.util.zip.CRC32
import java.util.zip.Deflater
import kotlin.math.abs

/**
 * Lossless PNG encoder for opaque sRGB screenshots.
 *
 * `Bitmap.compress` favors size over speed and can take about a second on photo-like screens, while
 * the reporter waits to send. This writes the same pixels with two candidate filters and zlib's
 * fastest level. Rows are streamed, so the pixels are never copied as a whole.
 */
internal object CrumbPngEncoder {
    private const val rowsPerBatch = 16
    private const val chunkBytes = 65_536
    private const val filterSub: Byte = 1
    private const val filterUp: Byte = 2
    private val signature = byteArrayOf(-119, 80, 78, 71, 13, 10, 26, 10)

    /**
     * Returns null when the bitmap is not plain opaque sRGB ARGB_8888, when the result would exceed
     * [maximumBytes], or on any failure. The caller then uses `Bitmap.compress`.
     */
    fun encode(bitmap: Bitmap, maximumBytes: Int): ByteArray? = runCatching {
        if (bitmap.config != Bitmap.Config.ARGB_8888) return null
        if (bitmap.colorSpace != ColorSpace.get(ColorSpace.Named.SRGB)) return null
        val deflater = Deflater(Deflater.BEST_SPEED)
        try {
            encode(bitmap, maximumBytes, deflater)
        } finally {
            deflater.end()
        }
    }.getOrNull()

    private fun encode(bitmap: Bitmap, maximumBytes: Int, deflater: Deflater): ByteArray? {
        val width = bitmap.width
        val height = bitmap.height
        val output = ByteArrayOutputStream()
        val png = DataOutputStream(output)
        png.write(signature)
        png.writeChunk("IHDR", header(width, height))
        // Rendering intent 0 (perceptual), as Bitmap.compress records for an sRGB bitmap.
        png.writeChunk("sRGB", byteArrayOf(0))

        // The first row of `pixels` is the row above the batch, black before the first batch.
        val pixels = IntArray(width * (rowsPerBatch + 1))
        val rowBytes = 1 + width * 3
        val filtered = ByteArray(rowBytes * rowsPerBatch)
        val alternative = ByteArray(rowBytes)
        val compressed = ByteArray(chunkBytes)
        var y = 0
        while (y < height) {
            val rows = minOf(rowsPerBatch, height - y)
            bitmap.getPixels(pixels, width, width, 0, y, width, rows)
            for (row in 0 until rows) {
                if (!filterRow(pixels, width * (row + 1), width, filtered, rowBytes * row, alternative)) {
                    return null
                }
            }
            deflater.setInput(filtered, 0, rowBytes * rows)
            y += rows
            if (y == height) deflater.finish()
            while (!deflater.needsInput() || y == height && !deflater.finished()) {
                val count = deflater.deflate(compressed)
                if (count > 0) png.writeChunk("IDAT", compressed, count)
                if (output.size() > maximumBytes) return null
            }
            System.arraycopy(pixels, width * rows, pixels, 0, width)
        }
        png.writeChunk("IEND", ByteArray(0))
        return output.toByteArray().takeIf { it.size <= maximumBytes }
    }

    /**
     * Writes one filtered row at [target], using Sub or Up, whichever leaves the smaller residuals.
     * Returns false when a pixel is not opaque.
     */
    private fun filterRow(
        pixels: IntArray,
        start: Int,
        width: Int,
        filtered: ByteArray,
        target: Int,
        alternative: ByteArray,
    ): Boolean {
        var opaque = -1
        var left = 0
        var subCost = 0
        var upCost = 0
        var offset = 1
        for (index in start until start + width) {
            val pixel = pixels[index]
            val above = pixels[index - width]
            opaque = opaque and pixel
            for (shift in 16 downTo 0 step 8) {
                val value = pixel shr shift
                val sub = (value - (left shr shift)).toByte()
                val up = (value - (above shr shift)).toByte()
                filtered[target + offset] = sub
                alternative[offset] = up
                subCost += abs(sub.toInt())
                upCost += abs(up.toInt())
                offset += 1
            }
            left = pixel
        }
        if (upCost < subCost) {
            alternative[0] = filterUp
            System.arraycopy(alternative, 0, filtered, target, alternative.size)
        } else {
            filtered[target] = filterSub
        }
        return opaque ushr 24 == 0xff
    }

    private fun header(width: Int, height: Int): ByteArray = ByteArrayOutputStream(13).also {
        DataOutputStream(it).apply {
            writeInt(width)
            writeInt(height)
            // 8 bits per channel, RGB, deflate, adaptive filtering, not interlaced.
            write(byteArrayOf(8, 2, 0, 0, 0))
        }
    }.toByteArray()

    private fun DataOutputStream.writeChunk(type: String, data: ByteArray, length: Int = data.size) {
        val name = type.toByteArray(Charsets.US_ASCII)
        val checksum = CRC32().apply {
            update(name)
            update(data, 0, length)
        }
        writeInt(length)
        write(name)
        write(data, 0, length)
        writeInt(checksum.value.toInt())
    }
}
