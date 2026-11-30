package app.smallthingz.dict

import androidx.compose.ui.unit.Constraints
import org.junit.Assert.*
import org.junit.Test

/** Constructed scalar/source-binding controls only. No mounted reader, paint or Sun fixture. */
class PrincipalTableAllocationTest {
    private fun policy(): TablePrincipalViewport {
        val zero = ContainerMargin.Length(StyleLength(StyleLengthUnit.Px, 0f))
        val margins = ContainerMargins(zero, ContainerMargin.Auto, zero, ContainerMargin.Auto)
        return TablePrincipalViewport(639L, TableContainingDirection.Rtl, "test",
            TablePrincipalBox(TablePrincipalDisplay.Block, TablePrincipalWidth.FitContent,
                TablePrincipalMaxWidth.Containing100Percent, TablePrincipalOverflow.Auto,
                TablePrincipalOverflow.Auto, ContainerBoxSizing.BorderBox, margins),
            TablePrincipalBox(TablePrincipalDisplay.Table, TablePrincipalWidth.Auto,
                TablePrincipalMaxWidth.None, TablePrincipalOverflow.Visible,
                TablePrincipalOverflow.Visible, ContainerBoxSizing.BorderBox, margins))
    }
    private fun source(p: TablePrincipalViewport) = Table(emptyList(),
        listOf(listOf(Cell(listOf(Span("text", "original body")), false, 1, 1))),
        principalViewport = p)

    @Test fun rawIntrinsicsStayIndependentUntilSameSourceParentAllocation() {
        val p = policy()
        val table = source(p)
        val input = NativeTableMarginMeasureInput(table)
        assertNull(input.containingWidth)
        // A parent's initial width reference may be zero; it is not an intrinsic maximum.
        val initialReference = NativeLayoutInput(0)
        val minimum = principalTableIntrinsicWidth(400, 3.5f)
        val maximum = principalTableIntrinsicWidth(800, 3.5f)
        assertEquals(0, initialReference.value)
        assertEquals(404, minimum); assertEquals(804, maximum)
        assertEquals(Constraints.Infinity, principalTableIntrinsicWidth(1, Float.NaN))
        assertEquals(Constraints.Infinity, principalTableIntrinsicWidth(TablePixelLimit, .5f))
        val owner = Any()
        for (viewport in listOf(638f, 639f)) {
            input.bindPrincipal(owner, p, p.atViewport(viewport), 3.5f)
            assertEquals(NativeTablePrincipalAllocation(200, 200),
                input.principalAllocation(200, minimum, maximum))
            assertEquals(NativeTablePrincipalAllocation(600, 404),
                input.principalAllocation(600, minimum, maximum))
        }
        for (viewport in listOf(639.5f, 640f)) {
            input.bindPrincipal(owner, p, p.atViewport(viewport), 0f)
            assertEquals(NativeTablePrincipalAllocation(404, 404),
                input.principalAllocation(200, minimum, maximum))
        }
        input.bindPrincipal(owner, p, p.narrow, 3.5f)
        input.begin(0, 4, 4)
        assertEquals(0, input.containingWidth)
        assertEquals(404, principalTableIntrinsicWidth(400, 3.5f))
        assertEquals(804, principalTableIntrinsicWidth(800, 3.5f))
        assertEquals(NativeTablePrincipalAllocation(4, 4),
            input.principalAllocation(0, minimum, maximum))
        assertEquals(NativeTablePrincipalAllocation(804, 404),
            input.principalAllocation(1000, minimum, maximum))
        assertThrows(UnsupportedFloatLayout::class.java) {
            input.principalAllocation(200, maximum, minimum)
        }
    }

    @Test fun principalPublicationCannotSurviveRefusalRebindingOrForeignSource() {
        val p = policy()
        val table = source(p)
        val input = NativeTableMarginMeasureInput(table)
        val owner = Any()
        input.bindPrincipal(owner, p, p.narrow, 0f)
        input.begin(200, 200, 200)
        input.publish(owner, table, 200, 30, 200, scrolling = false)
        assertEquals(30, input.ready(200, 30).borderHeight)
        input.refuse(owner)
        assertThrows(UnsupportedFloatLayout::class.java) { input.ready(200, 30) }
        // Refusal clears geometry, while the committed mode remains available to a new request.
        assertEquals(NativeTablePrincipalAllocation(200, 200),
            input.principalAllocation(200, 400, 800))
        input.begin(200, 200, 200)
        assertThrows(UnsupportedFloatLayout::class.java) {
            input.publish(owner, table.copy(), 200, 30, 200, scrolling = false)
        }
        assertThrows(UnsupportedFloatLayout::class.java) { input.ready(200, 30) }
        input.publish(owner, table, 200, 30, 200, scrolling = false)
        input.bindPrincipal(owner, p, p.narrow, 2f)
        assertThrows(UnsupportedFloatLayout::class.java) { input.ready(200, 30) }
        input.begin(200, 200, 200)
        input.publish(owner, table, 200, 30, 200, scrolling = false)
        input.bindPrincipal(owner, p, p.wide, 0f)
        assertThrows(UnsupportedFloatLayout::class.java) { input.ready(200, 30) }
        val wide = input.principalAllocation(200, 400, 800)
        assertEquals(NativeTablePrincipalAllocation(400, 400), wide)
        input.begin(200, wide.width, wide.minimum)
        input.publish(owner, table, wide.width, 40, wide.width, scrolling = false)
        assertEquals(400f, input.ready(400, 40).placementWidth, 0f)
        input.unbind(owner)
        assertThrows(UnsupportedFloatLayout::class.java) { input.ready(400, 40) }
        assertThrows(UnsupportedFloatLayout::class.java) { input.principalAllocation(200, 400, 800) }
        assertThrows(UnsupportedFloatLayout::class.java) {
            input.bindPrincipal(Any(), p.copy(), p.narrow, 0f)
        }
        assertThrows(UnsupportedFloatLayout::class.java) {
            input.bindPrincipal(Any(), p, p.narrow.copy(), 0f)
        }
    }

    @Test fun fractionalPaddingScrollUsesExactPhysicalEndpoints() {
        for (rtl in listOf(false, true)) {
            val first = principalTableScrollGeometry(90.5f, 100.75f, 0, rtl)
            val last = principalTableScrollGeometry(90.5f, 100.75f, 11, rtl)
            assertEquals(91, first.viewportPixels); assertEquals(102, first.surfaceWidth)
            assertEquals(10.25f, first.overflow, 0f)
            assertEquals(if (rtl) -10.25f else 0f, first.physicalTranslation, 0f)
            assertEquals(if (rtl) 0f else -10.25f, last.physicalTranslation, 0f)
            val composedStart = (if (rtl) -11f else 0f) + first.childTranslation
            val composedEnd = (if (rtl) 0f else -11f) + last.childTranslation
            assertEquals(first.physicalTranslation, composedStart, 0f)
            assertEquals(last.physicalTranslation, composedEnd, 0f)
        }
        val short = principalTableScrollGeometry(90.5f, 80.25f, 0, true)
        assertEquals(0f, short.overflow, 0f)
        assertEquals(10.25f, short.alignment, 0f)
        assertThrows(IllegalArgumentException::class.java) {
            principalTableScrollGeometry(Float.NaN, 100f, 0, false)
        }
    }
}
