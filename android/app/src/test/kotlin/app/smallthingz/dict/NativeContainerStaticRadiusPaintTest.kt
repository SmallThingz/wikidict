package app.smallthingz.dict

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.RectF
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** Synthetic ordinary-owner paint controls; no AY fixture, device or glyph claim. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31], manifest = Config.NONE)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class NativeContainerStaticRadiusPaintTest {
    @Test fun ordinaryDecorationUsesPreparedBorderBoxWithoutClippingFollowingContent() {
        fun px(value: Float) = StyleLength(StyleLengthUnit.Px, value)
        val pad = px(3f)
        val source = ContainerStyle(padding = StyleEdges(pad, pad, pad, pad),
            background = ContainerColor.Rgb("#ffffff"),
            border = ContainerBorder.Solid(px(1f), ContainerColor.Rgb("#000000")),
            cornerRadiusPx = 12f)
        fun spec(style: ContainerStyle) = nativeContainerSpec(9, style.atViewport(200f),
            emptyList(), 2f, 32f, false, false, false)
        val owner = spec(source)
        assertNull(owner.unavailableReason)
        val decoration = checkNotNull(owner.decoration)
        assertEquals(NativeCornerRadii(24.0, 24.0, 24.0, 24.0), decoration.nativeCorners)
        val plain = spec(source.copy(cornerRadiusPx = null))
        // This callback is also installed for an ordinary non-flex container.
        for (maximum in listOf(false, true))
            assertEquals(plain.intrinsicWidth(40, maximum), owner.intrinsicWidth(40, maximum))
        val bitmap = Bitmap.createBitmap(112, 88, Bitmap.Config.ARGB_8888)
        try {
            val canvas = Canvas(bitmap)
            val clip = Rect().also { assertTrue(canvas.getClipBounds(it)) }
            val box = RectF(8f, 8f, 88f, 56f)
            assertThrows(IllegalStateException::class.java) { decoration.paint(canvas, box) }
            decoration.prepareCorners(box)
            decoration.paint(canvas, box)
            assertEquals(0, Color.alpha(bitmap.getPixel(8, 8)))
            assertEquals(Color.BLACK, bitmap.getPixel(48, 8))
            assertEquals(Color.WHITE, bitmap.getPixel(48, 32))
            assertEquals(clip, Rect().also { assertTrue(canvas.getClipBounds(it)) })
            // A later child may paint both outside the owner and through its cut-off corner.
            val childPaint = Paint().apply { color = Color.RED }
            canvas.drawRect(1f, 1f, 4f, 4f, childPaint)
            canvas.drawRect(8f, 8f, 11f, 11f, childPaint)
            assertEquals(Color.RED, bitmap.getPixel(2, 2))
            assertEquals(Color.RED, bitmap.getPixel(9, 9))
            val resized = RectF(16f, 16f, 56f, 48f)
            assertThrows(IllegalStateException::class.java) { decoration.paint(canvas, resized) }
            decoration.prepareCorners(resized)
            bitmap.eraseColor(Color.TRANSPARENT)
            decoration.paint(canvas, resized)
            assertEquals(0, Color.alpha(bitmap.getPixel(16, 16)))
            assertEquals(Color.WHITE, bitmap.getPixel(36, 32))
            assertEquals(Color.BLACK, bitmap.getPixel(36, 16))
            assertThrows(IllegalStateException::class.java) { decoration.paint(canvas, box) }
            assertThrows(UnsupportedFloatLayout::class.java) {
                decoration.prepareCorners(RectF(Float.NaN, 0f, 10f, 10f))
            }
            // A failed preparation cannot leave the old box eligible for stale rounded paint.
            assertThrows(IllegalStateException::class.java) { decoration.paint(canvas, resized) }
            assertEquals(clip, Rect().also { assertTrue(canvas.getClipBounds(it)) })
            assertEquals(12f, source.cornerRadiusPx!!, 0f)
        } finally {
            bitmap.recycle()
        }
    }
}
