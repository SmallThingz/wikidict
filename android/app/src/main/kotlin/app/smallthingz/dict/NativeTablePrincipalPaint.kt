package app.smallthingz.dict

import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.RectF
import androidx.compose.runtime.staticCompositionLocalOf

/** Only this resolver can bind prepared metrics to their exact source and inputs. */
internal class NativeTablePrincipalMetrics private constructor(
    val table: Table, val metrics: TableRenderMetrics, val density: Float,
    val normalBodyPixels: Float, val rtl: Boolean,
) {
    companion object {
        fun resolve(table: Table, projection: NativeTableRowProjection, documentWidth: Double,
            density: Float, normalBodyPixels: Float, rtl: Boolean): NativeTablePrincipalMetrics? {
            require(projection.source === table && table.principalViewport != null)
            require(documentWidth.isFinite() && documentWidth >= 0.0)
            val metrics = tableRenderMetricsWithProjection(table, 1, 0, 0, density,
                containerFontPixels = normalBodyPixels, rtl = rtl,
                rootViewportCssWidth = documentWidth, rowProjection = projection) ?: return null
            return NativeTablePrincipalMetrics(table, metrics, density, normalBodyPixels, rtl)
        }
    }
}

/** Runtime preparation for the same source Table, never a replacement anonymous grid. */
internal class NativeTablePrincipalGrid(
    val table: Table,
    val metrics: TableRenderMetrics,
    val frame: NativeTablePrincipalFrame?,
) {
    val failure = NativeLayoutInput<String?>(null)
}
internal val LocalNativeTablePrincipalGrid = staticCompositionLocalOf<NativeTablePrincipalGrid?> { null }

/** Narrow display:block moves only the original outer box to the stationary owner.
 * Cell borders/padding and their collapsed conflict winners are recomputed from source.
 * Wide display:table keeps its original metrics and decoration. */
internal fun nativeTablePrincipalGrid(table: Table, receipt: NativeTablePrincipalMetrics, narrow: Boolean,
    density: Float, normalBodyPixels: Float, rtl: Boolean,
    tableInk: NativeSemanticBorderInk?, legacyArgb: Int): NativeTablePrincipalGrid {
    require(table.principalViewport != null && receipt.table === table)
    require(receipt.density.toRawBits() == density.toRawBits() &&
        receipt.normalBodyPixels.toRawBits() == normalBodyPixels.toRawBits() && receipt.rtl == rtl)
    val original = receipt.metrics
    require(density.isFinite() && density > 0f && normalBodyPixels.isFinite() && normalBodyPixels >= 0f)
    if (!narrow) return NativeTablePrincipalGrid(table, original, null)
    val grid = tableGrid(table)
    require(grid.cells.isNotEmpty() && !original.rowsHidden && !original.rowVisibility)
    require(original.style == null || original.style.decorationScale == 1.0)
    val resolved = original.style ?: resolveTableStyle(table, grid, density, normalBodyPixels,
        original.cellPadding, original.borderWidth, 1.0, rtl)
    val zero = TablePixelInsets(0, 0, 0, 0)
    val absent = TableStyleBorder(0f, null, TableStroke.None)
    val noOuter = TableCellBorders(absent, absent, absent, absent)
    val cellPadding = grid.cells.map { placed ->
        placed.cell.style?.padding?.let { tableStyleEdgesPixels(it, density, normalBodyPixels, 1.0) }
            ?: TablePixelInsets(original.cellPadding, original.cellPadding, original.cellPadding, original.cellPadding)
    }
    val cellInsets = if (resolved.collapse)
        collapsedTableCellInsets(grid, resolved.cellEdges, noOuter, cellPadding, rtl)
        else resolved.cellInsets
    val innerStyle = resolved.copy(background = null, border = absent, margins = zero,
        cellInsets = cellInsets, tablePadding = zero, outerEdges = noOuter, cornerRadii = null)
    val removed = original.outerBorder.horizontal.toLong() + (original.style?.tablePadding?.horizontal ?: 0)
    val innerWidth = original.width.toLong() - removed
    require(innerWidth in 0L..TablePixelLimit.toLong())
    // A seed only: changed collapsed winners require the actual cells' intrinsic widths.
    // The same-reference TableGridView hook requires that path before pixel allocation.
    val inner = original.copy(width = innerWidth.toInt(), borderWidth = 0, outerBorder = zero, style = innerStyle)
    // A block principal's padding is outside the inner grid even if its grid collapses borders.
    val padding = table.style?.padding?.let { tableBoxPaddingPixels(it, density, normalBodyPixels) } ?: zero
    val frame = PreparedPrincipalFrame(table, resolved, padding, tableInk, legacyArgb)
    return NativeTablePrincipalGrid(table, inner, frame)
}

