package app.smallthingz.dict

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** Synthetic source-owned metrics and prepared native paint; no publication fixture. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31], manifest = Config.NONE)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class NativeTablePrincipalPaintTest {
    private fun principalPolicy(): TablePrincipalViewport {
        val zero = ContainerMargin.Length(StyleLength(StyleLengthUnit.Px, 0f))
        val margins = ContainerMargins(zero, ContainerMargin.Auto, zero, ContainerMargin.Auto)
        return TablePrincipalViewport(
            639L, TableContainingDirection.Rtl, "test",
            TablePrincipalBox(
                TablePrincipalDisplay.Block, TablePrincipalWidth.FitContent,
                TablePrincipalMaxWidth.Containing100Percent,
                TablePrincipalOverflow.Auto, TablePrincipalOverflow.Auto,
                ContainerBoxSizing.BorderBox, margins
            ),
            TablePrincipalBox(
                TablePrincipalDisplay.Table, TablePrincipalWidth.Auto,
                TablePrincipalMaxWidth.None,
                TablePrincipalOverflow.Visible, TablePrincipalOverflow.Visible,
                ContainerBoxSizing.BorderBox, margins
            )
        )
    }

    private fun receipt(table: Table): NativeTablePrincipalMetrics =
        checkNotNull(NativeTablePrincipalMetrics.resolve(table,
            nativeTableRowProjection(table, 639.0), 639.0, 1f, 20f, false))

    @Test fun relocatedCollapsedOuterWinnerRequiresFreshCellIntrinsicAllocation() {
        val hidden = StyleBorderEdge.Hidden
        val cell = Cell(listOf(Span("text", "Original")), false, 1, 1,
            style = CellStyle(border = StyleBorder.Solid(StyleLength(StyleLengthUnit.Px, 8f), "#0000ff")))
        val rows = listOf(listOf(cell))
        val style = TableStyle(border = StyleBorder.Edges(hidden, hidden, hidden, hidden),
            collapse = TableCollapse.Collapse)
        val table = Table(listOf(Span("text", "Caption")), rows, style = style,
            principalViewport = principalPolicy())
        val source = receipt(table)
        assertEquals(TablePixelInsets(0, 0, 0, 0), source.metrics.style!!.cellInsets.single())
        val narrow = nativeTablePrincipalGrid(table, source, true, 1f, 20f, false, null, Color.BLACK)
        val inner = narrow.metrics
        assertSame(table, narrow.table)
        assertSame(table, narrow.frame!!.table)
        assertEquals(TablePixelInsets(4, 4, 4, 4), inner.style!!.cellInsets.single())
        assertEquals(TablePixelInsets(0, 0, 0, 0), inner.outerBorder)
        assertEquals(TablePixelInsets(0, 0, 0, 0), inner.style!!.tablePadding)
        // The prepared metrics are a seed; actual cell minima include the new winners.
        val grid = tableGrid(table)
        val measured = checkNotNull(inlineTableMetrics(inner, grid,
            intArrayOf(28), intArrayOf(68), availableWidth = 10))
        assertEquals(28, measured.width)
        val pixels = checkNotNull(tablePixelLayout(grid, measured.columnWidth, measured.minRowHeight,
            intArrayOf(30), measured.cellSpacing, measured.borderWidth, measured.width,
            measured.extraColumns, measured.style!!.tablePadding, measured.columnWidths,
            measured.outerBorder, pairedGrid = true))
        assertEquals(28, pixels.width)
        assertEquals(0, pixels.cellLeft(0))
        val wide = nativeTablePrincipalGrid(table, source, false, 1f, 20f, false, null, Color.BLACK)
        assertSame(source.metrics, wide.metrics)
        assertNull(wide.frame)
        assertSame(rows, table.rows)
        assertSame(style, table.style)
        assertSame(cell, table.rows.single().single())
        assertThrows(IllegalArgumentException::class.java) {
            nativeTablePrincipalGrid(table.copy(), source, true, 1f, 20f, false, null, Color.BLACK)
        }
        assertThrows(IllegalArgumentException::class.java) {
            nativeTablePrincipalGrid(table, source, true, 2f, 20f, false, null, Color.BLACK)
        }
    }

    @Test fun stationaryFramePreparesOriginalBorderAndPaddingOnceBeforePaint() {
        val px = StyleLength(StyleLengthUnit.Px, 6f)
        val style = TableStyle(background = "#00ff00", collapse = TableCollapse.Separate,
            border = StyleBorder.Solid(StyleLength(StyleLengthUnit.Px, 4f), "#ff0000"),
            padding = StyleEdges(px, px, px, px))
        val cell = Cell(listOf(Span("text", "Wide original")), false, 1, 1, background = "#0000ff")
        val table = Table(listOf(Span("text", "Caption")), listOf(listOf(cell)), style = style,
            principalViewport = principalPolicy())
        val source = receipt(table)
        val grid = nativeTablePrincipalGrid(table, source, true, 1f, 20f, false, null, Color.BLACK)
        val frame = checkNotNull(grid.frame)
        assertEquals(FloatMargins(10f, 10f, 10f, 10f), frame.insets)
        assertEquals(FloatMargins(4f, 4f, 4f, 4f), frame.borderInsets)
        assertEquals(source.metrics.width - 20, grid.metrics.width)
        assertNull(grid.metrics.style!!.background)
        assertEquals(TablePixelInsets(0, 0, 0, 0), grid.metrics.style!!.tablePadding)
        val input = RectF(0f, 0f, 100f, 60f)
        val paint = frame.prepare(input)
        input.right = 1f
        assertSame(table, paint.table)
        assertEquals(RectF(0f, 0f, 100f, 60f), paint.borderBox)
        assertEquals(RectF(4f, 4f, 96f, 56f), paint.paddingBox)
        paint.paddingBox.right = 2f
        assertEquals(RectF(4f, 4f, 96f, 56f), paint.paddingBox)
        assertThrows(IllegalArgumentException::class.java) { frame.prepare(RectF(0f, 0f, 19f, 60f)) }
        val bitmap = Bitmap.createBitmap(100, 60, Bitmap.Config.ARGB_8888)
        try {
            val canvas = Canvas(bitmap)
            val brush = Paint().apply { color = Color.BLUE }
            for (pan in listOf(0f, -17.5f, -80f)) {
                bitmap.eraseColor(Color.TRANSPARENT)
                paint.paintBackground(canvas)
                assertEquals(Color.GREEN, bitmap.getPixel(50, 30))
                val saved = canvas.save()
                try {
                    canvas.clipRect(paint.paddingBox)
                    canvas.translate(pan, 0f)
                    canvas.drawRect(RectF(10f, 10f, 200f, 50f), brush)
                } finally { canvas.restoreToCount(saved) }
                paint.paintBorder(canvas)
                assertEquals(Color.RED, bitmap.getPixel(1, 30))
                assertEquals(Color.RED, bitmap.getPixel(98, 30))
                assertEquals(Color.RED, bitmap.getPixel(50, 1))
                assertEquals(Color.RED, bitmap.getPixel(50, 58))
                assertEquals(Color.GREEN, bitmap.getPixel(50, 5))
                assertEquals(Color.BLUE, bitmap.getPixel(50, 30))
            }
        } finally { bitmap.recycle() }
        assertSame(style, table.style)
        assertSame(cell, table.rows.single().single())
    }
}
