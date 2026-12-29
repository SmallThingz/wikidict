package app.smallthingz.dict

import android.graphics.Canvas
import android.graphics.RectF
import androidx.compose.foundation.MutatePriority
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.gestures.FlingBehavior
import androidx.compose.foundation.gestures.ScrollableDefaults
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.drawscope.ContentDrawScope
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.layout.IntrinsicMeasurable
import androidx.compose.ui.layout.IntrinsicMeasureScope
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.Measurable
import androidx.compose.ui.layout.MeasurePolicy
import androidx.compose.ui.layout.MeasureResult
import androidx.compose.ui.layout.MeasureScope
import androidx.compose.ui.layout.Placeable
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.node.DrawModifierNode
import androidx.compose.ui.node.ModifierNodeElement
import androidx.compose.ui.node.invalidateDraw
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.LayoutDirection
import kotlin.math.ceil
import kotlin.math.floor
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** Prepared from the same original Table. Insets are physical border plus padding. */
internal interface NativeTablePrincipalFrame {
    val table: Table
    val insets: FloatMargins
    val borderInsets: FloatMargins
    fun prepare(borderBox: RectF): NativeTablePrincipalPaint
}
internal interface NativeTablePrincipalPaint {
    val table: Table
    val borderBox: RectF
    val paddingBox: RectF
    val preciseClip: NativeTextClip?
    val cornerClip: NativeTableCornerShape? get() = null
    fun paintBackground(canvas: Canvas)
    fun paintBorder(canvas: Canvas)
}

/** Raw intrinsic queries do not borrow a previous or not-yet-assigned containing width. */
internal fun principalTableIntrinsicWidth(inner: Int, edges: Float): Int {
    if (inner !in 0..TablePixelLimit || !edges.isFinite() ||
        edges !in 0f..TablePixelLimit.toFloat()) return Constraints.Infinity
    val original = inner.toDouble() + edges.toDouble()
    return if (!original.isFinite() || original > TablePixelLimit) Constraints.Infinity else ceil(original).toInt()
}
internal data class NativeTablePrincipalAllocation(val width: Int, val minimum: Int)

/** Only the same-source parent allocation resolves the narrow containing maximum. */
internal fun principalTableAllocation(containing: Int, minimum: Int, maximum: Int,
    edges: Float, narrow: Boolean): NativeTablePrincipalAllocation {
    if (containing !in 0..TablePixelLimit || minimum !in 0..TablePixelLimit ||
        maximum !in minimum..TablePixelLimit || !edges.isFinite() ||
        edges !in 0f..TablePixelLimit.toFloat())
        throw UnsupportedFloatLayout("Principal table intrinsic allocation is unavailable")
    val intrinsic = ContainerWidths(minimum.toFloat(), maximum.toFloat())
    val width = if (!narrow) intrinsicTableGridWidth(containing.toFloat(), intrinsic) else {
        // Geometry-only operand; no authored Table or Container is replaced.
        val scalar = ContainerStyle(width = ContainerWidth.FitContent,
            maxWidth = ContainerMaxWidth.Length(StyleWidth(StyleWidthUnit.Percent, 100f)),
            boxSizing = ContainerBoxSizing.BorderBox)
        ceil(maxOf(edges, containerBoxWidth(scalar, containing.toFloat(),
            intrinsic, 1f, 0f).borderBox)).toInt()
    }
    return NativeTablePrincipalAllocation(width, if (narrow) minOf(minimum, width) else minimum)
}

/** Reuse the existing exact endpoint correction with a fractional padding extent. */
internal fun principalTableScrollGeometry(viewport: Float, extent: Float, position: Int,
    rtl: Boolean): NativeTableBlockScrollGeometry {
    require(viewport.isFinite() && extent.isFinite() &&
        viewport in 0f..TablePixelLimit.toFloat() && extent in 0f..TablePixelLimit.toFloat())
    val integerExtent = ceil(extent).toInt()
    val shift = integerExtent - extent
    val base = tableBlockScrollGeometry(viewport + shift, integerExtent, position, rtl)
    val pixels = ceil(viewport).toInt()
    val surface = pixels.toLong() + ceil(base.overflow).toInt()
    if (surface > TablePixelLimit) throw UnsupportedFloatLayout("Principal table scroll extent exceeds native geometry")
    return base.copy(viewportPixels = pixels, surfaceWidth = surface.toInt())
}

