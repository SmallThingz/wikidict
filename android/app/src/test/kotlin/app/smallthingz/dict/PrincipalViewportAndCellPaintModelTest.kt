package app.smallthingz.dict

import org.junit.Assert.*
import org.junit.Test

/** Constructed model controls, not a genuine Sun or painted TI payload. */
class PrincipalViewportAndCellPaintModelTest {
    private fun policy(): TablePrincipalViewport {
        val zero = ContainerMargin.Length(StyleLength(StyleLengthUnit.Px, 0f))
        val margins = ContainerMargins(zero, ContainerMargin.Auto, zero, ContainerMargin.Auto)
        return TablePrincipalViewport(639, TableContainingDirection.Rtl, "test",
            TablePrincipalBox(TablePrincipalDisplay.Block, TablePrincipalWidth.FitContent,
                TablePrincipalMaxWidth.Containing100Percent, TablePrincipalOverflow.Auto,
                TablePrincipalOverflow.Auto, ContainerBoxSizing.BorderBox, margins),
            TablePrincipalBox(TablePrincipalDisplay.Table, TablePrincipalWidth.Auto,
                TablePrincipalMaxWidth.None, TablePrincipalOverflow.Visible,
                TablePrincipalOverflow.Visible, ContainerBoxSizing.BorderBox, margins))
    }

    @Test fun principalBoxesUseActualInclusiveViewportAndRejectAlteredPolicy() {
        val p = policy()
        for (w in listOf(0f, 638f, 639f)) assertSame(p.narrow, p.atViewport(w))
        for (w in listOf(639.5f, 640f, 1000f)) assertSame(p.wide, p.atViewport(w))
        for (w in listOf(-1f, Float.NaN, Float.NEGATIVE_INFINITY, Float.POSITIVE_INFINITY))
            assertThrows(IllegalArgumentException::class.java) { p.atViewport(w) }
        for (w in listOf(0L, 16777217L))
            assertThrows(IllegalArgumentException::class.java) { p.copy(maxViewportWidthPx = w) }
        assertEquals(16777216L, p.copy(maxViewportWidthPx = 16777216).maxViewportWidthPx)
        for (language in listOf("", "x".repeat(1025), "\ud800"))
            assertThrows(IllegalArgumentException::class.java) { p.copy(language = language) }
        assertEquals("é".repeat(512), p.copy(language = "é".repeat(512)).language)
        val badZero = ContainerMargin.Length(StyleLength(StyleLengthUnit.Px, -0.0f))
        assertThrows(IllegalArgumentException::class.java) {
            p.copy(narrow = p.narrow.copy(margins = p.narrow.margins.copy(top = badZero)))
        }
        assertThrows(IllegalArgumentException::class.java) {
            p.copy(wide = p.wide.copy(overflowX = TablePrincipalOverflow.Auto))
        }
        assertThrows(IllegalArgumentException::class.java) {
            p.copy(narrow = p.narrow.copy(margins = p.narrow.margins.copy(left = badZero)))
        }
    }

    @Test fun principalOwnerRetainsOriginalSemanticsAndRejectsCompetingOwners() {
        val caption = listOf(Span("text", "caption"))
        val rows = listOf(listOf(Cell(listOf(Span("text", "body")), true, 1, 1)))
        val style = TableStyle(background = "#123456")
        val t = Table(caption, rows, style = style, principalViewport = policy())
        assertSame(caption, t.caption); assertSame(rows, t.rows); assertSame(style, t.style)
        assertThrows(IllegalArgumentException::class.java) { t.copy(rows = emptyList()) }
        assertThrows(IllegalArgumentException::class.java) { t.copy(rowsHiddenMaxWidthPx = 639) }
        assertThrows(IllegalArgumentException::class.java) {
            t.copy(geometry = TableGeometry(width = TableWidth(TableWidthUnit.Px, 10)))
        }
        for (bad in listOf(TableStyle(width = StyleWidth(StyleWidthUnit.Px, 10f)),
                TableStyle(minWidth = StyleWidth(StyleWidthUnit.Px, 1f)),
                TableStyle(clear = FigureClear.Both))) {
            assertThrows(IllegalArgumentException::class.java) { t.copy(style = bad) }
        }
    }

    @Test fun alternatePaintPreservesBlackPresenceAndCanonicalDayOwnership() {
        val absent = CellBackgroundAlternates(0)
        assertNull(absent.dark); assertNull(absent.print)
        val black = CellBackgroundAlternates(1L shl 48)
        assertEquals(0, black.dark); assertNull(black.print)
        val both = CellBackgroundAlternates(0x123456L or (0xabcdefL shl 24) or (3L shl 48))
        assertEquals(0x123456, both.dark); assertEquals(0xabcdef, both.print)
        for (bad in listOf(1L, 1L shl 24, 1L shl 50, Long.MIN_VALUE, -1L))
            assertThrows(IllegalArgumentException::class.java) { CellBackgroundAlternates(bad) }
        assertThrows(IllegalArgumentException::class.java) { CellStyle(backgroundAlternates = absent) }
        assertThrows(IllegalArgumentException::class.java) { CellStyle(textAlign = CellTextAlign.Center, backgroundAlternates = absent) }
        val style = CellStyle(textAlign = CellTextAlign.Center, backgroundAlternates = black)
        val cell = Cell(emptyList(), true, 1, 1, background = "#000000", style = style)
        assertSame(style, cell.style); assertEquals(CellTextAlign.Center, cell.style!!.textAlign)
        for (day in listOf(null, "#ABCDEF", "black", "#00000000"))
            assertThrows(IllegalArgumentException::class.java) { cell.copy(background = day) }
        assertEquals("#000000", cell.copy(style = CellStyle(backgroundAlternates = both)).background)
    }
}
