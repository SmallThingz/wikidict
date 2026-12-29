package app.smallthingz.dict

import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class NativeFloatAnchorAndTextClearanceDeviceTest {
    @Test fun displacedSourceFloatKeepsNativeTextAndFollowingClearance() {
        val witness = floatWitness()
        val geometry = NativeFloatGeometry.build(witness.source, witness.paint, witness.width,
            witness.floats, includeFontPadding = false)
        assertEquals(witness.source.toString(), geometry.text.toString())
        assertEquals(1, geometry.shapedLineCount)
        assertEquals(0 to witness.source.length, geometry.nativeRangeOfLine(0))
        assertEquals(witness.width.toFloat(), geometry.nativeLineAvailableWidth(0), .01f)
        assertEquals(witness.floats.map { it.offset }, geometry.floats.map { it.occurrence.offset })
        assertEquals(geometry.textBottom, geometry.floats[0].outer.top, .01f)
        assertEquals(geometry.floats[0].outer.bottom, geometry.floats[1].outer.top, .01f)
        assertEquals(geometry.floats[0].outer.top + 2f, geometry.floats[0].content.top, .01f)
    }

    @Test fun sourceFloatWithRoomStaysOnItsNativeAnchorLine() {
        val witness = floatWitness()
        val width = witness.width + kotlin.math.ceil(witness.floats.first().width + 4f).toInt() + 2
        val geometry = NativeFloatGeometry.build(witness.source, witness.paint, width,
            witness.floats, includeFontPadding = false)
        assertEquals(1, geometry.shapedLineCount)
        assertEquals(0f, geometry.floats[0].outer.top, .01f)
        assertEquals(geometry.floats[0].outer.bottom, geometry.floats[1].outer.top, .01f)
        assertEquals(width - witness.floats.first().width - 4f, geometry.nativeLineAvailableWidth(0), .01f)
        assertEquals(witness.source.toString(), geometry.text.toString())
    }

    @Test fun blockedGraphemeClearsWithoutMovingEarlierFittingText() {
        val paint = textPaint()
        val lane = kotlin.math.ceil(paint.measureText("i ") + 1f).toInt()
        assertTrue(paint.measureText("m") > lane)
        val source = android.text.SpannableString("i m")
        val right = exclusion(TableFloatSide.Right, (12 + lane).toFloat(), 120f, 100f)
        val geometry = NativeFloatGeometry.build(source, paint, 120, emptyList(),
            carriedExclusions = listOf(right), insets = NativeTextInsets(extraLeft = 12f), includeFontPadding = false)
        assertEquals(source.toString(), geometry.text.toString())
        assertEquals(2, geometry.shapedLineCount)
        assertEquals(0 to 2, geometry.nativeRangeOfLine(0))
        assertEquals(0f, geometry.nativeRubyLineTop(0), .01f)
        assertEquals(100f, geometry.nativeRubyLineTop(1), .01f)
        assertEquals(2 to 3, geometry.nativeRangeOfLine(1))
    }

    @Test fun opposingFloatsClearOnlyToFirstSufficientLane() {
        val paint = textPaint()
        assertTrue(paint.measureText("m") > 8f)
        val left = exclusion(TableFloatSide.Left, 0f, 50f, 30f)
        val right = exclusion(TableFloatSide.Right, 58f, 120f, 100f)
        val geometry = NativeFloatGeometry.build(android.text.SpannableString("m"), paint, 120, emptyList(),
            carriedExclusions = listOf(left, right), includeFontPadding = false)
        assertEquals(30f, geometry.firstLineBand().top, .01f)
        assertEquals(58f, geometry.nativeLineAvailableWidth(0), .01f)
        assertEquals("m", geometry.text.toString())
    }

    @Test fun sameOverwideGraphemeWithoutFloatKeepsOriginalLine() {
        val paint = textPaint()
        val geometry = NativeFloatGeometry.build(android.text.SpannableString("m"), paint, 8, emptyList(),
            includeFontPadding = false)
        assertEquals(0f, geometry.firstLineBand().top, .01f)
        assertEquals(8f, geometry.nativeLineAvailableWidth(0), .01f)
        assertEquals("m", geometry.text.toString())
    }

    @Test fun graphemeWiderThanFullLaneStillRefusesInsideFloatLane() {
        val paint = textPaint()
        assertTrue(paint.measureText("m") > 8f)
        val right = exclusion(TableFloatSide.Right, 4f, 8f, 100f)
        val failure = assertThrows(UnsupportedFloatLayout::class.java) {
            NativeFloatGeometry.build(android.text.SpannableString("m"), paint, 8, emptyList(),
                carriedExclusions = listOf(right), includeFontPadding = false)
        }
        assertEquals("Native text exceeds the remaining float lane", failure.message)
    }

    private fun textPaint() = android.text.TextPaint(android.graphics.Paint.ANTI_ALIAS_FLAG).apply {
        textSize = 20f
    }

    private fun exclusion(side: TableFloatSide, left: Float, right: Float, bottom: Float) =
        NativeFloatExclusion(side, NativeFloatBounds(left, 0f, right, bottom))

    private data class FloatWitness(val source: android.text.SpannableString, val paint: android.text.TextPaint,
        val width: Int, val floats: List<NativeFloatOccurrence>)

    private fun floatWitness(): FloatWitness {
        val source = android.text.SpannableString("aaaa bbbb \uFFFC \uFFFC")
        val paint = android.text.TextPaint(android.graphics.Paint.ANTI_ALIAS_FLAG).apply {
            textSize = 20f
            typeface = android.graphics.Typeface.MONOSPACE
        }
        val cell = paint.measureText("a")
        val width = kotlin.math.ceil(12 * cell).toInt()
        val narrowed = kotlin.math.ceil(6.5f * cell).toInt()
        val offsets = source.indices.filter { source[it] == '\uFFFC' }
        val floats = offsets.mapIndexed { id, offset ->
            NativeFloatOccurrence(id, offset, (width - narrowed - 4).toFloat(), 30f,
                TableFloatSide.Right, NativeFloatClear.Right, FloatMargins(2f, 0f, 3f, 4f)) { _, _ -> }
        }
        return FloatWitness(source, paint, width, floats)
    }
}