/** Integral Compose scroll state with exact physical padding-box endpoints. */
internal class PrincipalScrollOwner(private val state: ScrollState, private val scope: CoroutineScope,
    private val flingBehavior: FlingBehavior, private val invalidate: () -> Unit) : NativeHorizontalScrollTarget {
    var viewport = 0f
    var extent = 0f
    var paddingLeft = 0f
    var rtl = false
    var active = false
    private var closed = false
    private var motion: Job? = null
    private var measuredRevision = 0L
    private data class Reveal(val afterRevision: Long, val completed: () -> Unit, var applied: Int? = null)
    private var pending: Reveal? = null
    override fun scrollBy(physicalDistance: Float): Float {
        if (closed || !active || !physicalDistance.isFinite()) return 0f
        motion?.cancel(); pending = null
        val used = state.dispatchRawDelta(if (rtl) -physicalDistance else physicalDistance)
        if (used != 0f) invalidate()
        return if (rtl) -used else used
    }
    override fun fling(physicalVelocity: Float) {
        if (closed || !active || !physicalVelocity.isFinite()) return
        motion?.cancel(); pending = null
        motion = scope.launch {
            state.scroll {
                with(flingBehavior) { performFling(if (rtl) -physicalVelocity else physicalVelocity) }
            }
        }
    }
    override fun cancel() {
        if (closed) return
        motion?.cancel(); pending = null
        motion = scope.launch { state.scroll(MutatePriority.UserInput) {} }
    }
    fun reveal(rect: RectF, complete: () -> Unit) {
        // Even an already-visible or invalid new request supersedes previous work.
        motion?.cancel(); motion = null; pending = null
        if (closed || !active) { complete(); return }
        val geometry = principalTableScrollGeometry(viewport, extent, state.value, rtl)
        var translation = geometry.physicalTranslation + geometry.alignment
        val left = rect.left + paddingLeft; val right = rect.right + paddingLeft
        if (!left.isFinite() || !right.isFinite() || right < left) { complete(); return }
        if (left + translation < 0f) translation = -left
        else if (right + translation > viewport) translation = viewport - right
        translation = translation.coerceIn(-geometry.overflow, 0f)
        val wanted = if (rtl) geometry.overflow + translation else -translation
        val rounded = if (wanted >= state.value) ceil(wanted).toInt() else floor(wanted).toInt()
        val target = rounded.coerceIn(0, ceil(geometry.overflow).toInt())
        if (target == state.value) { complete(); return }
        val request = Reveal(measuredRevision, complete)
        pending = request
        motion = scope.launch {
            state.scrollTo(target)
            if (pending === request) request.applied = state.value
            invalidate()
        }
    }
    fun measured(): Long { measuredRevision++; return measuredRevision }
    fun placed(revision: Long, value: Int) {
        val request = pending ?: return
        if (closed || revision <= request.afterRevision || request.applied != value) return
        pending = null; request.completed()
    }
    fun unavailable() { active = false; motion?.cancel(); pending = null }
    fun close() { closed = true; unavailable() }
}

