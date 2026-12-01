package app.smallthingz.dict

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.RectF
import android.os.Looper
import android.view.Choreographer
import android.view.View
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.IntrinsicMeasurable
import androidx.compose.ui.layout.IntrinsicMeasureScope
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.Measurable
import androidx.compose.ui.layout.MeasurePolicy
import androidx.compose.ui.layout.MeasureResult
import androidx.compose.ui.layout.MeasureScope
import androidx.compose.ui.unit.Constraints
import java.util.concurrent.TimeUnit.MILLISECONDS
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

/** Constructed child controls around the production principal owner, not a mounted real Grid test. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31], manifest = Config.NONE, qualifiers = "en-rUS-w640dp-h360dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@LooperMode(LooperMode.Mode.PAUSED)
class NativePrincipalLateFailureRecoveryTest {
    private enum class Phase { Healthy, CaptionIntrinsic, CaptionMeasure, FramePrepare, Placement }
    private data class Completion(val ready: Boolean, val failure: String?)
    private data class Pass(val phase: Phase, val attempts: MutableMap<String, Int> = linkedMapOf(),
        val placed: MutableSet<String> = linkedSetOf(), var callback: Boolean = false,
        var unavailable: Boolean = false, var completion: Completion? = null,
        var completed: Boolean = false)

    private class Control {
        var phase = Phase.Healthy
        val passes = mutableListOf<Pass>()
        val trigger = NativeLayoutInput(Unit)
        val gridMeasure = NativeLayoutInput(Unit)
        val captionMeasure = NativeLayoutInput(Unit)
        var current: Pass? = null
        fun attempt(name: String) {
            if (current?.completed == true) {
                current = Pass(phase).also { passes += it }
            }
            val pass = checkNotNull(current)
            val count = (pass.attempts[name] ?: 0) + 1
            pass.attempts[name] = count
            check(count == 1) { "Attempted child measured twice in one owning measure: " + name }
        }
        fun observeCompletion(input: NativeTableMarginMeasureInput, failure: NativeLayoutInput<String?>,
            width: Int, height: Int) {
            // A child can start a rollover during measure or placement. Observe the active
            // record after that work returns, never the parent's earlier captured record.
            val pass = current ?: return
            if (!pass.completed) return
            val ready = try { input.ready(width, height); true }
                catch (_: UnsupportedFloatLayout) { false }
            pass.completion = Completion(ready, failure.value)
        }
    }

    private fun source(): Table {
        val zero = ContainerMargin.Length(StyleLength(StyleLengthUnit.Px, 0f))
        val margins = ContainerMargins(zero, ContainerMargin.Auto, zero, ContainerMargin.Auto)
        val policy = TablePrincipalViewport(639L, TableContainingDirection.Rtl, "test",
            TablePrincipalBox(TablePrincipalDisplay.Block, TablePrincipalWidth.FitContent,
                TablePrincipalMaxWidth.Containing100Percent, TablePrincipalOverflow.Auto,
                TablePrincipalOverflow.Auto, ContainerBoxSizing.BorderBox, margins),
            TablePrincipalBox(TablePrincipalDisplay.Table, TablePrincipalWidth.Auto,
                TablePrincipalMaxWidth.None, TablePrincipalOverflow.Visible,
                TablePrincipalOverflow.Visible, ContainerBoxSizing.BorderBox, margins))
        val px = StyleLength(StyleLengthUnit.Px, 6f)
        return Table(listOf(Span("text", "caption")), listOf(listOf(
            Cell(listOf(Span("text", "body")), false, 1, 1))), principalViewport = policy,
            style = TableStyle(background = "#00ff00", collapse = TableCollapse.Separate,
                border = StyleBorder.Solid(StyleLength(StyleLengthUnit.Px, 4f), "#ff0000"),
                padding = StyleEdges(px, px, px, px)))
    }

    @Composable
    private fun Child(name: String, control: Control, failure: NativeLayoutInput<String?>) {
        Layout(modifier = (if (name == "grid") control.gridMeasure.modifier else control.captionMeasure.modifier).drawBehind {
            drawRect(if (name == "grid") Color.Blue else Color.Yellow)
        }, content = {}, measurePolicy = object : MeasurePolicy {
            override fun IntrinsicMeasureScope.minIntrinsicWidth(measurables: List<IntrinsicMeasurable>, height: Int): Int {
                if (name == "caption" && control.phase == Phase.CaptionIntrinsic)
                    throw UnsupportedFloatLayout("caption-intrinsic-refusal")
                return if (name == "grid") 760 else 20
            }
            override fun IntrinsicMeasureScope.maxIntrinsicWidth(measurables: List<IntrinsicMeasurable>, height: Int) =
                minIntrinsicWidth(measurables, height)
            override fun MeasureScope.measure(measurables: List<Measurable>, constraints: Constraints): MeasureResult {
                control.attempt(name)
                if (name == "caption" && control.phase == Phase.CaptionMeasure)
                    throw UnsupportedFloatLayout("caption-measure-refusal")
                // This is the successful real Grid's documented ownership of clearing failure.
                // It deliberately runs after a refused caption intrinsic in the fallback case.
                if (name == "grid") failure.update(null)
                val pass = checkNotNull(control.current)
                return layout(if (name == "grid") 760 else constraints.maxWidth, if (name == "grid") 24 else 20) {
                    pass.placed += name
                }
            }
        })
    }

    @Test fun lateRefusalsRetainObtainedChildrenAndNeverPublishFallback() {
        val control = Control()
        val table = source()
        val policy = checkNotNull(table.principalViewport)
        val input = NativeTableMarginMeasureInput(table)
        val failure = NativeLayoutInput<String?>(null)
        val captionMinimum = NativeLayoutInput(0)
        val receipt = checkNotNull(NativeTablePrincipalMetrics.resolve(table,
            nativeTableRowProjection(table, 639.0), 639.0, 1f, 16f, false))
        val prepared = nativeTablePrincipalGrid(table, receipt, true, 1f, 16f, false, null, 0xff000000.toInt())
        val originalFrame = checkNotNull(prepared.frame)
        val frame = object : NativeTablePrincipalFrame by originalFrame {
            override fun prepare(borderBox: RectF): NativeTablePrincipalPaint {
                if (control.phase == Phase.FramePrepare)
                    throw UnsupportedFloatLayout("frame-prepare-refusal")
                return originalFrame.prepare(borderBox)
            }
        }
        var lastPlacement: NativeTableBlockPlacement? = null
        var pausedBefore: Boolean? = null
        var ownedController: org.robolectric.android.controller.ActivityController<ComponentActivity>? = null
        var bitmap: Bitmap? = null
        var primary: Throwable? = null
        try {
            pausedBefore = ShadowChoreographer.isPaused()
            ShadowChoreographer.setPaused(true)
            val controller = Robolectric.buildActivity(ComponentActivity::class.java).also { ownedController = it }
            val surface = Bitmap.createBitmap(640, 360, Bitmap.Config.ARGB_8888).also { bitmap = it }
            val activity = controller.setup().visible().get()
            activity.setContent {
                MaterialTheme(colorScheme = lightColorScheme()) {
                    CompositionLocalProvider(LocalNativeTableMarginMeasureInput provides input) {
                        Layout(modifier = control.trigger.modifier, content = {
                            TablePrincipalViewportBox(table, policy, 639f, frame, captionMinimum,
                                true, 6, failure, onPlacement = { placement ->
                                    checkNotNull(control.current).callback = true
                                    checkNotNull(control.current).completed = true
                                    // The prior successful publication is already refused, even in this callback.
                                    assertThrows(UnsupportedFloatLayout::class.java) {
                                        input.ready(placement.ownerWidth, placement.ownerHeight)
                                    }
                                    lastPlacement = placement
                                    if (control.phase == Phase.Placement) "placement-refusal" else null
                                }, onUnavailable = {
                                    checkNotNull(control.current).unavailable = true
                                    checkNotNull(control.current).completed = true
                                    lastPlacement = null
                                }) {
                                Child("caption", control, failure)
                                Child("grid", control, failure)
                            }
                        }, measurePolicy = object : MeasurePolicy {
                            override fun MeasureScope.measure(measurables: List<Measurable>, constraints: Constraints): MeasureResult {
                                val pass = Pass(control.phase)
                                control.current = pass
                                control.passes += pass
                                check(control.passes.size <= 240)
                                // Force both controlled child policies for this owning pass, even
                                // when Compose could otherwise reuse equal-constraint measurements.
                                control.gridMeasure.invalidate(); control.captionMeasure.invalidate()
                                input.begin(360, 360, 0)
                                val child = measurables.single().measure(Constraints(minWidth = 360, maxWidth = 360,
                                    maxHeight = constraints.maxHeight))
                                control.observeCompletion(input, failure, child.measuredWidth, child.measuredHeight)
                                return layout(640, child.height) {
                                    child.place(0, 0)
                                    control.observeCompletion(input, failure, child.measuredWidth, child.measuredHeight)
                                }
                            }
                        })
                    }
                }
            }
            val decor = activity.window.decorView
            var frames = 0
            var timestamp = -1L
            fun tick() {
                check(++frames <= 240)
                Snapshot.sendApplyNotifications()
                var called = false
                val callback = Choreographer.FrameCallback {
                    check(Looper.myLooper() === Looper.getMainLooper() && it > timestamp)
                    timestamp = it; called = true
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
                surface.eraseColor(android.graphics.Color.TRANSPARENT)
                decor.draw(Canvas(surface))
                ShadowLooper.idleMainLooper()
            }
            fun settle(phase: Phase): Pass {
                val from = control.passes.size
                control.phase = phase
                control.trigger.invalidate()
                var observed: Pass? = null
                repeat(30) { if (observed == null) {
                    tick()
                    // Only the newest fresh record may settle; an unobserved rollover
                    // cannot be a refusal, nor can an earlier completed pass replace it.
                    observed = control.passes.drop(from).lastOrNull()?.takeIf { pass ->
                        val completion = pass.completion
                        pass === control.current && pass.phase == phase && pass.completed && completion != null &&
                            (if (phase == Phase.Healthy) completion.ready else pass.unavailable && !completion.ready) &&
                            "grid" in pass.placed
                    }
                    // Match AbEditionActivityTest's yield before the next frame;
                    // keep every current-pass and refusal requirement above.
                    if (observed == null) Thread.sleep(10)
                } }
                return checkNotNull(observed) { "No current completed principal pass for " + phase }
            }
            // Complete attachment/binding work before opening an observed phase.
            // It can remeasure a child without rerunning this synthetic parent.
            tick()
            val first = settle(Phase.Healthy)
            val firstCompletion = checkNotNull(first.completion)
            assertTrue(firstCompletion.ready); assertNotNull(lastPlacement); assertNull(firstCompletion.failure)
            for (phase in listOf(Phase.CaptionIntrinsic, Phase.CaptionMeasure, Phase.FramePrepare, Phase.Placement)) {
                val refused = settle(phase)
                val refusalCompletion = checkNotNull(refused.completion)
                assertFalse(refusalCompletion.ready)
                assertTrue(refused.unavailable)
                assertNull(lastPlacement)
                assertEquals(1, refused.attempts["grid"])
                assertEquals(1, refused.attempts["caption"])
                assertTrue("grid" in refused.placed)
                if (phase == Phase.CaptionMeasure) assertFalse("caption" in refused.placed)
                else assertTrue("caption" in refused.placed)
                val expected = when (phase) {
                    Phase.CaptionIntrinsic -> "caption-intrinsic-refusal"
                    Phase.CaptionMeasure -> "caption-measure-refusal"
                    Phase.FramePrepare -> "frame-prepare-refusal"
                    Phase.Placement -> "placement-refusal"
                    else -> error("not a failure phase")
                }
                assertEquals(expected, refusalCompletion.failure)
                assertEquals(phase == Phase.Placement, refused.callback)
                // The obtained body still paints after the frame/publication refusal.
                var blue = 0
                for (y in 0 until surface.height) for (x in 0 until 360)
                    if (surface.getPixel(x, y) == android.graphics.Color.BLUE) blue++
                assertTrue("Retained body placeable was hidden", blue > 0)
                val recovered = settle(Phase.Healthy)
                val recoveryCompletion = checkNotNull(recovered.completion)
                assertTrue(recoveryCompletion.ready); assertFalse(recovered.unavailable)
                assertNull(recoveryCompletion.failure); assertNotNull(lastPlacement)
            }
            assertSame(policy, table.principalViewport)
            assertSame(table, originalFrame.table)
        } catch (error: Throwable) {
            primary = error
            throw error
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
            bitmap?.let { surface -> attempt { surface.recycle() } }
            pausedBefore?.let { paused -> attempt { ShadowChoreographer.setPaused(paused) } }
            if (primary == null) cleanup?.let { throw it }
        }
    }
}
