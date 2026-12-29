package app.smallthingz.dict

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.RectF
import android.os.SystemClock
import android.view.InputDevice
import android.view.MotionEvent
import android.view.ViewConfiguration
import android.view.accessibility.AccessibilityManager
import android.os.Looper
import android.view.Choreographer
import android.view.View
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.width
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.ViewRootForTest
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import java.util.concurrent.TimeUnit.MILLISECONDS
import kotlin.math.ceil
import kotlin.math.floor
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.annotation.LooperMode
import org.robolectric.shadows.ShadowChoreographer
import org.robolectric.shadows.ShadowLooper

/** Actual rich Figure caption route with current native node/range/caret geometry and dispatched hits.
 * Logical carets remain unclipped; source action bounds and selection ranges obey the padding clip. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31], manifest = Config.NONE, qualifiers = "en-rUS-w640dp-h360dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@LooperMode(LooperMode.Mode.PAUSED)
class NativeRtlFigureCaptionRecoveryTest {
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


    @Test fun rtlRichCaptionCrossesClipAndRestoresFreshWidePlacementAndHits() {
        var pausedBefore: Boolean? = null
        var ownedController: org.robolectric.android.controller.ActivityController<ComponentActivity>? = null
        var ownedBitmap: Bitmap? = null
        var primary: Throwable? = null
        try {
            pausedBefore = ShadowChoreographer.isPaused()
            ShadowChoreographer.setPaused(true)
            val controller = Robolectric.buildActivity(ComponentActivity::class.java).also { ownedController = it }
            val bitmap = Bitmap.createBitmap(640, 360, Bitmap.Config.ARGB_8888).also { ownedBitmap = it }
            val activity = controller.setup().visible().get()
            val viewport = mutableStateOf(640)
            val padding = StyleLength(StyleLengthUnit.Px, 6f)
            val tableStyle = TableStyle(background = "#00ff00", collapse = TableCollapse.Separate,
                border = StyleBorder.Solid(StyleLength(StyleLengthUnit.Px, 4f), "#ff0000"),
                padding = StyleEdges(padding, padding, padding, padding))
            val link = Span("link", "LINK", target = "RecoveryLink", targetFragment = "original",
                foreground = "#000000", background = "#ff00ff")
            val spans = listOf(Span("text", "W".repeat(5)), link, Span("text", "W".repeat(30)))
            val cell = Cell(spans, false, 1, 1, background = "#0000ff")
            val caption = listOf(Span("text", "Original caption"))
            val table = Table(caption, listOf(listOf(cell)), style = tableStyle, principalViewport = principalPolicy())
            val captionBlocks = listOf(Block("table", 0, emptyList(), table = table))
            val zero = StyleLength(StyleLengthUnit.Px, 0f)
            val noEdges = StyleEdges(zero, zero, zero, zero)
            val figure = Figure(
                content = FigureContent.Missing(Span("text", "Figure source"),
                    StyleLength(StyleLengthUnit.Px, 360f), StyleLength(StyleLengthUnit.Px, 16f)),
                format = FigureFormat.Framed, placement = FigurePlacement.None, clear = FigureClear.None,
                margins = StyleEdges(zero, StyleLength(StyleLengthUnit.Px, 40f), zero,
                    StyleLength(StyleLengthUnit.Px, 240f)), imageInsets = noEdges, captionPadding = noEdges,
                captionFontScale = 1f, captionLineHeight = StyleLength(StyleLengthUnit.Px, 20f),
                frameBackground = FigureColor.Transparent, frameBorder = FigureBorder.None,
                imageBackground = FigureColor.Transparent, imageBorder = FigureBorder.None,
                captionForeground = FigureColor.Rgb("#000000"), captionBackground = FigureColor.Transparent,
                captionBlocks = captionBlocks)
            val block = Block("paragraph", 0, emptyList(), figure = figure)
            val clicked = mutableListOf<EntryLink>()
            activity.setContent {
                MaterialTheme(colorScheme = lightColorScheme()) {
                    CompositionLocalProvider(LocalReaderDarkTheme provides false,
                        LocalTableDocumentViewportCssWidth provides viewport.value.toDouble(),
                        LocalLayoutDirection provides LayoutDirection.Ltr) {
                        Box(Modifier.fillMaxSize().background(Color.Gray)) {
                            // The document owner covers wide overflow; authored Figure margins leave
                            // a 360px caption container with visible space on its physical left.
                            NativeFloatBlockContext(listOf(block), { clicked += it }, "rtl-figure-recovery",
                                Modifier.width(640.dp), false, "root", 0f, false)
                        }
                    }
                }
            }
            val decor = activity.window.decorView
            var stamp = -1L
            var frames = 0
            fun frame() {
                check(++frames <= 320) { "Finite rich-caption frame bound exhausted" }
                Snapshot.sendApplyNotifications()
                var called = false
                val callback = Choreographer.FrameCallback {
                    check(Looper.myLooper() === Looper.getMainLooper() && it > stamp)
                    stamp = it; called = true
                }
                val choreographer = Choreographer.getInstance()
                choreographer.postFrameCallback(callback)
                try {
                    repeat(4) { if (!called) ShadowLooper.idleMainLooper(16, MILLISECONDS) }
                    check(called)
                } finally { choreographer.removeFrameCallback(callback) }
                decor.measure(View.MeasureSpec.makeMeasureSpec(640, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(360, View.MeasureSpec.EXACTLY))
                decor.layout(0, 0, 640, 360)
                bitmap.eraseColor(android.graphics.Color.TRANSPARENT)
                decor.draw(Canvas(bitmap))
                ShadowLooper.idleMainLooper()
            }
            fun nodes(): List<SemanticsNode> = buildList {
                fun node(value: SemanticsNode) {
                    check(size < 1024); add(value); value.children.forEach(::node)
                }
                fun view(value: View) {
                    if (value is ViewRootForTest) node(value.semanticsOwner.unmergedRootSemanticsNode)
                    else if (value is ViewGroup) for (i in 0 until value.childCount) view(value.getChildAt(i))
                }
                view(decor)
            }
            fun principal(all: List<SemanticsNode>) = all.singleOrNull {
                it.config.getOrNull(SemanticsProperties.TestTag) == "compiled-table-principal"
            }
            fun descendants(owner: SemanticsNode): List<SemanticsNode> = buildList {
                fun visit(node: SemanticsNode) { check(size < 256); add(node); node.children.forEach(::visit) }
                visit(owner)
            }
            fun cellNode(owner: SemanticsNode) = descendants(owner).singleOrNull {
                it.config.getOrNull(SemanticsProperties.TestTag) == "compiled-table-cell-figure-caption-0"
            }
            fun scrollers(owner: SemanticsNode) = descendants(owner).filter {
                it.config.getOrNull(SemanticsProperties.HorizontalScrollAxisRange) != null
            }
            fun magentaBounds(): RectF? {
                var left = bitmap.width; var top = bitmap.height; var right = -1; var bottom = -1
                for (y in 0 until bitmap.height) for (x in 0 until bitmap.width) {
                    if (bitmap.getPixel(x, y) == android.graphics.Color.MAGENTA) {
                        left = minOf(left, x); top = minOf(top, y)
                        right = maxOf(right, x); bottom = maxOf(bottom, y)
                    }
                }
                if (right < left) return null
                val origin = IntArray(2).also(decor::getLocationInWindow)
                return RectF(left + origin[0].toFloat(), top + origin[1].toFloat(),
                    right + 1f + origin[0], bottom + 1f + origin[1])
            }
            fun pixel(x: Float, y: Float): Int {
                val origin = IntArray(2).also(decor::getLocationInWindow)
                val px = floor(x - origin[0]).toInt(); val py = floor(y - origin[1]).toInt()
                check(px in 0 until bitmap.width && py in 0 until bitmap.height)
                return bitmap.getPixel(px, py)
            }
            fun settle(label: String, predicate: (List<SemanticsNode>) -> Boolean): List<SemanticsNode> {
                var accepted: List<SemanticsNode>? = null
                repeat(48) { if (accepted == null) {
                    frame()
                    val all = nodes()
                    if (predicate(all)) accepted = all
                    // Match AbEditionActivityTest's yield between unsuccessful
                    // observations; a probe callback alone is not a settled frame.
                    else Thread.sleep(10)
                } }
                return checkNotNull(accepted) { "Rich caption did not settle: " + label }
            }
            data class MeasuredLink(val view: NativeFloatTextView, val geometry: FloatTextGeometry,
                val node: FloatInteractionNode, val x: Float, val y: Float) {
                fun window(rect: RectF) = RectF(rect).apply { offset(x, y) }
                fun localX(windowX: Float) = windowX - x
                fun localY(windowY: Float) = windowY - y
                fun ranges() = geometry.rectsForRange(node.start, node.end).map(::window)
                fun bounds() = node.bounds.map(::window)
                fun carets() = (node.start..node.end).map { offset ->
                    window(geometry.caretRect(NativeTextCaret(offset,
                        if (offset == node.end) NativeTextAffinity.Upstream else NativeTextAffinity.Downstream)))
                }
                fun characters() = geometry.characterRects(node.start, node.end - node.start).map { it?.let(::window) }
                fun clip() = geometry.clipForOffset(NativeTextCaret(node.start))?.let(::window)
            }
            fun measuredLink(): MeasuredLink? {
                val found = mutableListOf<MeasuredLink>()
                var visited = 0
                fun visit(view: View) {
                    check(++visited <= 1024)
                    if (view is NativeFloatTextView) {
                        val geometry = view.currentMeasuredGeometry
                        if (geometry != null && geometry.text.contains("Original caption")) {
                            val node = geometry.nodes.singleOrNull {
                                it.kind == FloatInteractionKind.LINK && it.label?.toString() == "LINK" &&
                                    geometry.text.subSequence(it.start, it.end).toString() == "LINK"
                            }
                            if (node != null) {
                                val at = IntArray(2).also(view::getLocationInWindow)
                                found += MeasuredLink(view, geometry, node,
                                    at[0] + view.paddingLeft.toFloat(), at[1] + view.paddingTop.toFloat())
                            }
                        }
                    }
                    if (view is ViewGroup) for (i in 0 until view.childCount) visit(view.getChildAt(i))
                }
                visit(decor)
                val longest = found.maxOfOrNull { it.geometry.text.length } ?: return null
                return found.filter { it.geometry.text.length == longest }.singleOrNull()
            }
            fun assertRect(expected: RectF, actual: RectF) {
                assertEquals(expected.left, actual.left, .5f)
                assertEquals(expected.top, actual.top, .5f)
                assertEquals(expected.right, actual.right, .5f)
                assertEquals(expected.bottom, actual.bottom, .5f)
            }
            fun assertRects(expected: List<RectF>, actual: List<RectF>) {
                assertEquals(expected.size, actual.size)
                expected.zip(actual).forEach { (a, b) -> assertRect(a, b) }
            }
            fun tap(x: Float, y: Float) {
                val origin = IntArray(2).also(decor::getLocationInWindow)
                // These are independent taps, not a double-tap gesture across
                // the adjacent inside/outside clip probes.
                ShadowLooper.idleMainLooper(ViewConfiguration.getDoubleTapTimeout().toLong() + 1, MILLISECONDS)
                val downTime = SystemClock.uptimeMillis()
                for (action in listOf(MotionEvent.ACTION_DOWN, MotionEvent.ACTION_UP)) {
                    val event = MotionEvent.obtain(downTime, SystemClock.uptimeMillis(), action,
                        x - origin[0], y - origin[1], 0)
                    try {
                        event.source = InputDevice.SOURCE_TOUCHSCREEN
                        assertTrue(decor.dispatchTouchEvent(event))
                    } finally { event.recycle() }
                    ShadowLooper.idleMainLooper(16, MILLISECONDS)
                }
            }
            val fresh = settle("fresh wide 640") { all ->
                val owner = principal(all)
                owner != null && scrollers(owner).isEmpty() && cellNode(owner) != null &&
                    magentaBounds()?.let { it.width() > 8f && it.height() > 4f && it.left > 0f && it.right < 240f } == true &&
                    measuredLink()?.let { it.bounds().isNotEmpty() && it.ranges().isNotEmpty() && it.clip() == null } == true
            }
            val freshOwner = checkNotNull(principal(fresh))
            val freshCell = checkNotNull(cellNode(freshOwner))
            val freshCellPosition = freshCell.positionInWindow
            val freshOwnerPosition = freshOwner.positionInWindow
            val freshLink = checkNotNull(magentaBounds())
            val freshMeasured = checkNotNull(measuredLink())
            val sourceText = freshMeasured.geometry.text.toString()
            val sourceId = freshMeasured.node.id
            val sourceStart = freshMeasured.node.start
            val sourceEnd = freshMeasured.node.end
            val freshBounds = freshMeasured.bounds()
            val freshRanges = freshMeasured.ranges()
            val freshCarets = freshMeasured.carets()
            val freshCharacters = freshMeasured.characters()
            assertEquals(4, sourceEnd - sourceStart)
            assertEquals(4, freshCharacters.size)
            assertTrue(freshCharacters.all { it != null && !it.isEmpty })
            assertTrue(freshBounds.any { it.contains(freshLink.centerX(), freshLink.centerY()) })
            assertTrue(freshRanges.any { it.contains(freshLink.centerX(), freshLink.centerY()) })
            fun assertSource(current: MeasuredLink) {
                assertEquals(sourceText, current.geometry.text.toString())
                assertEquals(sourceId, current.node.id)
                assertEquals(sourceStart, current.node.start)
                assertEquals(sourceEnd, current.node.end)
                assertEquals("LINK", current.node.label?.toString())
                assertEquals("LINK", current.geometry.text.subSequence(current.node.start, current.node.end).toString())
                assertNotNull(current.node.onClick)
            }
            val expectedAction = EntryLink("RecoveryLink", "original")
            tap(freshLink.centerX(), freshLink.centerY())
            assertEquals(listOf(expectedAction), clicked)
            clicked.clear()

            viewport.value = 639
            val narrow = settle("RTL narrow 639") { all ->
                val owner = principal(all)
                val range = owner?.let(::scrollers)?.singleOrNull()?.config?.getOrNull(SemanticsProperties.HorizontalScrollAxisRange)
                owner != null && cellNode(owner) != null && owner.boundsInWindow.width in 350f..360f &&
                    owner.boundsInWindow.left in 239f..241f &&
                    range != null && range.maxValue() > 100f && measuredLink()?.clip() != null &&
                    pixel(owner.boundsInWindow.left + 2f, owner.boundsInWindow.top + 5f) == android.graphics.Color.RED
            }
            val narrowOwner = checkNotNull(principal(narrow))
            val stationary = narrowOwner.boundsInWindow
            // Independent authored border width, not the selection geometry's reported clip.
            val paddingBox = RectF(stationary.left + 4f, stationary.top + 4f,
                stationary.right - 4f, stationary.bottom - 4f)
            fun logicalLink(owner: SemanticsNode): RectF {
                val at = checkNotNull(cellNode(owner)).positionInWindow
                return RectF(freshLink).apply {
                    offset(at.x - freshCellPosition.x, at.y - freshCellPosition.y)
                }
            }
            val initialMeasured = checkNotNull(measuredLink())
            assertSource(initialMeasured)
            assertRect(paddingBox, checkNotNull(initialMeasured.clip()))
            val initialLogical = logicalLink(narrowOwner)
            assertTrue("Fixture must begin with the source link left of the RTL viewport", initialLogical.right < paddingBox.left)
            val targetDelta = paddingBox.left - initialLogical.centerX()
            val scrolling = scrollers(narrowOwner).single()
            val before = scrolling.config[SemanticsProperties.HorizontalScrollAxisRange].value()
            assertTrue(checkNotNull(scrolling.config.getOrNull(SemanticsActions.ScrollBy)?.action)(targetDelta, 0f))
            val crossed = settle("LINK actually crosses the left padding edge") { all ->
                val owner = principal(all)
                if (owner == null || cellNode(owner) == null || owner.boundsInWindow != stationary) false
                else {
                    val logical = logicalLink(owner)
                    val range = scrollers(owner).singleOrNull()?.config?.getOrNull(SemanticsProperties.HorizontalScrollAxisRange)
                    val measured = measuredLink()
                    val carets = measured?.carets()
                    range != null && range.value() > before + 1f && carets != null &&
                        kotlin.math.abs(carets.first().left - logical.left) <= 1f &&
                        kotlin.math.abs(carets.last().left - logical.right) <= 1f &&
                        logical.left < paddingBox.left - 3f && logical.right > paddingBox.left + 3f &&
                        logical.centerY() > paddingBox.top && logical.centerY() < paddingBox.bottom &&
                        pixel(stationary.left + 2f, stationary.top + 5f) == android.graphics.Color.RED &&
                        magentaBounds()?.let { it.left >= paddingBox.left - 1f } == true
                }
            }
            val crossing = logicalLink(checkNotNull(principal(crossed)))
            val current = checkNotNull(measuredLink())
            assertSource(current)
            assertRect(paddingBox, checkNotNull(current.clip()))
            val logicalCarets = current.carets()
            assertTrue("Logical leading caret must cross the real padding edge",
                logicalCarets.first().left < paddingBox.left - 3f)
            assertTrue("Logical trailing caret must remain inside",
                logicalCarets.last().left > paddingBox.left + 3f)
            val logicalAction = RectF(logicalCarets.first().left, logicalCarets.first().top,
                logicalCarets.last().left, logicalCarets.last().bottom)
            val currentBounds = current.bounds()
            val currentRanges = current.ranges()
            val currentCharacters = current.characters()
            assertTrue(currentBounds.isNotEmpty()); assertTrue(currentRanges.isNotEmpty())
            assertEquals(sourceEnd - sourceStart, currentCharacters.size)
            assertTrue(currentCharacters.any { it == null })
            for (rect in currentBounds + currentRanges + currentCharacters.filterNotNull()) {
                assertTrue(rect.left >= paddingBox.left - .5f && rect.right <= paddingBox.right + .5f)
                assertTrue(rect.top >= paddingBox.top - .5f && rect.bottom <= paddingBox.bottom + .5f)
            }
            val insideX = paddingBox.left + 2f
            val outsideX = paddingBox.left - 2f
            assertTrue(crossing.contains(insideX, crossing.centerY()))
            assertTrue(crossing.contains(outsideX, crossing.centerY()))
            assertFalse(paddingBox.contains(outsideX, crossing.centerY()))
            assertTrue(paddingBox.contains(insideX, crossing.centerY()))
            assertTrue(logicalAction.contains(outsideX, crossing.centerY()))
            assertTrue(logicalAction.contains(insideX, crossing.centerY()))
            val localInsideX = current.localX(insideX)
            val localOutsideX = current.localX(outsideX)
            val localY = current.localY(crossing.centerY())
            assertFalse(current.node.contains(localOutsideX, localY))
            assertNull(current.geometry.interactionNodeAt(localOutsideX, localY))
            assertFalse(currentRanges.any { it.contains(outsideX, crossing.centerY()) })
            assertFalse(currentCharacters.filterNotNull().any { it.contains(outsideX, crossing.centerY()) })
            assertTrue(current.node.contains(localInsideX, localY))
            assertEquals(sourceId, checkNotNull(current.geometry.interactionNodeAt(localInsideX, localY)).id)
            assertTrue(currentRanges.any { it.contains(insideX, crossing.centerY()) })
            assertTrue(currentCharacters.filterNotNull().any { it.contains(insideX, crossing.centerY()) })
            assertTrue(current.geometry.caretAt(localInsideX, localY).offset in sourceStart..sourceEnd)
            // A non-link tap may place a caret. Disabled accessibility must not
            // turn that ordinary selection into an event-delivery exception.
            assertFalse(activity.getSystemService(AccessibilityManager::class.java).isEnabled)
            tap(outsideX, crossing.centerY())
            assertTrue("Clipped source LINK must not activate through the border", clicked.isEmpty())
            tap(insideX, crossing.centerY())
            assertEquals(listOf(expectedAction), clicked)
            clicked.clear()

            viewport.value = 640
            val restored = settle("wide geometry and hit target match the fresh baseline") { all ->
                val owner = principal(all)
                val cellNow = owner?.let(::cellNode)
                owner != null && cellNow != null && scrollers(owner).isEmpty() &&
                    owner.positionInWindow == freshOwnerPosition &&
                    cellNow.positionInWindow == freshCellPosition && magentaBounds() == freshLink &&
                    measuredLink()?.let { it.clip() == null } == true
            }
            assertTrue(scrollers(checkNotNull(principal(restored))).isEmpty())
            assertTrue("Wide action lies beyond the former narrow clip", freshLink.right < paddingBox.left)
            val restoredMeasured = checkNotNull(measuredLink())
            assertSource(restoredMeasured)
            assertNull(restoredMeasured.clip())
            assertNull(restoredMeasured.geometry.preciseClipForOffset(sourceStart))
            assertRects(freshBounds, restoredMeasured.bounds())
            assertRects(freshRanges, restoredMeasured.ranges())
            assertRects(freshCarets, restoredMeasured.carets())
            val restoredCharacters = restoredMeasured.characters()
            assertEquals(freshCharacters.size, restoredCharacters.size)
            freshCharacters.zip(restoredCharacters).forEach { (a, b) ->
                assertEquals(a == null, b == null)
                if (a != null) assertRect(a, checkNotNull(b))
            }
            val wideX = restoredMeasured.localX(freshLink.centerX())
            val wideY = restoredMeasured.localY(freshLink.centerY())
            assertTrue(restoredMeasured.node.contains(wideX, wideY))
            assertEquals(sourceId, checkNotNull(restoredMeasured.geometry.interactionNodeAt(wideX, wideY)).id)
            assertTrue(restoredMeasured.ranges().any { it.contains(freshLink.centerX(), freshLink.centerY()) })
            assertNull(restoredMeasured.geometry.horizontalScrollTargetAt(wideX, wideY))
            tap(freshLink.centerX(), freshLink.centerY())
            assertEquals(listOf(expectedAction), clicked)
            assertSame(captionBlocks, figure.captionBlocks)
            assertSame(table, figure.captionBlocks!!.single().table)
            assertSame(cell, table.rows.single().single())
            assertSame(spans, cell.spans)
            assertSame(link, cell.spans[1])
            assertEquals("LINK", link.text)
            assertSame(tableStyle, table.style)
            assertSame(caption, table.caption)
        } catch (error: Throwable) {
            primary = error; throw error
        } finally {
            var cleanup: Throwable? = null
            fun attempt(action: () -> Unit) {
                try { action() } catch (error: Throwable) {
                    val original = primary; val earlier = cleanup
                    if (original != null) original.addSuppressed(error)
                    else if (earlier != null) earlier.addSuppressed(error)
                    else cleanup = error
                }
            }
            ownedController?.let { controller ->
                attempt { controller.pause() }; attempt { controller.stop() }; attempt { controller.destroy() }
            }
            attempt { ShadowLooper.idleMainLooper() }
            ownedBitmap?.let { bitmap -> attempt { bitmap.recycle() } }
            pausedBefore?.let { paused -> attempt { ShadowChoreographer.setPaused(paused) } }
            if (primary == null) cleanup?.let { throw it }
        }
    }
}