private class PrincipalDraw {
    var paint: NativeTablePrincipalPaint? = null
        private set
    private var node: PrincipalDrawNode? = null
    val modifier: Modifier = PrincipalDrawElement(this)
    fun publish(next: NativeTablePrincipalPaint?) { paint = next; node?.invalidateDraw() }
    fun attach(value: PrincipalDrawNode) { node = value; value.invalidateDraw() }
    fun detach(value: PrincipalDrawNode) { if (node === value) node = null }
}
private data class PrincipalDrawElement(val publication: PrincipalDraw) : ModifierNodeElement<PrincipalDrawNode>() {
    override fun create() = PrincipalDrawNode(publication)
    override fun update(node: PrincipalDrawNode) = node.update(publication)
}
private class PrincipalDrawNode(private var publication: PrincipalDraw) : Modifier.Node(), DrawModifierNode {
    override fun onAttach() = publication.attach(this)
    override fun onDetach() = publication.detach(this)
    fun update(next: PrincipalDraw) {
        if (next === publication) return
        if (isAttached) publication.detach(this)
        publication = next
        if (isAttached) publication.attach(this)
    }
    override fun ContentDrawScope.draw() {
        val paint = publication.paint
        if (paint == null) { drawContent(); return }
        val canvas = drawContext.canvas.nativeCanvas
        paint.paintBackground(canvas)
        val saved = canvas.save()
        try {
            val box = paint.paddingBox
            canvas.clipRect(box)
            paint.preciseClip?.clip(canvas)
            drawContent()
        } finally { canvas.restoreToCount(saved) }
        paint.paintBorder(canvas)
    }
}
private data class PrincipalSurfaceRequest(val contentWidth: Float, val paddingWidth: Float,
    val padding: FloatMargins, val maxHeight: Int)
private data class PrincipalSurfaceMeasured(val request: PrincipalSurfaceRequest,
    val width: Int, val height: Float, val gridHeight: Int, val captionWidth: Int,
    val captionHeight: Int, val gridY: Float, val scrolling: NativeTableBlockScrollGeometry) {
    val pan: Float get() = scrolling.physicalTranslation
}

/** Caption and cells retain their original source owner. The native parent alone places
 * its automatic margins. Narrow scrolls its padding box; wide has no local scroll or clip. */
