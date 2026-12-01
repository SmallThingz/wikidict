package app.smallthingz.dict

import android.graphics.Paint
import android.graphics.text.PositionedGlyphs
import android.graphics.text.TextRunShaper
import android.text.Spanned

/** Original native measurement domain for a proved selected glyph interval. */
internal data class NativeFloatMeasuredSlice(val start: Int, val end: Int,
    val before: Float, val advance: Float)

/** A line-end cut can drop a pair advance even though every selected glyph
 * remains unchanged. Keep the full measured interval only after proving native
 * cuts, measured advances and complete glyph ownership against the original run.
 * This deliberately does not extend mixed-direction or replacement-run support. */
internal fun nativeFloatMeasuredSlice(source: Spanned, paragraph: NativeFloatRunParagraph,
    metric: NativeFloatRunMetric, start: Int, end: Int, rtl: Boolean,
    selected: PositionedGlyphs): NativeFloatMeasuredSlice? {
    val measured = paragraph.measured ?: return null
    val expected = measured.getWidth(start - paragraph.start, end - paragraph.start)
    if (nativeFloatRowSameAdvance(selected.advance, expected, 1)) return null
    if (rtl || paragraph.rtl || metric.image != null || metric.column != null || metric.atom != null) return null
    val first = maxOf(paragraph.start, metric.start)
    val last = minOf(paragraph.measuredEnd, metric.end)
    if (start < first || end > last || start >= end || start == first && end == last) return null
    val bidi = paragraph.bidi ?: return null
    if ((first until last).any { bidi.getLevelAt(it - paragraph.start).toInt() != 0 }) return null
    val paint = metric.paint
    val boundaries = listOf(first, start, end, last).distinct().sorted()
    if (boundaries.any { paint.getTextRunCursor(source, first, last, false, it,
            Paint.CURSOR_AT_OR_AFTER) != it }) return null
    fun prefix(offset: Int) = paint.getRunAdvance(source, first, last, first, last, false, offset)
    val advances = boundaries.associateWith(::prefix)
    if (advances.values.any { !it.isFinite() || it < 0f || it > TablePixelLimit } ||
        boundaries.zipWithNext().any { (a, b) -> advances.getValue(b) <= advances.getValue(a) }) return null
    if (boundaries.any { cut -> !nativeFloatRowSameAdvance(advances.getValue(cut),
            measured.getWidth(first - paragraph.start, cut - paragraph.start), 1) }) return null
    val before = advances.getValue(start)
    val advance = advances.getValue(end) - before
    if (!nativeFloatRowSameAdvance(advance, expected, 1)) return null
    fun native(a: Int, b: Int) = TextRunShaper.shapeTextRun(source, a, b - a,
        first, last - first, 0f, 0f, false, paint)
    fun glyphs(value: PositionedGlyphs, width: Float): NativeRubyGlyphRun? {
        val values = (0 until value.glyphCount()).map { i -> NativeRubyGlyph(value.getGlyphId(i),
            value.getFont(i), value.getGlyphX(i) - value.offsetX, value.getGlyphY(i) - value.offsetY) }
        if (values.any { !it.x.isFinite() || !it.y.isFinite() }) return null
        return NativeRubyGlyphRun(width, values)
    }
    val original = native(first, last)
    if (!nativeFloatRowSameAdvance(original.advance, advances.getValue(last), 1)) return null
    val whole = glyphs(original, original.advance) ?: return null
    val middle = glyphs(selected, advance) ?: return null
    // Compare complete native glyph/font/position multisets. No character-count
    // assumption, guessed glyph ownership or whole-run rectangular crop is used.
    if (start == first) {
        val after = glyphs(native(end, last), advances.getValue(last) - advances.getValue(end)) ?: return null
        if (!nativeRubyEquivalentSplit(whole, middle, after, false)) return null
    } else {
        val beforeGlyphs = glyphs(native(first, start), before) ?: return null
        if (end == last) {
            if (!nativeRubyEquivalentSplit(whole, beforeGlyphs, middle, false)) return null
        } else {
            val tail = glyphs(native(start, last), advances.getValue(last) - before) ?: return null
            val after = glyphs(native(end, last), advances.getValue(last) - advances.getValue(end)) ?: return null
            if (!nativeRubyEquivalentSplit(whole, beforeGlyphs, tail, false) ||
                !nativeRubyEquivalentSplit(tail, middle, after, false)) return null
        }
    }
    return NativeFloatMeasuredSlice(first, last, before, advance)
}
