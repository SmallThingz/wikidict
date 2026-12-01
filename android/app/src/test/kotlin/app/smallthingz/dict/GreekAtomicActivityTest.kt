package app.smallthingz.dict

import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import android.view.MotionEvent
import android.view.InputDevice
import android.os.SystemClock
import android.view.ViewGroup
import android.view.Choreographer
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.platform.ViewRootForTest
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.getOrNull
import org.robolectric.Robolectric
import org.robolectric.shadows.ShadowChoreographer
import org.robolectric.shadows.ShadowLooper
import java.util.concurrent.TimeUnit.MILLISECONDS
import java.io.File
import java.security.MessageDigest
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.annotation.LooperMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31], qualifiers = "en-rUS-w480dp-h860dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@LooperMode(LooperMode.Mode.PAUSED)
class GreekAtomicActivityTest {
    @get:org.junit.Rule val files = org.junit.rules.TemporaryFolder()
    private fun inspectEntry(entry: Entry) {
        val original = entry.toString()
        val paused = ShadowChoreographer.isPaused()
        ShadowChoreographer.setPaused(true)
        val controller = Robolectric.buildActivity(ComponentActivity::class.java)
        var bitmap: Bitmap? = null
        try {
            val activity = controller.setup().visible().get()
            val external = mutableListOf<String>()
            val internal = mutableListOf<EntryLink>()
            val mediaRequests = java.util.Collections.synchronizedList(mutableListOf<String>())
            val audioAllowed = mutableStateOf(false)
            val cache = MediaCache(activity, metadata = { url ->
                mediaRequests.add(url)
                throw java.io.IOException("Isolated Greek request observation; no network")
            }, openMedia = { error("No media body is permitted in this control") },
                directory = File(activity.cacheDir, "greek-owner-media").apply { mkdirs() })
            activity.setContent {
                MaterialTheme(colorScheme = lightColorScheme()) {
                    CompositionLocalProvider(LocalInlineImageCache provides cache, LocalUriHandler provides object : UriHandler {
                        override fun openUri(uri: String) { external += uri }
                    }) {
                        EntryView(entry, false, {}, onLink = { internal += it }, settings = AppSettings(
                            collapsePronunciation=false, collapseEtymology=false, collapseOtherSections=false,
                            collapseDetails=false, allowAudio=audioAllowed.value, allowImages=false))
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
            fun frames(width: Int, count: Int = 16): Bitmap {
                if (bitmap?.width != width) {
                    bitmap?.recycle()
                    bitmap = Bitmap.createBitmap(width, 1600, Bitmap.Config.ARGB_8888)
                }
                val surface = checkNotNull(bitmap)
                repeat(count) {
                    Snapshot.sendApplyNotifications()
                    var delivered = false
                    val callback = Choreographer.FrameCallback { delivered = true }
                    val choreographer = Choreographer.getInstance()
                    choreographer.postFrameCallback(callback)
                    try {
                        repeat(4) { if (!delivered) ShadowLooper.idleMainLooper(16, MILLISECONDS) }
                        check(delivered)
                    } finally { choreographer.removeFrameCallback(callback) }
                    decor.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                        View.MeasureSpec.makeMeasureSpec(1600, View.MeasureSpec.EXACTLY))
                    decor.layout(0, 0, width, 1600)
                    surface.eraseColor(android.graphics.Color.WHITE)
                    decor.draw(Canvas(surface))
                    ShadowLooper.idleMainLooper()
                    Thread.sleep(10)
                }
                return surface
            }
            fun tap(node: SemanticsNode) {
                val roots = mutableListOf<View>()
                fun visit(v: View) {
                    if (v is ViewRootForTest) roots.add(v)
                    if (v is ViewGroup) for (i in 0 until v.childCount) visit(v.getChildAt(i))
                }
                visit(decor)
                val root = roots.single()
                val point = node.boundsInRoot.center
                val down = SystemClock.uptimeMillis()
                for ((action,time) in listOf(MotionEvent.ACTION_DOWN to down, MotionEvent.ACTION_UP to down+16)) {
                    val event = MotionEvent.obtain(down,time,action,point.x,point.y,0)
                    event.source = InputDevice.SOURCE_TOUCHSCREEN
                    try { root.dispatchTouchEvent(event) } finally { event.recycle() }
                }
            }
            val atomicSizes = mutableListOf<Pair<Float,Float>>()
            for (width in listOf(640, 240)) {
                val surface = frames(width)
                val all = nodes()
                val native = mutableListOf<Pair<NativeFloatTextView, FloatTextGeometry>>()
                fun nativeViews(view: View) {
                    if (view is NativeFloatTextView) view.currentMeasuredGeometry?.let { native += view to it }
                    if (view is ViewGroup) for (i in 0 until view.childCount) nativeViews(view.getChildAt(i))
                }
                nativeViews(decor)
                println("GREEK_NATIVE ${entry.languageCode} width=$width texts=" + native.map { it.second.text })
                if (entry.languageCode == "de") {
                    val links = native.flatMap { (view, geometry) -> geometry.nodes.filter {
                        it.kind == FloatInteractionKind.LINK && it.label?.toString() == "αγγλική"
                    }.map { Triple(view, geometry, it) } }
                    assertEquals("One stored dashed link owner", 1, links.size)
                    val (view, geometry, link) = links.single()
                    val box = link.bounds.first { it.width() > 0f && it.height() > 0f }
                    val x = box.centerX(); val y = box.centerY()
                    assertEquals(link.id, geometry.interactionNodeAt(x,y)?.id)
                    // This View is deliberately NoPaintGeometry: its enclosing
                    // Compose context owns paint. Sample the actual decor frame.
                    val at = IntArray(2); val rootAt = IntArray(2)
                    view.getLocationInWindow(at); decor.getLocationInWindow(rootAt)
                    val left = (box.left + at[0]-rootAt[0]).toInt()
                    val right = (box.right + at[0]-rootAt[0]).toInt()
                    val bottom = (box.bottom + at[1]-rootAt[1]).toInt()
                    assertTrue(left >= 0 && right < surface.width && bottom+3 < surface.height)
                    fun authoredDashPixel(color: Int): Boolean {
                        // The real owner is white; retain fractional 1px coverage
                        // of #dadde3 rather than demanding an opaque pixel center.
                        val red = android.graphics.Color.red(color)
                        val green = android.graphics.Color.green(color)
                        val blue = android.graphics.Color.blue(color)
                        val alpha = (255-red)/37.0
                        // Neutral page paint cannot count as source-colored dash ink.
                        return android.graphics.Color.alpha(color)==255 && blue > red && green >= red && red in 218..253 &&
                            kotlin.math.abs(green-(255-34*alpha)) <= 1.5 &&
                            kotlin.math.abs(blue-(255-28*alpha)) <= 1.5
                    }
                    val dashRows = (bottom-1..bottom+3).map { py ->
                        (left..right).map { px -> authoredDashPixel(surface.getPixel(px,py)) }
                    }
                    val row = dashRows.maxBy { it.count { ink -> ink } }
                    val ink = row.count { it }; val transitions = row.zipWithNext().count { (a,b) -> a!=b }
                    println("GREEK_DASHED_PAINT width=$width source=#dadde3 ink=$ink transitions=$transitions rows=${dashRows.map { it.count { ink -> ink } }} at=$left,$bottom")
                    assertTrue("Authored dashed border paints on original context", ink > 2)
                    assertTrue("Dashed edge retains alternating ink and gaps", ink < row.size-2 && transitions >= 4)
                    val down = SystemClock.uptimeMillis()
                    for ((action, time) in listOf(MotionEvent.ACTION_DOWN to down, MotionEvent.ACTION_UP to down+16)) {
                        val event = MotionEvent.obtain(down,time,action,x,y,0)
                        event.source = InputDevice.SOURCE_TOUCHSCREEN
                        try { view.dispatchTouchEvent(event) } finally { event.recycle() }
                    }
                    assertEquals(listOf(EntryLink("αγγλικά")), internal)
                    internal.clear()
                    println("GREEK_DASHED_ACTION width=$width bounds=$box target=αγγλικά")
                }
                val texts = all.flatMap { it.config.getOrNull(SemanticsProperties.Text).orEmpty() }.map { it.text }
                println("GREEK_RENDER ${entry.languageCode} width=$width text=$texts")
                val states = all.mapNotNull { it.config.getOrNull(SemanticsProperties.StateDescription) }
                println("GREEK_STATES ${entry.languageCode} width=$width states=$states")
                assertFalse(texts.any { it.contains("unavailable", ignoreCase=true) || it.contains("Unable to display") })
                if (entry.languageCode == "nl") {
                    val atoms = all.filter { it.config.getOrNull(SemanticsProperties.TestTag)?.matches(Regex("atomic-inline-box-[0-9]+")) == true }
                    assertEquals("One original atomic owner", 1, atoms.size)
                    val plays = all.filter { it.config.getOrNull(SemanticsProperties.ContentDescription)?.contains("Play audio") == true }
                    assertEquals("One audio action occurrence", 1, plays.size)
                    assertTrue("Disabled audio remains disabled", plays[0].config.contains(SemanticsProperties.Disabled))
                    assertTrue("Original credit retained", texts.any { it.contains("ⓘ") })
                    val credits = all.filter { it.config.getOrNull(SemanticsProperties.TestTag)?.endsWith("-credit") == true }
                    assertEquals(1, credits.size)
                    val atomBounds = atoms.single().boundsInRoot
                    val playBounds = plays.single().boundsInRoot
                    val creditBounds = credits.single().boundsInRoot
                    assertTrue(playBounds.right <= creditBounds.left + 1f)
                    assertTrue(playBounds.left >= atomBounds.left && creditBounds.right <= atomBounds.right + 1f)
                    assertTrue(playBounds.top >= atomBounds.top && playBounds.bottom <= atomBounds.bottom)
                    assertTrue(creditBounds.top >= atomBounds.top && creditBounds.bottom <= atomBounds.bottom)
                    atomicSizes += atomBounds.width to atomBounds.height
                    val ownersView = mutableListOf<View>()
                    fun rootView(v: View) { if (v is ViewRootForTest) ownersView.add(v)
                        if (v is ViewGroup) for (i in 0 until v.childCount) rootView(v.getChildAt(i)) }
                    rootView(decor)
                    val compose = ownersView.single()
                    val pixels = Bitmap.createBitmap(compose.width,compose.height,Bitmap.Config.ARGB_8888)
                    try {
                        pixels.eraseColor(android.graphics.Color.WHITE); compose.draw(Canvas(pixels))
                        val colors = mutableMapOf<Int,Int>()
                        for (py in atomBounds.top.toInt() until atomBounds.bottom.toInt())
                            for (px in atomBounds.left.toInt() until atomBounds.right.toInt()) {
                                val color = pixels.getPixel(px,py); colors[color] = (colors[color] ?: 0)+1
                            }
                        for (color in listOf(0xffe8f4f8.toInt(),0xffc5e2f7.toInt(),0xff3366cc.toInt()))
                            assertTrue("Original atomic fill/border/icon ${color.toUInt().toString(16)}", (colors[color] ?: 0) > 2)
                        println("GREEK_ATOMIC_PAINT width=$width fill=${colors[0xffe8f4f8.toInt()]} border=${colors[0xffc5e2f7.toInt()]} icon=${colors[0xff3366cc.toInt()]}")
                    } finally { pixels.recycle() }
                    val actions = buildList<SemanticsNode> {
                        fun collect(n: SemanticsNode) { if (n.config.getOrNull(SemanticsActions.OnClick)?.action != null) add(n); n.children.forEach(::collect) }
                        collect(credits.single())
                    }
                    assertEquals("Exactly one credit action", 1, actions.size)
                    assertEquals(true, actions.single().config.getOrNull(SemanticsActions.OnClick)?.action?.invoke())
                    val expected = entry.sections.flatMap { it.blocks }.flatMap { it.spans }
                        .single { it.inlineBoxGroup?.atomic != null }.inlineBoxGroup!!.spans[1].target
                    assertEquals(listOf(expected), external)
                    external.clear()
                    tap(credits.single())
                    frames(width,4)
                    assertEquals("Physical credit activates once", listOf(expected), external)
                    external.clear()
                    tap(plays.single()); frames(width,4)
                    assertTrue("Disabled play cannot acquire media", mediaRequests.isEmpty())
                    assertTrue("Play never navigates to credit or File", external.isEmpty() && internal.isEmpty())
                    println("GREEK_ATOM width=$width owner=$atomBounds play=$playBounds credit=$creditBounds target=$expected")
                }
                assertEquals(original, entry.toString())
            }
            assertTrue("Disabled entry has no media requests", mediaRequests.isEmpty())
            if (entry.languageCode == "nl") {
                assertEquals("Atomic dimensions independent of paragraph wrapping", atomicSizes[0], atomicSizes[1])
                audioAllowed.value = true; frames(240)
                val play = nodes().single { it.config.getOrNull(SemanticsProperties.ContentDescription)?.contains("Play audio") == true }
                assertFalse(play.config.contains(SemanticsProperties.Disabled))
                tap(play)
                repeat(12) { frames(240,2) }
                assertEquals("One physical play acquires its original resource once", 1, mediaRequests.size)
                val url = mediaRequests.single()
                // Existing mediaHosts resolves Commons first, then the source wiki.
                assertTrue(url, url.startsWith("https://commons.wikimedia.org/w/api.php?"))
                assertTrue(url.endsWith("titles=File%3ANl-Wiktionary.ogg"))
                val failed = nodes().single { it.config.getOrNull(SemanticsProperties.ContentDescription)?.contains("Play audio") == true }
                assertEquals("Pronunciation could not be played.", failed.config.getOrNull(SemanticsProperties.StateDescription))
                assertTrue(external.isEmpty()); assertTrue(internal.isEmpty())
                val credit = nodes().single { it.config.getOrNull(SemanticsProperties.TestTag)?.endsWith("-credit") == true }
                tap(credit); frames(240,4)
                val expected = entry.sections.flatMap { it.blocks }.flatMap { it.spans }.single { it.inlineBoxGroup?.atomic != null }
                    .inlineBoxGroup!!.spans[1].target
                assertEquals(listOf(expected), external)
                external.clear()
                assertEquals("Credit never retries playback", 1, mediaRequests.size)
                println("GREEK_ENABLED_PLAY oneOriginalRequest=$url creditIndependent=true networkBodies=0")
            }
            assertEquals(original,entry.toString())
            assertTrue(external.isEmpty()); assertTrue(internal.isEmpty())
        } finally {
            controller.pause().stop().destroy()
            bitmap?.recycle()
            ShadowChoreographer.setPaused(paused)
        }
    }
    @Test fun realGreekRecordsDecode() {
        org.robolectric.nativeruntime.DefaultNativeRuntimeLoader.injectAndLoad()
        val pins = listOf(
            Triple("2f060365486489c84ad015bb93fa55f98971f746400ae85a6dbbdd54385b7e28", 3371L, "919e1c01698ceadf0e74eb930c22c0d997dfb568ed39dc73c89b42707e390736"),
            Triple("3b81a88bf526758f0074132bdedb756657b23301a626b0dfdf6258a154913ee8", 3041L, "def554892d541c98b58f51e6c64de548a0da00ff49b70649d7849311e708f266"),
            Triple("52f8216fe10899751d449506a7789ca765511b2758e293ca699106844a6b786e", 2616L, "9fb88cc9a50ab5e9ef3de92e861222a8e8cecf24d0108ae5df05e816811e4bb2")
        )
        val failures = mutableListOf<String>()
        var records = 0
        for ((name, size, sha) in pins) {
            val file = files.newFile("$name.wikblb")
            requireNotNull(javaClass.getResourceAsStream("/el-p855/$name.wikblb")).use { input ->
                file.outputStream().use { output -> input.copyTo(output) }
            }
            assertEquals(size, file.length())
            assertEquals(sha, MessageDigest.getInstance("SHA-256").digest(file.readBytes()).joinToString("") { "%02x".format(it) })
            BlobSource(file).use { source ->
                CountingInput(source.stream().buffered()).use { input ->
                    assertArrayEquals("WIKBLB08".toByteArray(), input.bytes(8))
                    val kind = blobKind(input.read())
                    val code = input.nul()
                    val language = input.nul()
                    while (input.position < source.length) {
                        val key = input.nul()
                        val length = input.varuint()
                        require(length in 1..source.length-input.position)
                        val payload = input.bytes(length.toInt())
                        var phase = "decode"
                        try {
                            // LibraryStore adds the selected dictionary edition after decoding.
                            val entry = BlobDecoder.decode(payload, key, kind, language, code).copy(edition="el")
                            assertEquals(key, entry.title)
                            println("GREEK_SOURCE language=$code payload=$length sections=${entry.sections.size} media=${entry.media.map { it.file }}")
                            if (code == "nl") {
                                val atoms = entry.sections.flatMap { it.blocks }.flatMap { it.spans }.filter { it.inlineBoxGroup?.atomic != null }
                                assertEquals(1, atoms.size)
                                val owner = atoms.single(); val box = checkNotNull(owner.inlineBoxGroup)
                                assertEquals("", box.spans[0].text)
                                assertEquals("File:Nl-Wiktionary.ogg", box.spans[0].target)
                                assertEquals("Play audio", box.spans[0].tooltip)
                                assertEquals("ⓘ", box.spans[1].text)
                                assertEquals("external_link", box.spans[1].kind)
                                assertTrue(validPhonosCreditDestination(box.spans[1].target, box.spans[1].tooltip))
                                assertThrows(IllegalArgumentException::class.java) { owner.copy(kind="link", target="Invented") }
                                assertThrows(IllegalArgumentException::class.java) { box.copy(spans=box.spans.reversed()) }
                                assertThrows(IllegalArgumentException::class.java) { AtomicInlineBox(false) }
                                assertThrows(IllegalArgumentException::class.java) { box.copy(spans=listOf(box.spans[0],box.spans[0])) }
                                assertThrows(IllegalArgumentException::class.java) { BlobDecoder.decode(payload + byteArrayOf(0), key, kind, language, code) }
                                val withoutAtomicFlag = payload.copyOf().apply { this[7] = (this[7].toInt() and 0xfb).toByte() }
                                assertThrows(IllegalArgumentException::class.java) { BlobDecoder.decode(withoutAtomicFlag,key,kind,language,code) }
                                assertThrows(IllegalArgumentException::class.java) { BlobDecoder.decode(payload.copyOf(payload.size-1), key, kind, language, code) }
                            }
                            if (code == "de") {
                                val boxes = entry.sections.flatMap { it.blocks }.flatMap { it.spans }.filter { it.inlineBoxGroup != null }
                                val owner = boxes.single { it.inlineBoxGroup!!.border.bottom is InlineBoxBorderEdge.Dashed }
                                assertEquals("link",owner.kind); assertEquals("αγγλικά",owner.target)
                                assertEquals(InlineBoxBorderEdge.Dashed(StyleLength(StyleLengthUnit.Px,1f),InlineBoxColor.Rgb("#dadde3")),owner.inlineBoxGroup!!.border.bottom)
                                assertEquals("αγγλική",owner.inlineBoxGroup!!.spans.single().text)
                                assertEquals("",owner.inlineBoxGroup!!.spans.single().target)
                            }
                            println("GREEK_DECODE_OK language=$language title=$key bytes=$length")
                            phase = "render-and-actions"
                            inspectEntry(entry)
                        } catch (error: Throwable) {
                            val item = "$language/$key ${error.javaClass.name}: ${error.message}"
                            println("GREEK_FAILURE phase=$phase $item")
                            println(error.stackTrace.take(8).joinToString("\n"))
                            failures += item
                        }
                        records++
                    }
                    assertEquals(source.length, input.position)
                    assertEquals(-1, input.read())
                }
            }
        }
        assertEquals(3, records)
        assertEquals("Real Greek decode/render/action failures: $failures", emptyList<String>(), failures)
    }
}
