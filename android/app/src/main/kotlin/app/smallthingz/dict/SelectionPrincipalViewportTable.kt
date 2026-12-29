package app.smallthingz.dict

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.IntrinsicMeasurable
import androidx.compose.ui.layout.IntrinsicMeasureScope
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.Measurable
import androidx.compose.ui.layout.MeasurePolicy
import androidx.compose.ui.layout.MeasureResult
import androidx.compose.ui.layout.MeasureScope
import androidx.compose.ui.layout.Placeable
import androidx.compose.ui.unit.Constraints
import kotlin.math.ceil
import kotlin.math.floor

/** Selection from the original caption/grid and their actual principal placement. */
@Composable
internal fun SelectionPrincipalViewportTable(table: Table, policy: TablePrincipalViewport,
    viewportCssPx: Float, principalGrid: NativeTablePrincipalGrid,
    contextDirection: BidiResolvedDirection, spacing: Int, sink: SelectionGeometrySink,
    caption: (@Composable (SelectionGeometrySink) -> Unit)?,
    grid: @Composable (NativeLayoutInput<Int>, SelectionGeometrySink) -> Unit) {
    val identity = NativeDelegatedTableIdentity(table)
    val box = policy.atViewport(viewportCssPx)
    val narrow = box.display == TablePrincipalDisplay.Block
    val semantic = rememberNativeSemanticMeasurement()
    val input = remember(identity, policy) { NativeTableMarginMeasureInput(table) }
    val containingWidth = remember(identity, policy) { NativeLayoutInput(0) }
    val captionMinimum = remember(identity, policy) { NativeLayoutInput(0) }
    val inheritedCaption = LocalStaticCaptionInput.current
    val published = remember(identity, policy, principalGrid, caption != null, spacing) {
        arrayOfNulls<FloatTextGeometry>(2)
    }
    val pending = remember(identity, policy, principalGrid, narrow, caption != null, spacing) {
        arrayOfNulls<PrincipalSelectionPlacement>(1)
    }
    val publication = remember(identity, policy, principalGrid, narrow, caption != null, spacing) {
        NativeTableViewportPublication()
    }
    val message = remember(identity, policy) { NativeLayoutInput<String?>(null) }
    SideEffect { publication.invalidate = { semantic.changed() } }
    DisposableEffect(publication) {
        onDispose { pending[0] = null; sink(null); publication.close() }
    }
    fun refuse() {
        pending[0] = null
        sink(null)
        publication.publish(null, null)
    }
    fun publish(index: Int, value: FloatTextGeometry?) {
        if (published[index] !== value) { published[index] = value; semantic.changed() }
    }
    CompositionLocalProvider(LocalNativeSemanticMeasurement provides semantic,
        LocalNativeTableMarginMeasureInput provides input,
        LocalFloatTableWidthReference provides containingWidth) {
        Layout(modifier = semantic.modifier.then(inheritedCaption?.modifier ?: Modifier).fillMaxWidth(), content = {
            TablePrincipalViewportBox(table, policy, viewportCssPx, principalGrid.frame,
                captionMinimum, caption != null, spacing, principalGrid.failure,
                onUnavailable = { refuse() }, onPlacement = { placement ->
                    val body = published[1]
                    val heading = published[0]
                    val failure = when {
                        placement.unavailable || placement.clipped != narrow ->
                            "Principal selection received an unavailable or changed viewport mode"
                        body == null -> "Principal grid selection geometry is unavailable"
                        body.width != placement.gridWidth || body.height != placement.gridHeight ->
                            "Principal grid selection differs from its measured source grid"
                        caption != null && heading == null -> "Principal caption selection geometry is unavailable"
                        caption != null && (heading!!.width != placement.captionWidth || heading.height != placement.captionHeight) ->
                            "Principal caption selection differs from its measured caption"
                        caption != null && placement.captionWidth != placement.gridWidth ->
                            "Principal caption and grid widths differ"
                        else -> null
                    }
                    if (failure != null) refuse()
                    else {
                        val children = mutableListOf<PositionedSemanticChild>()
                        if (caption != null) children += PositionedSemanticChild(NoPaintGeometry(checkNotNull(heading)),
                            0f, placement.captionY, contextDirection)
                        children += PositionedSemanticChild(NoPaintGeometry(checkNotNull(body)), 0f, placement.gridY,
                            contextDirection, if (caption != null && heading?.text?.isNotEmpty() == true &&
                                body.text.isNotEmpty()) "\n" else "")
                        val height = ceil(maxOf(placement.gridY.toDouble() + placement.gridHeight,
                            placement.captionY.toDouble() + placement.captionHeight)).toInt()
                        val content = NativeSemanticGroup(maxOf(placement.gridWidth, placement.captionWidth),
                            height, children)
                        val geometry = if (narrow) NativeTableViewportGeometry(content, placement, publication::afterPublication)
                            else NativeSemanticGroup(placement.ownerWidth, placement.ownerHeight,
                                listOf(PositionedSemanticChild(content, placement.contentX, placement.contentY, contextDirection)))
                        pending[0] = PrincipalSelectionPlacement(content, placement, geometry)
                    }
                    failure
                }) {
                CompositionLocalProvider(LocalStaticCaptionInput provides null) {
                    caption?.invoke { publish(0, it) }
                    grid(captionMinimum) { publish(1, it) }
                }
            }
            NativeLayoutMessage(message)
        }, measurePolicy = object : MeasurePolicy {
            private fun intrinsic(children: List<IntrinsicMeasurable>, maximum: Boolean): Int {
                if (children.size != 2 || principalGrid.table !== table || table.principalViewport !== policy ||
                    narrow != (principalGrid.frame != null)) return Constraints.Infinity
                val child = children.first()
                return if (maximum) child.maxIntrinsicWidth(Constraints.Infinity)
                    else child.minIntrinsicWidth(Constraints.Infinity)
            }
            override fun IntrinsicMeasureScope.minIntrinsicWidth(measurables: List<IntrinsicMeasurable>, height: Int) =
                intrinsic(measurables, false)
            override fun IntrinsicMeasureScope.maxIntrinsicWidth(measurables: List<IntrinsicMeasurable>, height: Int) =
                intrinsic(measurables, true)

            override fun MeasureScope.measure(measurables: List<Measurable>, constraints: Constraints): MeasureResult = semantic.measure measurement@{
                val width = constraints.maxWidth.takeIf { constraints.hasBoundedWidth && it <= TablePixelLimit } ?: 0
                pending[0] = null
                input.begin(width, 0, 0)
                var child: Placeable? = null
                var warning: Placeable? = null
                var warningAttempted = false
                var success = false
                var reason: String? = null
                try {
                    if (measurables.size != 2 || principalGrid.table !== table || table.principalViewport !== policy ||
                        narrow != (principalGrid.frame != null))
                        throw UnsupportedFloatLayout("Principal selection source ownership changed")
                    if (!constraints.hasBoundedWidth || constraints.maxWidth > TablePixelLimit || spacing < 0)
                        throw UnsupportedFloatLayout("Principal selection needs bounded containing geometry")
                    if (inheritedCaption?.exclusions?.isNotEmpty() == true)
                        throw UnsupportedFloatLayout("Principal selection needs a shared external exclusion owner")
                    containingWidth.update(width)
                    val minimum = measurables.first().minIntrinsicWidth(Constraints.Infinity)
                    val maximum = measurables.first().maxIntrinsicWidth(Constraints.Infinity)
                    val allocated = input.principalAllocation(width, minimum, maximum)
                    input.begin(width, allocated.width, allocated.minimum)
                    child = measurables.first().measure(Constraints(minWidth = allocated.width,
                        maxWidth = allocated.width, maxHeight = constraints.maxHeight))
                    principalGrid.failure.value?.let { throw UnsupportedFloatLayout(it) }
                    val actualChild = checkNotNull(child)
                    val measured = input.ready(actualChild.measuredWidth, actualChild.measuredHeight)
                    val selected = pending[0] ?: throw UnsupportedFloatLayout("Principal selection has no current measured placement")
                    if (selected.placement.ownerWidth != measured.borderWidth ||
                        selected.placement.ownerHeight != measured.borderHeight)
                        throw UnsupportedFloatLayout("Principal selection placement differs from the published source border box")
                    val margins = NativeTableAutoMargins(FloatMargins(0f, 0f, 0f, 0f), true, true)
                    val used = solveTableAutoMargins(width.toFloat(), measured.placementWidth,
                        margins, NativeTableMarginFlow.Block, policy.containingDirection)
                    val height = ceil(used.top.toDouble() + measured.placementHeight + used.bottom).toInt()
                    if (height !in 0..TablePixelLimit || height > constraints.maxHeight)
                        throw UnsupportedFloatLayout("Principal selection exceeds its available height")
                    val ownerHeight = maxOf(constraints.minHeight, height)
                    val owner = NativeSemanticGroup(width, ownerHeight,
                        listOf(PositionedSemanticChild(NoPaintGeometry(selected.geometry), used.left, used.top, contextDirection)))
                    message.update(null)
                    warningAttempted = true
                    warning = measurables.last().measure(Constraints.fixed(0, 0))
                    val completed = layout(width, ownerHeight) {
                        checkNotNull(warning).place(0, 0)
                        val x = floor(used.left).toInt(); val y = floor(used.top).toInt()
                        checkNotNull(child).let { value ->
                            value.placeWithLayer(x - (value.width - value.measuredWidth) / 2,
                                y - (value.height - value.measuredHeight) / 2) {
                                translationX = used.left - x; translationY = used.top - y
                            }
                        }
                    }
                    sink(owner)
                    if (narrow) publication.publish(selected.content, selected.placement)
                    else publication.publish(null, null)
                    success = true
                    return@measurement completed
                } catch (error: UnsupportedFloatLayout) { reason = error.message }
                  catch (error: IllegalArgumentException) { reason = error.message }
                  catch (error: IllegalStateException) { reason = error.message }
                finally {
                    if (!success) {
                        input.begin(width, 0, 0)
                        refuse()
                    }
                }
                message.update("Principal selection layout unavailable. " + (reason ?: "Unknown source geometry refusal"))
                if (!warningAttempted) warning = measurables.last().measure(
                    Constraints(maxWidth = width, maxHeight = constraints.maxHeight))
                val warningHeight = warning?.measuredHeight ?: 0
                val height = nativeFallbackHeight(constraints,
                    warningHeight.toLong() + (child?.measuredHeight ?: 0))
                layout(width, height) {
                    warning?.place(0, 0)
                    child?.let { value -> value.place(-(value.width - value.measuredWidth) / 2,
                        warningHeight - (value.height - value.measuredHeight) / 2) }
                }
            }
        })
    }
}

private data class PrincipalSelectionPlacement(val content: FloatTextGeometry,
    val placement: NativeTableBlockPlacement, val geometry: FloatTextGeometry)
