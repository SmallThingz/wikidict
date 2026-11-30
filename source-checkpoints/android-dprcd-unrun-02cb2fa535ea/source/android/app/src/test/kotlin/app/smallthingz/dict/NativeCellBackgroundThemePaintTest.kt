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
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.ViewRootForTest
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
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

/** Synthetic production TableView composition, actual native canvas, no dictionaries or PNGs. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31], manifest = Config.NONE, qualifiers = "en-rUS-w480dp-h320dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@LooperMode(LooperMode.Mode.PAUSED)
class NativeCellBackgroundThemePaintTest {
    @Test fun sameOriginalTableRepaintsAndRecomputesTextWhenReaderThemeChanges() {
        var pausedBefore: Boolean? = null
        var ownedController: org.robolectric.android.controller.ActivityController<ComponentActivity>? = null
        var ownedBitmap: Bitmap? = null
        var primary: Throwable? = null
        try {
            pausedBefore = ShadowChoreographer.isPaused()
            ShadowChoreographer.setPaused(true)
            val controller = Robolectric.buildActivity(ComponentActivity::class.java).also { ownedController = it }
            val bitmap = Bitmap.createBitmap(480, 320, Bitmap.Config.ARGB_8888).also { ownedBitmap = it }
            val activity = controller.setup().visible().get()
            val dark = mutableStateOf(false)
            val cell = Cell(listOf(Span("text", "Paint")), false, 1, 1, background = "#ffffff",
                style = CellStyle(backgroundAlternates = CellBackgroundAlternates((3L shl 48) or (0xdd00aaL shl 24))))
            val control = Cell(listOf(Span("text", "Control")), false, 1, 1, background = "#34b879",
                style = CellStyle(backgroundAlternates = CellBackgroundAlternates((2L shl 48) or (0xff00ffL shl 24))))
            val table = Table(emptyList(), listOf(listOf(cell, control)))
            activity.setContent {
                // Keep MaterialTheme constant: this verifies the reader's own theme authority.
                MaterialTheme(colorScheme = lightColorScheme()) {
                    CompositionLocalProvider(LocalReaderDarkTheme provides dark.value) {
                        Box(Modifier.fillMaxSize().background(Color.Gray)) {
                            CompiledTableView(table, null) { error("No action selected") }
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
                decor.measure(View.MeasureSpec.makeMeasureSpec(480, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(320, View.MeasureSpec.EXACTLY))
                decor.layout(0, 0, 480, 320)
                bitmap.eraseColor(android.graphics.Color.TRANSPARENT)
                decor.draw(Canvas(bitmap))
                ShadowLooper.idleMainLooper()
                // Observe pixels from the same drained tree used for semantics below.
                decor.measure(View.MeasureSpec.makeMeasureSpec(480, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(320, View.MeasureSpec.EXACTLY))
                decor.layout(0, 0, 480, 320)
                bitmap.eraseColor(android.graphics.Color.TRANSPARENT)
                decor.draw(Canvas(bitmap))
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
            fun descendants(owner: SemanticsNode): List<SemanticsNode> = buildList {
                fun visit(value: SemanticsNode) {
                    check(size < 128); add(value); value.children.forEach(::visit)
                }
                visit(owner)
            }
            fun paintedPixels(node: SemanticsNode, color: Int): Int {
                val b = node.boundsInWindow
                val origin = IntArray(2).also(decor::getLocationInWindow)
                val left = ceil(b.left - origin[0]).toInt().coerceAtLeast(0)
                val right = floor(b.right - origin[0]).toInt().coerceAtMost(bitmap.width)
                val top = ceil(b.top - origin[1]).toInt().coerceAtLeast(0)
                val bottom = floor(b.bottom - origin[1]).toInt().coerceAtMost(bitmap.height)
                return (top until bottom).sumOf { y -> (left until right).count { x -> bitmap.getPixel(x, y) == color } }
            }
            fun textColors(node: SemanticsNode): List<Int> {
                val layouts = mutableListOf<TextLayoutResult>()
                if (node.config.getOrNull(SemanticsActions.GetTextLayoutResult)?.action?.invoke(layouts) != true)
                    return emptyList()
                return layouts.filter { it.layoutInput.text.text == "Paint" }.flatMap { layout ->
                    val input = layout.layoutInput
                    input.text.text.indices.map { index ->
                        var color = input.style.color
                        input.text.spanStyles.filter { index >= it.start && index < it.end }.forEach {
                            if (it.item.color != Color.Unspecified) color = it.item.color
                        }
                        color.toArgb()
                    }
                }
            }
            var sourceBounds: androidx.compose.ui.geometry.Rect? = null
            for (mode in listOf(false, true, false)) {
                dark.value = mode
                val background = if (mode) android.graphics.Color.BLACK else android.graphics.Color.WHITE
                val foreground = if (mode) android.graphics.Color.WHITE else android.graphics.Color.BLACK
                var observed = false
                repeat(80) {
                    if (!observed) {
                        frame()
                        val all = nodes()
                        val cells = all.filter { it.config.getOrNull(SemanticsProperties.TestTag) == "compiled-table-cell-root-0" }
                        val controls = all.filter { it.config.getOrNull(SemanticsProperties.TestTag) == "compiled-table-cell-root-1" }
                        val colors = cells.singleOrNull()?.let { owner -> descendants(owner).flatMap(::textColors) }.orEmpty()
                        if (cells.size == 1 && controls.size == 1 &&
                            paintedPixels(cells.single(), background) >= 16 &&
                            paintedPixels(controls.single(), 0xff34b879.toInt()) >= 16 &&
                            colors.size == 5 && colors.all { it == foreground }) {
                            val bounds = cells.single().boundsInWindow
                            sourceBounds?.let { assertEquals(it, bounds) }
                            sourceBounds = bounds
                            observed = true
                        }
                    }
                }
                assertTrue("Actual TableView paint and text did not settle for readerDarkTheme=$mode", observed)
                assertEquals("#ffffff", table.rows[0][0].background)
                assertEquals(0xdd00aa, table.rows[0][0].style!!.backgroundAlternates!!.print)
                assertSame(cell, table.rows[0][0])
            }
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
