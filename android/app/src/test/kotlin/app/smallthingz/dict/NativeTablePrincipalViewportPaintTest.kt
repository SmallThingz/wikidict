package app.smallthingz.dict

import android.graphics.Bitmap
import android.graphics.Canvas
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
import androidx.compose.ui.text.TextLayoutResult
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

/** Production table route with a synthetic source, finite frames and one bitmap, no PNG. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31], manifest = Config.NONE, qualifiers = "en-rUS-w640dp-h360dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@LooperMode(LooperMode.Mode.PAUSED)
class NativeTablePrincipalViewportPaintTest {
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

    @Test fun productionPrincipalKeepsStationaryEdgesAndSwitchesToWideVisibleOverflow() {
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
            val viewport = mutableStateOf(639)
            val px = StyleLength(StyleLengthUnit.Px, 6f)
            val style = TableStyle(background = "#00ff00", collapse = TableCollapse.Separate,
                border = StyleBorder.Solid(StyleLength(StyleLengthUnit.Px, 4f), "#ff0000"),
                padding = StyleEdges(px, px, px, px))
            val bodyText = "W".repeat(140)
            val cell = Cell(listOf(Span("text", bodyText)), false, 1, 1, background = "#0000ff")
            val caption = listOf(Span("text", "Original caption"))
            val table = Table(caption, listOf(listOf(cell)), style = style,
                principalViewport = principalPolicy().copy(containingDirection = TableContainingDirection.Ltr))
            activity.setContent {
                MaterialTheme(colorScheme = lightColorScheme()) {
                    CompositionLocalProvider(LocalReaderDarkTheme provides false,
                        LocalTableDocumentViewportCssWidth provides viewport.value.toDouble(),
                        LocalLayoutDirection provides LayoutDirection.Ltr) {
                        Box(Modifier.fillMaxSize().background(Color.Gray)) {
                            Box(Modifier.width(360.dp)) {
                                CompiledTableView(table, null) { error("No action selected") }
                            }
                        }
                    }
                }
            }
            val decor = activity.window.decorView
            var stamp = -1L
            var frames = 0
            fun frame() {
                check(++frames <= 240) { "Finite synthetic frame bound exhausted" }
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
                    check(called) { "No progressing main Choreographer frame" }
                } finally { choreographer.removeFrameCallback(callback) }
                decor.measure(View.MeasureSpec.makeMeasureSpec(viewport.value, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(360, View.MeasureSpec.EXACTLY))
                decor.layout(0, 0, viewport.value, 360)
                bitmap.eraseColor(android.graphics.Color.TRANSPARENT)
                decor.draw(Canvas(bitmap))
                ShadowLooper.idleMainLooper()
            }
            fun nodes(): List<SemanticsNode> = buildList {
                fun node(value: SemanticsNode) {
                    check(size < 512)
                    add(value); value.children.forEach(::node)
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
                fun visit(node: SemanticsNode) {
                    check(size < 128); add(node); node.children.forEach(::visit)
                }
                visit(owner)
            }
            fun scrollers(owner: SemanticsNode) = descendants(owner).filter {
                it.config.getOrNull(SemanticsProperties.HorizontalScrollAxisRange) != null
            }
            fun body(owner: SemanticsNode): Pair<SemanticsNode, TextLayoutResult>? =
                descendants(owner).flatMap { node ->
                    val layouts = mutableListOf<TextLayoutResult>()
                    if (node.config.getOrNull(SemanticsActions.GetTextLayoutResult)?.action?.invoke(layouts) != true)
                        emptyList() else layouts.filter { it.layoutInput.text.text == bodyText }.map { node to it }
                }.singleOrNull()
            fun pixelAt(point: Pair<Int, Int>): Int {
                check(point.first in 0 until bitmap.width && point.second in 0 until bitmap.height)
                return bitmap.getPixel(point.first, point.second)
            }
            fun edgePoint(owner: SemanticsNode): Pair<Int, Int> {
                val b = owner.boundsInWindow
                val origin = IntArray(2).also(decor::getLocationInWindow)
                return floor(b.right - origin[0] - 2f).toInt() to ceil(b.top - origin[1] + 5f).toInt()
            }
            fun settle(label: String, predicate: (List<SemanticsNode>) -> Boolean): List<SemanticsNode> {
                var accepted: List<SemanticsNode>? = null
                repeat(80) { if (accepted == null) {
                    frame()
                    val all = nodes()
                    if (predicate(all)) accepted = all
                    // As in AbEditionActivityTest.eventually, allow asynchronous
                    // Compose work to enqueue the next main-loop delivery.
                    else Thread.sleep(10)
                } }
                return checkNotNull(accepted) { "Production principal did not settle: " + label }
            }
            val narrow = settle("narrow 639") { all ->
                val owner = principal(all)
                val scroll = owner?.let(::scrollers)?.singleOrNull()
                val text = owner?.let(::body)
                owner != null && owner.boundsInWindow.width in 350f..360f &&
                    pixelAt(edgePoint(owner)) == android.graphics.Color.RED &&
                    text != null && text.second.size.width > 400 &&
                    scroll?.config?.getOrNull(SemanticsProperties.HorizontalScrollAxisRange)?.maxValue?.invoke()?.let { it > 80f } == true
            }
            val originalOwner = checkNotNull(principal(narrow))
            val originalBounds = originalOwner.boundsInWindow
            val fixedEdge = edgePoint(originalOwner)
            val outside = (fixedEdge.first + 42) to fixedEdge.second
            assertEquals(android.graphics.Color.GRAY, pixelAt(outside))
            val originalBody = checkNotNull(body(originalOwner))
            val bodyStart = originalBody.first.positionInWindow
            val scroll = scrollers(originalOwner).single()
            val before = scroll.config[SemanticsProperties.HorizontalScrollAxisRange].value()
            val action = checkNotNull(scroll.config.getOrNull(SemanticsActions.ScrollBy)?.action)
            assertTrue(action(80f, 0f))
            settle("fixed border with moving original body") { all ->
                val owner = principal(all)
                val range = owner?.let(::scrollers)?.singleOrNull()?.config?.getOrNull(SemanticsProperties.HorizontalScrollAxisRange)
                val text = owner?.let(::body)
                owner != null && owner.boundsInWindow == originalBounds && range != null &&
                    range.value() > before + 1f && text != null &&
                    text.first.positionInWindow.x < bodyStart.x - 1f &&
                    text.first.positionInWindow.y == bodyStart.y &&
                    pixelAt(fixedEdge) == android.graphics.Color.RED &&
                    pixelAt(outside) == android.graphics.Color.GRAY
            }
            viewport.value = 640
            val wide = settle("wide body paints beyond its 360px containing box") { all ->
                val owner = principal(all)
                val text = owner?.let(::body)
                val cellNode = owner?.let(::descendants)?.singleOrNull {
                    it.config.getOrNull(SemanticsProperties.TestTag) == "compiled-table-cell-root/block-0-0"
                }
                val gridNode = owner?.let(::descendants)?.singleOrNull {
                    it.config.getOrNull(SemanticsProperties.TestTag) == "compiled-table-grid-root/block-0"
                }
                if (owner == null || text == null || cellNode == null || gridNode == null ||
                    scrollers(owner).isNotEmpty() || text.second.size.width <= 400) false
                else {
                    val origin = IntArray(2).also(decor::getLocationInWindow)
                    // Wide mode restores the caption above the styled grid. Probe
                    // the grid's six-pixel padding below its four-pixel border.
                    val paddingY = floor(gridNode.positionInWindow.y - origin[1] + 5f).toInt()
                    val wideOutside = outside.first to paddingY
                    if (pixelAt(wideOutside) != android.graphics.Color.GREEN) return@settle false
                    val top = ceil(cellNode.positionInWindow.y - origin[1]).toInt()
                    if (top < 0) false else {
                        val blue = (top until minOf(top + 20, bitmap.height)).sumOf { y ->
                            (400 until 430).count { x -> bitmap.getPixel(x, y) == android.graphics.Color.BLUE }
                        }
                        blue >= 8
                    }
                }
            }
            assertTrue(wide.any { node -> node.config.getOrNull(SemanticsProperties.Text)
                ?.any { it.text.contains("Original caption") } == true })
            assertSame(caption, table.caption)
            assertSame(style, table.style)
            assertSame(cell, table.rows.single().single())
        } catch (error: Throwable) {
            primary = error
            throw error
        } finally {
            var cleanup: Throwable? = null
            fun attempt(action: () -> Unit) {
                try { action() } catch (error: Throwable) {
                    val original = primary
                    val earlier = cleanup
                    if (original != null) original.addSuppressed(error)
                    else if (earlier != null) earlier.addSuppressed(error)
                    else cleanup = error
                }
            }
            ownedController?.let { controller ->
                attempt { controller.pause() }
                attempt { controller.stop() }
                attempt { controller.destroy() }
            }
            attempt { ShadowLooper.idleMainLooper() }
            ownedBitmap?.let { bitmap -> attempt { bitmap.recycle() } }
            pausedBefore?.let { paused -> attempt { ShadowChoreographer.setPaused(paused) } }
            if (primary == null) cleanup?.let { throw it }
        }
    }
}