private class PreparedPrincipalFrame(
    override val table: Table,
    private val source: TableResolvedStyle,
    padding: TablePixelInsets,
    tableInk: NativeSemanticBorderInk?,
    legacyArgb: Int,
) : NativeTablePrincipalFrame {
    private val edges = listOf(source.outerEdges.top, source.outerEdges.right,
        source.outerEdges.bottom, source.outerEdges.left)
    private val colors = edges.map { edge ->
        require(edge.width.isFinite() && edge.width >= 0f && edge.width <= TablePixelLimit)
        if (!edge.resolved) edge.color?.let { checkNotNull(canonicalColorArgb(it)).toInt() } ?: legacyArgb
        else when (val paint = edge.sourcePaint) {
            is StyleBorderPaint.Rgb -> checkNotNull(canonicalColorArgb(paint.value)).toInt()
            StyleBorderPaint.OwnerCurrentColor -> {
                val owner = checkNotNull(edge.sourceOwner)
                val expected = NativeTableBorderOwner(table, table, NativeTableBorderOrigin.Table)
                require(owner == expected)
                nativeTableOwnerCurrentColor(owner, NativeTableBorderOwnerInk(expected, tableInk))
            }
            null -> {
                require(edge.stroke == TableStroke.None || edge.stroke == TableStroke.Hidden)
                legacyArgb
            }
        }
    }
    override val borderInsets = FloatMargins(edges[0].width, edges[1].width, edges[2].width, edges[3].width)
    override val insets = FloatMargins(edges[0].width + padding.top, edges[1].width + padding.right,
        edges[2].width + padding.bottom, edges[3].width + padding.left)
    private val background = source.background?.let { checkNotNull(canonicalColorArgb(it)).toInt() }

    init {
        require(listOf(insets.top, insets.right, insets.bottom, insets.left).all { it <= TablePixelLimit })
        require(insets.left.toDouble() + insets.right <= TablePixelLimit &&
            insets.top.toDouble() + insets.bottom <= TablePixelLimit)
    }

    override fun prepare(borderBox: RectF): NativeTablePrincipalPaint {
        val box = RectF(borderBox)
        require(listOf(box.left, box.top, box.right, box.bottom).all(Float::isFinite))
        require(box.width() in 0f..TablePixelLimit.toFloat() && box.height() in 0f..TablePixelLimit.toFloat())
        require(box.width() >= insets.left + insets.right && box.height() >= insets.top + insets.bottom)
        val preparedPaddingBox = RectF(box.left + borderInsets.left, box.top + borderInsets.top,
            box.right - borderInsets.right, box.bottom - borderInsets.bottom)
        val corners = source.cornerRadii
        val rounded = corners?.let {
            require(edges.all { e -> e.width == edges[0].width &&
                (e.stroke == TableStroke.Solid || e.stroke == TableStroke.None) })
            require(colors.all { it == colors[0] })
            NativeContainerDecoration(background, colors[0], edges[0].width, nativeCorners = it).also {
                it.prepareCorners(box)
            }
        }
        val preparedShape = corners?.let {
            NativeTableCornerShape(NativeFloatBounds(box.left, box.top, box.right, box.bottom), it, edges[0].width)
        }
        val precise = preparedShape?.let { nativeTableContentClip(it, preparedPaddingBox) }
        val border = if (rounded == null) NativeTableResolvedBorderPaint(NativeTableResolvedBorderPlan(
            regions(box), emptyMap(), null)) else null
        val brush = background?.let { value -> Paint(Paint.ANTI_ALIAS_FLAG).apply { color = value } }
        return object : NativeTablePrincipalPaint {
            override val table: Table = this@PreparedPrincipalFrame.table
            override val borderBox: RectF get() = RectF(box)
            override val paddingBox: RectF get() = RectF(preparedPaddingBox)
            override val preciseClip: NativeTextClip? = precise
            override val cornerClip: NativeTableCornerShape? = preparedShape
            override fun paintBackground(canvas: Canvas) {
                if (rounded != null) rounded.paint(canvas, box, paintBackground = true, paintBorder = false)
                else if (brush != null && !box.isEmpty) canvas.drawRect(box, brush)
            }
            override fun paintBorder(canvas: Canvas) {
                if (rounded != null) rounded.paint(canvas, box, paintBackground = false, paintBorder = true)
                else checkNotNull(border).paintOuter(canvas)
            }
        }
    }

    /** Original per-side geometry with the existing prepared native border painter.
     * display:block is a separate border box; the inner grid's collapse policy stays inside. */
    private fun regions(box: RectF): List<NativeTableResolvedBorderRegion> {
        val rectangle = NativeTableBorderRectangle(box.left, box.top, box.right, box.bottom)
        val widths = NativeTableBorderWidths(edges[0].width, edges[1].width, edges[2].width, edges[3].width)
        return NativeTableBorderSide.entries.mapIndexedNotNull { index, side ->
            val edge = edges[index]
            if (edge.width == 0f || edge.stroke == TableStroke.None || edge.stroke == TableStroke.Hidden)
                return@mapIndexedNotNull null
            val polygon = checkNotNull(nativeTableBorderSideBand(rectangle, widths, side))
            val line = when (side) {
                NativeTableBorderSide.Top -> TableBorderSegment(box.left, box.top + edge.width / 2f,
                    box.right, box.top + edge.width / 2f, edge.width, edge.color, edge.stroke)
                NativeTableBorderSide.Right -> TableBorderSegment(box.right - edge.width / 2f, box.top,
                    box.right - edge.width / 2f, box.bottom, edge.width, edge.color, edge.stroke)
                NativeTableBorderSide.Bottom -> TableBorderSegment(box.left, box.bottom - edge.width / 2f,
                    box.right, box.bottom - edge.width / 2f, edge.width, edge.color, edge.stroke)
                NativeTableBorderSide.Left -> TableBorderSegment(box.left + edge.width / 2f, box.top,
                    box.left + edge.width / 2f, box.bottom, edge.width, edge.color, edge.stroke)
            }
            val low = when (side) {
                NativeTableBorderSide.Top -> box.top
                NativeTableBorderSide.Right -> box.right - edge.width
                NativeTableBorderSide.Bottom -> box.bottom - edge.width
                NativeTableBorderSide.Left -> box.left
            }
            val high = when (side) {
                NativeTableBorderSide.Top -> box.top + edge.width
                NativeTableBorderSide.Right -> box.right
                NativeTableBorderSide.Bottom -> box.bottom
                NativeTableBorderSide.Left -> box.left + edge.width
            }
            require(high > low)
            NativeTableResolvedBorderRegion(side, edge.stroke, false, colors[index],
                listOf(polygon.outerStart, polygon.outerEnd, polygon.innerEnd, polygon.innerStart),
                line, low, high, edge.sourceOwner)
        }
    }
}