@Composable
internal fun TablePrincipalViewportBox(table: Table, policy: TablePrincipalViewport,
    viewportCssPx: Float, frame: NativeTablePrincipalFrame?, captionMinimum: NativeLayoutInput<Int>,
    hasCaption: Boolean, spacing: Int, failure: NativeLayoutInput<String?>,
    onPlacement: ((NativeTableBlockPlacement) -> String?)? = null, onUnavailable: () -> Unit = {},
    content: @Composable () -> Unit) {
    val principalBox = policy.atViewport(viewportCssPx)
    val narrow = principalBox.display == TablePrincipalDisplay.Block
    val input = LocalNativeTableMarginMeasureInput.current?.takeIf { it.table === table }
    val gridDirection = LocalLayoutDirection.current
    val rtl = policy.containingDirection == TableContainingDirection.Rtl
    val binding = remember(NativeDelegatedTableIdentity(table), policy, narrow, frame, hasCaption, spacing) { Any() }
    SideEffect { input?.bindPrincipal(binding, policy, principalBox,
        frame?.insets?.let { it.left + it.right } ?: 0f) }
    DisposableEffect(input, binding) { onDispose { input?.unbind(binding) } }
    val inheritedClip = LocalNativeScrollClip.current
    val parentScrollport = LocalNativeContainerScrollport.current
    val clip = remember(inheritedClip, binding) { NativeScrollClip(inheritedClip) }
    val view = LocalView.current
    val scroll = rememberScrollState()
    val semantic = LocalNativeSemanticMeasurement.current
    val remeasure = remember(binding) { NativeLayoutInput(Unit) }
    val scope = rememberCoroutineScope()
    val fling = ScrollableDefaults.flingBehavior()
    val scrollOwner = remember(binding, scroll, scope, fling, semantic) {
        PrincipalScrollOwner(scroll, scope, fling) { remeasure.invalidate(); semantic?.changed() }
    }
    DisposableEffect(scrollOwner) { onDispose { scrollOwner.close() } }
    LaunchedEffect(scroll.value) { remeasure.invalidate(); semantic?.changed() }
    val draw = remember(binding) { PrincipalDraw() }
    val retainedClip = remember(binding) { arrayOfNulls<RectF>(1) }
    val request = remember(binding) { NativeLayoutInput<PrincipalSurfaceRequest?>(null) }
    val measured = remember(binding) { arrayOfNulls<PrincipalSurfaceMeasured>(1) }
    val widthInput = remember(binding) { NativeLayoutInput(0) }
    val message = remember(binding) { NativeLayoutInput<String?>(null) }
    val zero = FloatMargins(0f, 0f, 0f, 0f)
    fun edges(): FloatMargins {
        if (table.principalViewport !== policy || narrow != (frame != null) ||
            frame != null && frame.table !== table)
            throw UnsupportedFloatLayout("Principal table source/frame ownership changed")
        val all = frame?.insets ?: zero
        val border = frame?.borderInsets ?: zero
        if (listOf(all.top, all.right, all.bottom, all.left, border.top, border.right, border.bottom, border.left)
                .any { !it.isFinite() || it !in 0f..TablePixelLimit.toFloat() } ||
            border.top > all.top || border.right > all.right || border.bottom > all.bottom || border.left > all.left)
            throw UnsupportedFloatLayout("Principal table edges are unavailable")
        return all
    }
    Layout(modifier = (input?.modifier ?: Modifier).then(remeasure.modifier).then(draw.modifier)
        .testTag("compiled-table-principal").onGloballyPositioned { coordinates ->
            if (narrow) {
                val paint = draw.paint
                val at = coordinates.localToWindow(Offset.Zero)
                val box = paint?.paddingBox ?: retainedClip[0] ?: RectF()
                clip.update(Rect(at.x + box.left, at.y + box.top, at.x + box.right, at.y + box.bottom),
                    view, paint?.preciseClip?.translated(at.x, at.y))
                clip.updateSemanticScroll(coordinates) { measured[0]?.let { Offset(it.pan, 0f) } }
            }
        }, content = {
        CompositionLocalProvider(LocalLayoutDirection provides if (rtl) LayoutDirection.Rtl else LayoutDirection.Ltr) {
            Layout(modifier = request.modifier.testTag("compiled-table-principal-content")
                .then(if (narrow) Modifier.horizontalScroll(scroll) else Modifier), content = {
                CompositionLocalProvider(LocalLayoutDirection provides gridDirection,
                    LocalNativeScrollClip provides if (narrow) clip else inheritedClip,
                    LocalNativeContainerScrollport provides (narrow || parentScrollport),
                    LocalNativeTableMarginMeasureInput provides null,
                    LocalFloatTableWidthReference provides widthInput, content = content)
            }, measurePolicy = object : MeasurePolicy {
                private fun intrinsic(children: List<IntrinsicMeasurable>, maximum: Boolean): Int {
                    if (children.size != if (hasCaption) 2 else 1) return Constraints.Infinity
                    val grid = children[if (hasCaption) 1 else 0]
                    val caption = if (hasCaption) children.first().minIntrinsicWidth(Constraints.Infinity) else 0
                    return maxOf(caption, if (maximum) grid.maxIntrinsicWidth(Constraints.Infinity)
                        else grid.minIntrinsicWidth(Constraints.Infinity))
                }
                override fun IntrinsicMeasureScope.minIntrinsicWidth(measurables: List<IntrinsicMeasurable>, height: Int) =
                    intrinsic(measurables, false)
                override fun IntrinsicMeasureScope.maxIntrinsicWidth(measurables: List<IntrinsicMeasurable>, height: Int) =
                    intrinsic(measurables, true)
                override fun MeasureScope.measure(measurables: List<Measurable>, constraints: Constraints): MeasureResult {
                    val wanted = request.value ?: throw UnsupportedFloatLayout("Principal table measurement request is absent")
                    if (measurables.size != if (hasCaption) 2 else 1)
                        throw UnsupportedFloatLayout("Principal table caption/grid slots changed")
                    val caption = measurables.firstOrNull().takeIf { hasCaption }
                    val grid = measurables[if (hasCaption) 1 else 0]
                    val available = floor(wanted.contentWidth).toInt()
                    widthInput.update(available)
                    var body: Placeable? = null
                    var heading: Placeable? = null
                    var bodyAttempted = false
                    var headingAttempted = false
                    var geometry: NativeTableBlockScrollGeometry? = null
                    var gridTop = 0L
                    var paddedHeight = 0f
                    var retainedFailure: String? = null
                    try {
                        val captionFloor = caption?.minIntrinsicWidth(Constraints.Infinity) ?: 0
                        if (captionFloor !in 0..TablePixelLimit || spacing < 0)
                            throw UnsupportedFloatLayout("Principal caption minimum is unavailable")
                        captionMinimum.update(captionFloor)
                        val bodyConstraints = Constraints(maxWidth = available, maxHeight = wanted.maxHeight)
                        bodyAttempted = true
                        body = grid.measure(bodyConstraints)
                        val actualBody = checkNotNull(body)
                        val width = actualBody.measuredWidth
                        if (width !in captionFloor..TablePixelLimit)
                            throw UnsupportedFloatLayout("Principal grid lost its source caption minimum")
                        if (caption != null) {
                            val headingConstraints = Constraints(minWidth = width, maxWidth = width,
                                maxHeight = wanted.maxHeight)
                            headingAttempted = true
                            heading = caption.measure(headingConstraints)
                        }
                        gridTop = (heading?.measuredHeight ?: 0).toLong() + if (heading != null) spacing else 0
                        val height = gridTop + actualBody.measuredHeight
                        paddedHeight = height.toFloat() + wanted.padding.top + wanted.padding.bottom
                        val extent = width.toFloat() + wanted.padding.left + wanted.padding.right
                        if (height > wanted.maxHeight || !paddedHeight.isFinite() ||
                            paddedHeight > TablePixelLimit || paddedHeight > constraints.maxHeight)
                            throw UnsupportedFloatLayout("Principal table height exceeds native geometry")
                        geometry = if (narrow) principalTableScrollGeometry(wanted.paddingWidth, extent, scroll.value, rtl)
                            else NativeTableBlockScrollGeometry(width, width, 0f, 0f, 0f, 0f)
                    } catch (error: UnsupportedFloatLayout) { retainedFailure = error.message ?: "Principal table body is unavailable" }
                      catch (error: IllegalArgumentException) { retainedFailure = error.message ?: "Principal table body geometry is unavailable" }
                      catch (error: IllegalStateException) { retainedFailure = error.message ?: "Principal table body owner is unavailable" }
                    if (geometry == null) {
                        // Never measure an attempted child twice; retain every obtained source placeable.
                        val fallback = Constraints.fitPrioritizingWidth(minWidth = 0, minHeight = 0, maxWidth = available, maxHeight = wanted.maxHeight)
                        if (!bodyAttempted) {
                            captionMinimum.update(0)
                            body = try { grid.measure(fallback) }
                                catch (_: UnsupportedFloatLayout) { null }
                                catch (_: IllegalArgumentException) { null }
                                catch (_: IllegalStateException) { null }
                        }
                        if (caption != null && !headingAttempted) {
                            heading = try { caption.measure(fallback) }
                                catch (_: UnsupportedFloatLayout) { null }
                                catch (_: IllegalArgumentException) { null }
                                catch (_: IllegalStateException) { null }
                        }
                        gridTop = (heading?.measuredHeight ?: 0).toLong() + if (heading != null) spacing.coerceAtLeast(0) else 0
                        val extent = maxOf(body?.measuredWidth ?: 0, heading?.measuredWidth ?: 0).toFloat() +
                            wanted.padding.left + wanted.padding.right
                        geometry = try {
                            if (narrow) principalTableScrollGeometry(wanted.paddingWidth, extent, scroll.value, rtl)
                            else NativeTableBlockScrollGeometry(available, available, 0f, 0f, 0f, 0f)
                        } catch (_: IllegalArgumentException) { null }
                          catch (_: UnsupportedFloatLayout) { null }
                        if (geometry == null) geometry = NativeTableBlockScrollGeometry(
                            ceil(wanted.paddingWidth).toInt(), ceil(wanted.paddingWidth).toInt(), 0f, 0f, 0f, 0f)
                        val bounded = Constraints.fitPrioritizingWidth(minWidth = 0, minHeight = 0, maxWidth = checkNotNull(geometry).surfaceWidth,
                            maxHeight = constraints.maxHeight)
                        paddedHeight = nativeFallbackHeight(bounded, gridTop + (body?.measuredHeight ?: 0) +
                            ceil(wanted.padding.top + wanted.padding.bottom).toLong()).toFloat()
                    }
                    // A successful fallback grid cannot clear an earlier caption/layout refusal.
                    retainedFailure?.let { failure.update(it) }
                    val positioned = checkNotNull(geometry)
                    measured[0] = PrincipalSurfaceMeasured(wanted, body?.measuredWidth ?: 0,
                        paddedHeight, body?.measuredHeight ?: 0, heading?.measuredWidth ?: 0,
                        heading?.measuredHeight ?: 0, gridTop.toFloat(), positioned)
                    return layout(positioned.surfaceWidth, ceil(paddedHeight).toInt()) {
                        fun Placeable.at(y: Float) {
                            val x = wanted.padding.left + positioned.childTranslation
                            val left = floor(x).toInt(); val top = floor(y).toInt()
                            placeWithLayer(left - (this.width - measuredWidth) / 2,
                                top - (this.height - measuredHeight) / 2) {
                                translationX = x - left; translationY = y - top
                            }
                        }
                        heading?.at(wanted.padding.top)
                        body?.at(wanted.padding.top + gridTop)
                    }
                }
            })
        }
        NativeLayoutMessage(message)
    }, measurePolicy = object : MeasurePolicy {
        private fun intrinsic(children: List<IntrinsicMeasurable>, maximum: Boolean): Int {
            val edge = try { edges() } catch (_: IllegalArgumentException) { return Constraints.Infinity }
                catch (_: UnsupportedFloatLayout) { return Constraints.Infinity }
            // Width preferences resolve later; this query reports the original content range.
            val child = children.first()
            val inner = if (maximum) child.maxIntrinsicWidth(Constraints.Infinity) else child.minIntrinsicWidth(Constraints.Infinity)
            return principalTableIntrinsicWidth(inner, edge.left + edge.right)
        }
        override fun IntrinsicMeasureScope.minIntrinsicWidth(measurables: List<IntrinsicMeasurable>, height: Int) =
            intrinsic(measurables, false)
        override fun IntrinsicMeasureScope.maxIntrinsicWidth(measurables: List<IntrinsicMeasurable>, height: Int) =
            intrinsic(measurables, true)
        override fun MeasureScope.measure(measurables: List<Measurable>, constraints: Constraints): MeasureResult {
            var geometryPublished = false
            try {
            draw.publish(null); measured[0] = null; retainedClip[0] = null
            // Refuse the prior publication before any current-frame validation can fail.
            input?.refuse(binding)
            val all = edges()
            val border = frame?.borderInsets ?: zero
            val bound = input ?: throw UnsupportedFloatLayout("Principal table requires its same-source margin owner")
            val allocated = bound.viewportWidth ?: throw UnsupportedFloatLayout("Principal table parent allocation is absent")
            // A wrapping Compose Box may clear the minimum while preserving the allocated maximum.
            // This layout returns exactly allocated pixels and its parent checks the published geometry.
            if (!constraints.hasBoundedWidth || constraints.maxWidth != allocated)
                throw UnsupportedFloatLayout("Principal table parent allocation changed")
            val contentWidth = allocated - all.left - all.right
            val paddingWidth = allocated - border.left - border.right
            if (contentWidth < 0f || paddingWidth < 0f)
                throw UnsupportedFloatLayout("Principal table edges exceed its border box")
            val pad = FloatMargins(all.top - border.top, all.right - border.right,
                all.bottom - border.bottom, all.left - border.left)
            val maxHeight = if (constraints.hasBoundedHeight)
                (constraints.maxHeight - ceil(all.top + all.bottom).toInt()).coerceAtLeast(0) else Constraints.Infinity
            val wanted = PrincipalSurfaceRequest(contentWidth, paddingWidth, pad, maxHeight)
            request.update(wanted); request.invalidate()
            // Composition-time refusals survive until the grid publishes a successful measure.
            failure.invalidate()
            var child: Placeable? = null
            var warning: Placeable? = null
            var warningAttempted = false
            var problem: String? = null
            try {
                child = measurables.first().measure(Constraints(minWidth = ceil(paddingWidth).toInt(),
                    maxWidth = ceil(paddingWidth).toInt(), maxHeight = constraints.maxHeight))
                val result = measured[0]?.takeIf { it.request == wanted }
                    ?: throw UnsupportedFloatLayout("Principal table has no current measured body")
                failure.value?.let { throw UnsupportedFloatLayout(it) }
                if (!narrow && result.width != allocated)
                    throw UnsupportedFloatLayout("Wide principal grid differs from its natural allocation")
                val actualHeight = result.height + border.top + border.bottom
                val height = ceil(actualHeight).toInt()
                if (height !in 0..TablePixelLimit || height > constraints.maxHeight)
                    throw UnsupportedFloatLayout("Principal table border height exceeds native geometry")
                val box = RectF(0f, 0f, allocated.toFloat(), actualHeight)
                val paint = frame?.prepare(box)
                if (paint != null && (paint.table !== table || paint.borderBox != box ||
                    paint.paddingBox != RectF(border.left, border.top, allocated - border.right, actualHeight - border.bottom)))
                    throw UnsupportedFloatLayout("Principal table paint frame changed its measured box")
                message.update(null)
                warningAttempted = true
                warning = measurables.last().measure(Constraints.fixed(0, 0))
                // Selection receives the actual measured caption/grid before parent publication.
                if (onPlacement != null && paint?.preciseClip != null && paint.cornerClip == null)
                    throw UnsupportedFloatLayout("Principal rounded selection clip has no prepared source shape")
                scrollOwner.viewport = paddingWidth
                scrollOwner.extent = result.width + pad.left + pad.right
                scrollOwner.paddingLeft = pad.left
                scrollOwner.rtl = rtl
                scrollOwner.active = narrow
                val publicationScroll = scroll.value
                val publicationRevision = scrollOwner.measured()
                val placement = NativeTableBlockPlacement(box,
                    paint?.paddingBox ?: RectF(box), all.left + result.scrolling.alignment, all.top,
                    if (narrow) result.pan else 0f, result.width, result.gridHeight,
                    result.captionWidth, result.captionHeight, 0f, result.gridY,
                    allocated, height, scrollOwner.takeIf { narrow && result.scrolling.overflow > 0f },
                    scrollOwner::reveal, clipped = narrow, cornerClip = paint?.cornerClip,
                    semanticScrollClip = clip.takeIf { narrow })
                onPlacement?.invoke(placement)?.let { throw UnsupportedFloatLayout(it) }
                val completedLayout = layout(allocated, height) {
                    val left = floor(border.left).toInt(); val top = floor(border.top).toInt()
                    checkNotNull(child).placeWithLayer(left, top) {
                        translationX = border.left - left; translationY = border.top - top
                    }
                    checkNotNull(warning).place(0, 0)
                    scrollOwner.placed(publicationRevision, publicationScroll)
                }
                bound.publish(binding, table, allocated, height, allocated, scrolling = false)
                draw.publish(paint)
                geometryPublished = true
                return completedLayout
            } catch (error: UnsupportedFloatLayout) { problem = error.message }
              catch (error: IllegalArgumentException) { problem = error.message }
              catch (error: IllegalStateException) { problem = error.message }
            bound.refuse(binding); failure.update(problem ?: "Principal table layout is unavailable")
            message.update("Principal table layout unavailable. " + problem)
            if (!warningAttempted) warning = measurables.last().measure(
                Constraints(maxWidth = allocated, maxHeight = constraints.maxHeight))
            val warningHeight = warning?.measuredHeight ?: 0
            val height = nativeFallbackHeight(constraints, warningHeight.toLong() + (child?.measuredHeight ?: 0))
            retainedClip[0] = RectF(0f, 0f, allocated.toFloat(), height.toFloat())
            return layout(allocated, height) {
                warning?.place(0, 0)
                child?.place(0, warningHeight)
            }
            } finally {
                if (!geometryPublished) {
                    draw.publish(null); measured[0] = null; input?.refuse(binding)
                    scrollOwner.unavailable(); onUnavailable()
                }
            }
        }
    })
}
