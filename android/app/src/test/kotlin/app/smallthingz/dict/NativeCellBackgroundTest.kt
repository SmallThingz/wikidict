package app.smallthingz.dict

import org.junit.Assert.*
import org.junit.Test

class NativeCellBackgroundTest {
    private fun alternates(dark: Int?, print: Int?) = CellBackgroundAlternates(
        (dark?.toLong() ?: 0L) or ((print?.toLong() ?: 0L) shl 24) or
            ((if (dark != null) 1L else 0L) shl 48) or
            ((if (print != null) 1L else 0L) shl 49))

    @Test fun readerModeKeepsBlackPresencePrintAndOriginalContrastOwnersDistinct() {
        val spans = listOf(Span("text", "Original"))
        val legacy = Cell(spans, false, 1, 1, background = "#ffffff")
        val painted = legacy.copy(style = CellStyle(backgroundAlternates = alternates(0, 0xdd00aa)))
        assertEquals("#ffffff", nativeCellBackground(painted, false))
        assertEquals("#000000", nativeCellBackground(painted, true))
        assertEquals("#ffffff", nativeCellBackground(painted, false))
        assertEquals("#ffffff", nativeCellBackground(legacy, true))
        val printOnly = legacy.copy(style = CellStyle(backgroundAlternates = alternates(null, 0)))
        assertEquals("#ffffff", nativeCellBackground(printOnly, false))
        assertEquals("#ffffff", nativeCellBackground(printOnly, true))
        assertNull(nativeCellBackground(legacy.copy(background = null), true))
        assertEquals(0xdd00aa, painted.style!!.backgroundAlternates!!.print)
        assertSame(spans, painted.spans)
        assertEquals("#ffffff", painted.background)

        val green = 0xff00c040.toInt()
        val black = 0xff000000.toInt()
        val white = 0xffffffff.toInt()
        val inherited = NativeSemanticBorderInk(green, legacy, NativeSemanticBorderInkOrigin.ReaderRoot)
        for ((mode, expected) in listOf(false to black, true to white, false to black)) {
            val background = nativeCellBackground(painted, mode)
            assertEquals(expected, nativeCellPlainForeground(null, null, null, null, background, false))
            assertEquals(expected, nativeCellLinkForeground(null, null, null, null, background, false))
            val ink = nativeBorderNormalOwnerInk(inherited, painted,
                NativeSemanticBorderInkOrigin.Cell, null, background)
            assertEquals(expected, ink!!.argb)
            assertSame(painted, ink.declaringOwner)
            val marked = checkNotNull(nativeCellForegroundContext(CellForeground.Inherit, green, background, null))
            assertEquals(green, marked.plain)
            assertEquals(expected, marked.link)
            assertEquals(background, marked.background)
            assertEquals(black, marked.atBackground("#ffffff", null).plain)
            assertEquals(green, marked.withAuthored(green).atBackground("#ffffff", null).plain)
        }
    }

    @Test fun alternatesPreserveGridDimensionsOpacityAndNestedSourceIdentity() {
        val span = Span("text", "Original geometry")
        val cell = Cell(listOf(span), false, 1, 1, background = "#123456")
        val source = Table(emptyList(), listOf(listOf(cell)))
        val paintedCell = cell.copy(style = CellStyle(backgroundAlternates = alternates(0xabcdef, 0)))
        val painted = source.copy(rows = listOf(listOf(paintedCell)))
        fun geometry(table: Table, viewport: Int): List<Any?>? {
            val v = tableRenderMetrics(table, 136, 10, 40, 1f,
                containerFontPixels = 20f, decorationViewportWidth = viewport, decorationViewportHeight = viewport)
            return v?.let { listOf(it.width, it.columnWidth, it.cellPadding, it.minRowHeight,
                it.cellSpacing, it.borderWidth, it.extraColumns, it.columnWidths?.toList(),
                it.outerBorder, it.style) }
        }
        assertFalse(tableHasOwnStyle(painted))
        assertFalse(tableHasComputedCellStyle(painted))
        assertEquals(tableUsesContentWidths(source), tableUsesContentWidths(painted))
        for (viewport in listOf(0, 1, 80, 400)) assertEquals(geometry(source, viewport), geometry(painted, viewport))
        assertEquals(tableGrid(source).rows, tableGrid(painted).rows)
        assertEquals(tableGrid(source).columns, tableGrid(painted).columns)
        assertSame(span, paintedCell.spans.single())
        assertFalse(nativeHasCellBackgroundAlternates(source))
        assertTrue(nativeHasCellBackgroundAlternates(painted))
        val nested = Table(emptyList(), listOf(listOf(Cell(emptyList(), false, 1, 1, nestedTable = painted))))
        assertTrue(nativeHasCellBackgroundAlternates(nested))
        assertSame(painted, nested.rows.single().single().nestedTable)
        val translucent = cell.copy(style = CellStyle(opacity = .25f))
        val mixed = translucent.copy(style = translucent.style!!.copy(backgroundAlternates = alternates(0, null)))
        assertTrue(translucent.hasNativeCellOpacity())
        assertTrue(mixed.hasNativeCellOpacity())
        assertEquals(.25f, mixed.style!!.opacity!!, 0f)
        for (viewport in listOf(1, 80, 400)) assertEquals(
            geometry(source.copy(rows = listOf(listOf(translucent))), viewport),
            geometry(source.copy(rows = listOf(listOf(mixed))), viewport))
    }
}
