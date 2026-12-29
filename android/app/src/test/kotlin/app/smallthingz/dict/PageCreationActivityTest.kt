package app.smallthingz.dict

import android.graphics.Bitmap
import android.graphics.Canvas
import android.os.SystemClock
import android.view.Choreographer
import android.view.InputDevice
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.platform.ViewRootForTest
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.style.ResolvedTextDirection
import androidx.compose.ui.unit.IntSize
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RuntimeEnvironment
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.annotation.LooperMode
import org.robolectric.shadows.ShadowChoreographer
import org.robolectric.shadows.ShadowLooper
import java.security.MessageDigest
import java.util.concurrent.TimeUnit.MILLISECONDS

/** Independent shared-wire fixtures; actual EntryView, field state, paint and URI dispatch. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31], qualifiers = "en-rUS-w320dp-h1200dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@LooperMode(LooperMode.Mode.PAUSED)
class PageCreationActivityTest {
    private data class Case(val file: String, val edition: String, val title: String,
        val button: String, val sha: String, val cell: Boolean = false)
    private val cases = listOf(
        Case("ti-home", "tiwiktionary", "መበገሲ ገጽ", "ገጽ ፍጠር",
            "84bc6cee88a15588a3570d582f02ca8511877d610b1d523673d1244e34c21d61"),
        Case("dv-future", "dvwiktionary", "Future Main Page", "މަޒުމޫނެއް ފައްޓަވާ",
            "57f72f296335a22a7ce32fad874d517ba1aefd4d6e9a2ee1db017d8ac3c6a7fa"),
        Case("dv-cell", "dvwiktionary", "Old Main Page", "މަޒުމޫނެއް ފައްޓަވާ",
            "a6258a39749a23f21c19808c7478a1c51283a39b3597dfe9e82a2d568d87d4c9", true))
    private fun entry(case: Case): Entry {
        val bytes = javaClass.getResourceAsStream("/inputbox-create/${case.file}.dpr")!!.use { it.readBytes() }
        val hash = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it.toInt() and 255) }
        assertEquals("Independent JS fixture bytes", case.sha, hash)
        return BlobDecoder.decode(bytes, case.title, "language", "Forms", case.edition.removeSuffix("wiktionary"), case.edition)
    }
    private fun span(entry: Entry, cell: Boolean): Span {
        val block = entry.sections.single().blocks.single()
        return if (cell) block.table!!.rows.single().single().spans.single() else block.spans.single()
    }

    @Test fun decodedFormsRetainParagraphCellPaintAndTypedGetActions() {
        for (case in cases) {
            val source = entry(case)
            val run = span(source, case.cell)
            assertNotNull(run.inputBoxCreate)
            assertTrue(listOf(run).hasCompiledInlineContent())
            assertEquals(listOf(run), compactSpans(listOf(run)))
            assertTrue(paragraphHasContent(Block("paragraph", 0, listOf(run))))
            assertEquals(listOf(run), ordinaryInlineDisplaySpans(Block("paragraph", 0, listOf(run))))
            for (theme in listOf("light", "dark")) for (width in listOf(320, 640))
                inspect(case, source, theme, width)
        }
    }

    private fun inspect(case: Case, entry: Entry, theme: String, width: Int) {
        val sourceBefore = entry.toString()
        val previousQualifiers = RuntimeEnvironment.getQualifiers()
        RuntimeEnvironment.setQualifiers("en-rUS-w${width}dp-h1200dp-mdpi")
        val paused = ShadowChoreographer.isPaused()
        ShadowChoreographer.setPaused(true)
        val controller = Robolectric.buildActivity(ComponentActivity::class.java)
        val external = mutableListOf<String>()
        val internal = mutableListOf<EntryLink>()
        var window = IntSize.Zero
        var density = 0f
        val surface = Bitmap.createBitmap(width, 1200, Bitmap.Config.ARGB_8888)
        try {
            val activity = controller.setup().visible().get()
            activity.window.setLayout(width, 1200)
            activity.setContent {
                DictTheme(theme) {
                    val currentWindow = LocalWindowInfo.current.containerSize
                    val currentDensity = LocalDensity.current.density
                    SideEffect { window = currentWindow; density = currentDensity }
                    CompositionLocalProvider(LocalUriHandler provides object : UriHandler {
                        override fun openUri(uri: String) { external += uri }
                    }) {
                        EntryView(entry, false, {}, onLink = { internal += it }, settings = AppSettings(
                            collapsePronunciation = false, collapseEtymology = false, collapseOtherSections = false,
                            collapseDetails = false, allowAudio = false, allowImages = false))
                    }
                }
            }
            val decor = activity.window.decorView
            fun nodes(): List<SemanticsNode> = buildList {
                fun semantic(node: SemanticsNode) { add(node); node.children.forEach(::semantic) }
                fun visit(view: View) {
                    if (view is ViewRootForTest) semantic(view.semanticsOwner.unmergedRootSemanticsNode)
                    if (view is ViewGroup) for (i in 0 until view.childCount) visit(view.getChildAt(i))
                }
                visit(decor)
            }
            fun frames(count: Int = 12) {
                repeat(count) {
                    Snapshot.sendApplyNotifications()
                    var delivered = false
                    val callback = Choreographer.FrameCallback { delivered = true }
                    val choreographer = Choreographer.getInstance()
                    choreographer.postFrameCallback(callback)
                    try {
                        repeat(4) { if (!delivered) ShadowLooper.idleMainLooper(16, MILLISECONDS) }
                        check(delivered) { "Frame was not delivered" }
                    } finally { choreographer.removeFrameCallback(callback) }
                    decor.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                        View.MeasureSpec.makeMeasureSpec(1200, View.MeasureSpec.EXACTLY))
                    decor.layout(0, 0, width, 1200)
                    surface.eraseColor(android.graphics.Color.TRANSPARENT)
                    decor.draw(Canvas(surface))
                    ShadowLooper.idleMainLooper()
                    Thread.sleep(5)
                }
            }
            fun tagged(tag: String) = nodes().single { it.config.getOrNull(SemanticsProperties.TestTag) == tag }
            fun editable() = nodes().single { it.config.getOrNull(SemanticsActions.SetText) != null }
            fun tap(node: SemanticsNode) {
                val roots = mutableListOf<View>()
                fun visit(view: View) {
                    if (view is ViewRootForTest) roots += view
                    if (view is ViewGroup) for (i in 0 until view.childCount) visit(view.getChildAt(i))
                }
                visit(decor)
                val root = roots.single()
                val point = node.boundsInRoot.center
                assertTrue("Button lies in painted viewport", point.x >= 0 && point.x < width && point.y >= 0 && point.y < 1200)
                val down = SystemClock.uptimeMillis()
                for ((action, at) in listOf(MotionEvent.ACTION_DOWN to down, MotionEvent.ACTION_UP to down + 16)) {
                    val event = MotionEvent.obtain(down, at, action, point.x, point.y, 0)
                    event.source = InputDevice.SOURCE_TOUCHSCREEN
                    try { root.dispatchTouchEvent(event) } finally { event.recycle() }
                }
            }
            frames()
            assertEquals("Actual LocalWindowInfo width", width, window.width)
            assertEquals(1f, density, 0f)
            val form = tagged("compiled-page-creation-form")
            val field = tagged("compiled-page-creation-title")
            val button = tagged("compiled-page-creation-submit")
            assertTrue(form.boundsInRoot.width > 0 && form.boundsInRoot.height > 0)
            assertTrue(field.boundsInRoot.width > 0 && field.boundsInRoot.width <= width)
            assertTrue(nodes().any { case.button in it.config.getOrNull(SemanticsProperties.ContentDescription).orEmpty() })
            assertTrue(nodes().flatMap { it.config.getOrNull(SemanticsProperties.Text).orEmpty() }.any { it.text == case.button })
            assertTrue(button.config.getOrNull(SemanticsProperties.Disabled) != null)
            tap(button); frames(4)
            assertTrue(external.isEmpty())
            assertEquals(true, editable().config.getOrNull(SemanticsActions.RequestFocus)?.action?.invoke())
            frames(4)
            val emptyPaint = IntArray(width * 1200)
            surface.getPixels(emptyPaint, 0, width, 0, 0, width, 1200)
            val title = "A&B / ?# መርሓባ"
            assertEquals(true, editable().config[SemanticsActions.SetText].action?.invoke(AnnotatedString(title)))
            frames()
            assertEquals(title, editable().config.getOrNull(SemanticsProperties.EditableText)?.text)
            assertNull(tagged("compiled-page-creation-submit").config.getOrNull(SemanticsProperties.Disabled))
            val layouts = mutableListOf<TextLayoutResult>()
            assertEquals(true, editable().config.getOrNull(SemanticsActions.GetTextLayoutResult)?.action?.invoke(layouts))
            val layout = layouts.single { it.layoutInput.text.text == title }
            assertEquals(if (case.edition == "dvwiktionary") ResolvedTextDirection.Rtl else ResolvedTextDirection.Ltr,
                layout.getParagraphDirection(0))
            assertTrue(layout.size.width > 0 && layout.size.height > 0)
            val bounds = tagged("compiled-page-creation-title").boundsInRoot
            var changedInk = 0
            for (y in bounds.top.toInt().coerceAtLeast(0) until bounds.bottom.toInt().coerceAtMost(1200))
                for (x in bounds.left.toInt().coerceAtLeast(0) until bounds.right.toInt().coerceAtMost(width))
                    if (surface.getPixel(x, y) != emptyPaint[y * width + x]) changedInk++
            assertTrue("Typed owner paints into actual field", changedInk > 20)
            if (case.edition == "dvwiktionary") {
                var authoredBackground = 0
                val b = tagged("compiled-page-creation-form").boundsInRoot
                for (y in b.top.toInt().coerceAtLeast(0) until b.bottom.toInt().coerceAtMost(1200))
                    for (x in b.left.toInt().coerceAtLeast(0) until b.right.toInt().coerceAtMost(width))
                        if (surface.getPixel(x, y) == 0xfff0f0ff.toInt()) authoredBackground++
                assertTrue("Original uppercase authored color paints in both themes", authoredBackground > 20)
            }
            tap(tagged("compiled-page-creation-submit")); frames(4)
            // Independent literal parameter oracle: do not call editorUrl to derive this expectation.
            val encodedTitle = "A%26B+%2F+%3F%23+%E1%88%98%E1%88%AD%E1%88%93%E1%89%A3"
            val encodedButton = if (case.edition == "tiwiktionary") "%E1%8C%88%E1%8C%BD+%E1%8D%8D%E1%8C%A0%E1%88%AD"
                else "%DE%89%DE%A6%DE%92%DE%AA%DE%89%DE%AB%DE%82%DE%AC%DE%87%DE%B0+%DE%8A%DE%A6%DE%87%DE%B0%DE%93%DE%A6%DE%88%DE%A7"
            val language = case.edition.removeSuffix("wiktionary")
            assertEquals(listOf("https://$language.wiktionary.org/w/index.php?action=edit&title=$encodedTitle&create=$encodedButton"), external)
            assertTrue(internal.isEmpty())
            assertEquals(sourceBefore, entry.toString())
            println("PAGE_CREATION_UI ${case.file} width=$width window=${window.width} theme=$theme cell=${case.cell} owners=1 actions=1 ink=$changedInk unchanged=true")
        } finally {
            controller.pause().stop().destroy()
            ShadowLooper.idleMainLooper()
            surface.recycle()
            ShadowChoreographer.setPaused(paused)
            RuntimeEnvironment.setQualifiers(previousQualifiers)
        }
    }
}
