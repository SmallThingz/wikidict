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
import androidx.compose.runtime.snapshots.Snapshot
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
@Config(sdk=[31], qualifiers="en-rUS-w480dp-h860dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@LooperMode(LooperMode.Mode.PAUSED)
class GreekLexiActivityTest {
    @get:org.junit.Rule val files=org.junit.rules.TemporaryFolder()
    private val targets = listOf("ακυριολεξία", "ακυρολεξία", "αλεξία", "αλεξικός", "απλολεξία", "αρκτικόλεξο", "αυτολεξεί", "διάλεξη", "δυσλεξία", "δυσλεξικός", "ενδολεξικός", "καταλέξη", "κοινολεξία", "κυβόλεξο", "κυριολεξία", "λέξημα", "λεξίδιο", "λεξικό", "λεξούλα", "παλιλλεξία", "πυκνολεξία", "σταυρόλεξο", "συνδιάλεξη", "υπερλεξικός", "υπολεξικός")
    private fun digest(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
    private fun realEntry(): Entry {
        val file=files.newFile("el-p866.wikblb")
        requireNotNull(javaClass.getResourceAsStream("/el-p866/25d77ab928cd7341e3cc64455f93db51c365aeffb6b6558975b28dfac2010667.wikblb")).use { input ->
            file.outputStream().use { output -> input.copyTo(output) }
        }
        assertEquals(136161L,file.length())
        assertEquals("0eb5dfd7d1f615bf1ff542402d913eb9a463616e999718fae64a24deda3433d9",digest(file.readBytes()))
        var entry: Entry? = null
        BlobSource(file).use { source -> CountingInput(source.stream().buffered()).use { input ->
            assertArrayEquals("WIKBLB08".toByteArray(),input.bytes(8))
            val kind=blobKind(input.read()); val code=input.nul(); val language=input.nul()
            assertEquals("el",code); assertEquals("Ελληνικά",language)
            while(input.position<source.length) {
                val key=input.nul(); val length=input.varuint()
                require(length in 1..source.length-input.position)
                val payload=input.bytes(length.toInt())
                if(key=="λέξη") {
                    assertNull(entry)
                    println("LEXI_PAYLOAD offset=${input.position-length} bytes=$length sha=${digest(payload)}")
                    assertEquals(50192L,length)
                    assertEquals("32b090271786774068a293d8607589bfa87a41465aee7be7f84a24364cc897a4",digest(payload))
                    entry=BlobDecoder.decode(payload,key,kind,language,code).copy(edition="el")
                }
            }
            assertEquals(source.length,input.position)
        } }
        return checkNotNull(entry)
    }
    private fun zeroAdvanceDecorationKeepsNativeFloatBands() {
        val paint=android.text.TextPaint(android.graphics.Paint.ANTI_ALIAS_FLAG).apply { textSize=18f; color=android.graphics.Color.BLACK }
        val text="alpha beta gamma delta epsilon zeta eta theta iota kappa lambda"
        val zero=StyleLength(StyleLengthUnit.Px,0f)
        val edge=InlineBoxBorderEdge.Dashed(StyleLength(StyleLengthUnit.Px,1f),InlineBoxColor.Rgb("#dadde3"))
        val owner=Span("link","","original-target",inlineBoxGroup=InlineBoxGroup(
            StyleEdges(zero,zero,zero,zero),InlineBoxBorderEdges(InlineBoxBorderEdge.None,InlineBoxBorderEdge.None,edge,InlineBoxBorderEdge.None),
            spans=listOf(Span("text",text))))
        val none=NativeInlineBoxBorder(0f,null)
        fun decorated(horizontal:Float):android.text.SpannableString {
            val format=NativeInlineBoxFormat(NativeInlineBoxOwner(owner,"control/box"),
                NativeInlineBoxEdges(0f,horizontal,0f,0f),
                NativeInlineBoxBorders(none,none,NativeInlineBoxBorder(1f,android.graphics.Color.rgb(218,221,227),dashed=true),none),emptyList())
            val group=NativeRubyGroupFormat(paint,android.text.TextDirectionHeuristics.LTR,NativeLineHeightPolicy.Normal,box=format)
            return android.text.SpannableString(text).apply { setSpan(NativeInlineBoxSpan(group,0f,false),0,length,android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE) }
        }
        for(side in listOf(TableFloatSide.Left,TableFloatSide.Right)) for(alignment in listOf(android.text.Layout.Alignment.ALIGN_NORMAL,android.text.Layout.Alignment.ALIGN_OPPOSITE,android.text.Layout.Alignment.ALIGN_CENTER)) {
            val exclusion=NativeFloatExclusion(side,if(side==TableFloatSide.Left)NativeFloatBounds(0f,0f,80f,45f)else NativeFloatBounds(160f,0f,240f,45f))
            val source=decorated(0f);val sourceBefore=source.toString()
            val plain=NativeFloatGeometry.build(android.text.SpannableString(text),paint,240,emptyList(),alignment=alignment,carriedExclusions=listOf(exclusion))
            val actual=NativeFloatGeometry.build(source,paint,240,emptyList(),alignment=alignment,carriedExclusions=listOf(exclusion))
            assertEquals(plain.text.toString(),actual.text.toString());assertEquals(sourceBefore,source.toString())
            assertEquals(plain.exclusions,actual.exclusions);assertEquals(plain.textBottom,actual.textBottom,.01f)
            assertEquals(plain.shapedLineCount,actual.shapedLineCount)
            for(line in 0 until plain.shapedLineCount) {
                assertEquals(plain.nativeRangeOfLine(line),actual.nativeRangeOfLine(line))
                assertEquals(plain.nativeRubyLineBaseline(line),actual.nativeRubyLineBaseline(line),.01f)
            }
            // The unstyled legacy StaticLayout selection path may cover a complete
            // precomputed run. Use its actual native painter's per-character advances.
            val expected=text.indices.map { i -> plain.nativeRubyLineRects(plain.nativeLineAt(i),i,i+1)
                .reduceOrNull { a,b -> android.graphics.RectF(a).apply { union(b) } } }
            val got=actual.characterRects(0,text.length)
            for(i in text.indices) {
                val a=expected[i];val b=got[i];assertEquals(a==null,b==null)
                if(a!=null&&b!=null) { assertEquals(a.left,b.left,.05f);assertEquals(a.right,b.right,.05f);assertEquals(a.top,b.top,.05f);assertEquals(a.bottom,b.bottom,.05f) }
            }
            assertThrows(UnsupportedFloatLayout::class.java) { NativeFloatGeometry.build(decorated(2f),paint,240,emptyList(),alignment=alignment,carriedExclusions=listOf(exclusion)) }
        }
        println("LEXI_FLOAT_BANDS six actual native alignment/side comparisons and allocating-owner refusals passed")
    }
    private fun measuredGreekCutRetainsGlyphsAndHits() {
        val text="καταλέξη"
        val source=android.text.SpannableString(text)
        val paint=android.text.TextPaint(1283).apply {
            textSize=16f; textScaleX=1f; textSkewX=0f; density=1f
            letterSpacing=.03125f; color=android.graphics.Color.BLACK
            typeface=android.graphics.Typeface.DEFAULT
        }
        val measured=android.graphics.text.MeasuredText.Builder(text.toCharArray())
            .setComputeLayout(true).setComputeHyphenation(false)
            .appendStyleRun(paint,text.length,false).build()
        val full=android.graphics.text.TextRunShaper.shapeTextRun(text,0,text.length,0,text.length,0f,0f,false,paint)
        val short=android.graphics.text.TextRunShaper.shapeTextRun(text,0,4,0,4,0f,0f,false,paint)
        fun prefix(offset:Int)=paint.getRunAdvance(text,0,text.length,0,text.length,false,offset)
        assertEquals(36.921875f,measured.getWidth(0,4),0f)
        assertEquals(36.8125f,short.advance,0f)
        assertEquals(measured.getWidth(0,4),prefix(4),0f)
        assertEquals(8,full.glyphCount());assertEquals(4,short.glyphCount())
        for(i in 0 until 4) {
            assertEquals(full.getGlyphId(i),short.getGlyphId(i));assertEquals(full.getFont(i),short.getFont(i))
            assertEquals(full.getGlyphX(i),short.getGlyphX(i),0f);assertEquals(full.getGlyphY(i),short.getGlyphY(i),0f)
        }
        val owner=NativeFloatRowRuns(source,paint,android.text.TextDirectionHeuristics.LTR)
        val run=owner.visualRuns(owner.paragraphs.single(),0,4).single()
        assertEquals(0,run.contextStart);assertEquals(8,run.contextEnd)
        assertEquals(measured.getWidth(0,4),run.advance,0f)
        for(cut in 0..4) {
            assertEquals(prefix(cut),run.advanceTo(cut),0f)
            assertEquals(paint.getOffsetForAdvance(text,0,8,0,8,false,prefix(cut)).coerceIn(0,4),run.offsetForAdvance(prefix(cut)))
            assertEquals(paint.getTextRunCursor(text,0,8,false,cut,android.graphics.Paint.CURSOR_AFTER).let{if(it<0)4 else it.coerceIn(0,4)},run.cursor(cut,true))
        }
        val width=40.26667f
        val geometry=NativeFloatGeometry.build(source,paint,kotlin.math.floor(width).toInt(),emptyList(),
            exactAvailableWidth=width,textDirection=android.text.TextDirectionHeuristics.LTR)
        assertEquals(0 to 4,geometry.nativeRangeOfLine(0))
        assertEquals(measured.getWidth(0,4),geometry.nativeLineAdvance(0),0f)
        val characters=geometry.characterRects(0,4)
        for(i in 0 until 4) {
            val box=checkNotNull(characters[i]);assertEquals(prefix(i),box.left,0f);assertEquals(prefix(i+1),box.right,0f)
        }
        fun image(draw:(Canvas)->Unit):IntArray {
            val bitmap=Bitmap.createBitmap(100,70,Bitmap.Config.ARGB_8888)
            try { bitmap.eraseColor(android.graphics.Color.WHITE);draw(Canvas(bitmap))
                return IntArray(7000).also{bitmap.getPixels(it,0,100,0,0,100,70)}
            } finally {bitmap.recycle()}
        }
        // Actual original full-shape glyphs, not a crop of the full word or a
        // reference produced by the corrected row object.
        val expected=image { canvas ->
            val ids=IntArray(4){full.getGlyphId(it)}
            val positions=FloatArray(8){index->if(index%2==0)10f+full.getGlyphX(index/2)else 35f+full.getGlyphY(index/2)}
            canvas.drawGlyphs(ids,0,positions,0,4,full.getFont(0),paint)
        }
        assertArrayEquals(expected,image{run.paintGlyphs(it,10f,35f)})
        var replayCalled=false
        val unsupported=object:Canvas(),NativeRubyGlyphCanvas {
            override fun paintRubyGlyphRun(source:CharSequence,start:Int,end:Int,contextStart:Int,contextEnd:Int,
                x:Float,y:Float,rtl:Boolean,paint:android.graphics.Paint,
                draw:(Canvas,Int,Int,NativeRubyGlyphRun,Float,Float)->Unit) { replayCalled=true }
        }
        val error=assertThrows(UnsupportedFloatLayout::class.java){run.paintGlyphs(unsupported,10f,35f)}
        assertEquals("Measured Float row slices require retained native glyph replay",error.message)
        assertFalse(replayCalled)
        // Equal metric paints still form two authored contexts; never bridge them.
        val split=android.text.SpannableString(text).apply {
            setSpan(android.text.style.StyleSpan(android.graphics.Typeface.NORMAL),0,4,android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
            setSpan(android.text.style.StyleSpan(android.graphics.Typeface.NORMAL),4,8,android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        }
        val splitOwner=NativeFloatRowRuns(split,paint,android.text.TextDirectionHeuristics.LTR)
        val splitRun=splitOwner.visualRuns(splitOwner.paragraphs.single(),0,4).single()
        assertEquals(short.advance,splitRun.advance,0f);assertEquals(0,splitRun.contextStart);assertEquals(4,splitRun.contextEnd)
        val rtlOwner=NativeFloatRowRuns(source,paint,android.text.TextDirectionHeuristics.RTL)
        assertEquals(short.advance,rtlOwner.visualRuns(rtlOwner.paragraphs.single(),0,4).single().advance,0f)
        assertEquals(text,source.toString());assertEquals(0,source.getSpans(0,source.length,Any::class.java).size)
        println("LEXI_MEASURED_CUT full=${prefix(4)} sliced=${short.advance} exactGlyphPaint=true hitOffsets=0..4 metricCutsPreserved=true rtlUnextended=true replayRefused=true")
    }
    @Test fun realGreekColumnsAndLinks() {
        org.robolectric.nativeruntime.DefaultNativeRuntimeLoader.injectAndLoad()
        System.setProperty("wikidict.lexi.phase","zero-advance-control")
        zeroAdvanceDecorationKeepsNativeFloatBands()
        System.setProperty("wikidict.lexi.phase","measured-greek-cut-control")
        measuredGreekCutRetainsGlyphsAndHits()
        val entry=realEntry(); val before=entry.toString()
        val containers=mutableListOf<Container>()
        fun visit(block: Block) { block.container?.let { c -> containers+=c; c.blocks.forEach(::visit) } }
        entry.sections.flatMap { it.blocks }.forEach(::visit)
        val owner=containers.single { it.style.columns!=null }
        assertEquals(3,owner.style.columns!!.count)
        assertEquals(targets,owner.blocks.map { it.spans.first().target })
        println("LEXI_OWNER ${owner.style} sections=${entry.sections.size}")
        val paused=ShadowChoreographer.isPaused(); ShadowChoreographer.setPaused(true)
        val controller=Robolectric.buildActivity(ComponentActivity::class.java)
        var bitmap: Bitmap?=null
        try {
            val activity=controller.setup().visible().get()
            val links=mutableListOf<EntryLink>()
            activity.setContent { MaterialTheme(colorScheme=lightColorScheme()) {
                EntryView(entry,false,{},onLink={links+=it},settings=AppSettings(
                    collapsePronunciation=false,collapseEtymology=false,collapseOtherSections=false,
                    collapseDetails=false,allowAudio=false,allowImages=false))
            } }
            val decor=activity.window.decorView
            fun nodes():List<SemanticsNode> = buildList {
                fun semantic(n:SemanticsNode){add(n);n.children.forEach(::semantic)}
                fun views(v:View){if(v is ViewRootForTest)semantic(v.semanticsOwner.unmergedRootSemanticsNode)
                    if(v is ViewGroup)for(i in 0 until v.childCount)views(v.getChildAt(i))}
                views(decor)
            }
            fun frames(width:Int) {
                if(bitmap?.width!=width){bitmap?.recycle();bitmap=Bitmap.createBitmap(width,1600,Bitmap.Config.ARGB_8888)}
                repeat(16){
                    Snapshot.sendApplyNotifications()
                    var delivered=false;val callback=Choreographer.FrameCallback{delivered=true}
                    val choreographer=Choreographer.getInstance();choreographer.postFrameCallback(callback)
                    try{repeat(4){if(!delivered)ShadowLooper.idleMainLooper(16,MILLISECONDS)};check(delivered)}
                    finally{choreographer.removeFrameCallback(callback)}
                    decor.measure(View.MeasureSpec.makeMeasureSpec(width,View.MeasureSpec.EXACTLY),View.MeasureSpec.makeMeasureSpec(1600,View.MeasureSpec.EXACTLY))
                    decor.layout(0,0,width,1600);bitmap!!.eraseColor(android.graphics.Color.WHITE);decor.draw(Canvas(bitmap!!))
                    ShadowLooper.idleMainLooper();Thread.sleep(10)
                }
            }
            fun nativeViews(): List<Pair<NativeFloatTextView,FloatTextGeometry>> = buildList {
                fun collect(v:View){if(v is NativeFloatTextView)v.currentMeasuredGeometry?.let{add(v to it)}
                    if(v is ViewGroup)for(i in 0 until v.childCount)collect(v.getChildAt(i))}
                collect(decor)
            }
            fun related():List<Triple<NativeFloatTextView,FloatTextGeometry,FloatInteractionNode>> = nativeViews().flatMap{(view,g)->
                g.nodes.filter{it.kind==FloatInteractionKind.LINK&&it.label?.toString() in targets}.map{Triple(view,g,it)}}
            fun scroll(amount:Float) {
                val owner=nodes().single { it.config.getOrNull(SemanticsProperties.TestTag)=="entry-scroll" }
                assertEquals(true,owner.config[SemanticsActions.ScrollBy].action?.invoke(0f,amount))
            }
            fun windowY(view:View):Int { val a=IntArray(2);val b=IntArray(2);view.getLocationInWindow(a);decor.getLocationInWindow(b);return a[1]-b[1] }
            fun nativeStatus():List<String> = buildList {
                fun visit(v:View) {
                    if(v is NativeFloatTextView) {
                        val rect=android.graphics.Rect();val visible=v.getGlobalVisibleRect(rect)
                        add("attached=${v.isAttachedToWindow} shown=${v.isShown} visible=$visible rect=$rect size=${v.width}x${v.height} y=${windowY(v)} geometry=${v.currentMeasuredGeometry?.let{g->g.width.toString()+"x"+g.height+":"+g.text.take(100)}}")
                    }
                    if(v is ViewGroup)for(i in 0 until v.childCount)visit(v.getChildAt(i))
                }
                visit(decor)
            }
            val actualWidths=mutableListOf<Int>()
            for((pass,width) in listOf(640,320,640).withIndex()) {
                System.setProperty("wikidict.lexi.phase","real-p866-pass-$pass-width-$width")
                frames(width)
                println("LEXI_BEFORE_SCROLL width=$width related=${related().size} views=${nativeStatus()}")
                repeat(8) { step -> if(related().isEmpty()) {
                    scroll(500f);frames(width)
                    println("LEXI_SCROLL width=$width step=$step related=${related().size} views=${nativeStatus()} warnings="+org.robolectric.shadows.ShadowLog.getLogsForTag("WikiDictLayout").map{it.msg})
                } }
                val initial=related()
                println("LEXI_PRE_CENSUS width=$width links=${initial.size} warnings="+org.robolectric.shadows.ShadowLog.getLogsForTag("WikiDictLayout").map{it.msg})
                if(initial.size!=25) {
                    println("LEXI_NATIVE_FAILURE "+nativeViews().map{it.second.text})
                    println("LEXI_SEMANTIC_FAILURE "+nodes().flatMap{it.config.getOrNull(SemanticsProperties.Text).orEmpty()}.map{it.text})
                    File(System.getProperty("wikidict.whole.output"),"failure-$pass-$width.png").outputStream().use{bitmap!!.compress(Bitmap.CompressFormat.PNG,100,it)}
                }
                assertEquals("25 real source links are reachable",25,initial.size)
                val firstTop=initial.minOf{windowY(it.first)+it.third.bounds.first().top}
                scroll(firstTop-180f);frames(width)
                val rows=related()
                val texts=nodes().flatMap{it.config.getOrNull(SemanticsProperties.Text).orEmpty()}.map{it.text}
                val warnings=org.robolectric.shadows.ShadowLog.getLogsForTag("WikiDictLayout").map{it.msg}
                println("LEXI_LAYOUT_LOGS width=$width $warnings")
                assertFalse(texts.any{it.contains("Unable to display")||it.contains("unavailable",true)})
                assertEquals(25,rows.size);assertEquals(targets.toSet(),rows.map{it.third.label.toString()}.toSet())
                assertEquals("One body interaction owner",1,rows.map{it.first}.distinct().size)
                val view=rows.first().first;val geometry=rows.first().second
                val at=IntArray(2);val rootAt=IntArray(2);view.getLocationInWindow(at);decor.getLocationInWindow(rootAt)
                val dx=at[0]-rootAt[0];val dy=at[1]-rootAt[1]
                val top=rows.minOf{it.third.bounds.first().top}+dy
                val bottom=rows.maxOf{it.third.bounds.maxOf{b->b.bottom}}+dy
                assertTrue("Column links fit in captured viewport",top>=0f&&bottom<1600f)
                val surface=checkNotNull(bitmap)
                val authored=android.graphics.Color.rgb(251,251,255)
                val ys=(top.toInt()..bottom.toInt()).filter{y->(0 until width).count{x->surface.getPixel(x,y)==authored}>width/2}
                assertTrue("Actual authored column background is painted",ys.isNotEmpty())
                val painted=ys.map{y->(0 until width).filter{x->surface.getPixel(x,y)==authored}}
                val left=painted.minOf{it.first()};val right=painted.maxOf{it.last()}+1
                val actual=right-left;actualWidths+=actual
                // The physical AndroidView includes signed overflow; percentages
                // belong to its original formatting-context allocation.
                val containing=(geometry as NativeSurfaceGeometry).content.width
                assertEquals("Source width remains 80% of its native containing context",containing*.8f,actual.toFloat(),1f)
                val lanes=rows.map{(_,_,node)->
                    val first=node.bounds.first();((first.left+dx-left)*3f/actual).toInt()
                }
                assertEquals(setOf(0,1,2),lanes.toSet())
                assertEquals("Original document order flows down each column",lanes.sorted(),lanes)
                for((index,row) in rows.withIndex()) {
                    val (hitView,g,node)=row;val box=node.bounds.first{it.width()>0f&&it.height()>0f}
                    val x=box.centerX();val y=box.centerY()
                    assertEquals("Actual source hit region",node.id,g.interactionNodeAt(x,y)?.id)
                    val start=links.size;val down=SystemClock.uptimeMillis()
                    for((action,time) in listOf(MotionEvent.ACTION_DOWN to down,MotionEvent.ACTION_UP to down+16)) {
                        val event=MotionEvent.obtain(down,time,action,x,y,0);event.source=InputDevice.SOURCE_TOUCHSCREEN
                        try{hitView.dispatchTouchEvent(event)}finally{event.recycle()}
                    }
                    assertEquals("Exactly one original target dispatch",listOf(EntryLink(targets[index])),links.drop(start))
                }
                println("LEXI_COLUMNS width=$width parent=$containing surface=${geometry.width} painted=$actual left=$left top=$top bottom=$bottom lanes=$lanes actions=${links.takeLast(25)}")
                File(System.getProperty("wikidict.whole.output"),"lexi-$pass-$width.png").outputStream().use{surface.compress(Bitmap.CompressFormat.PNG,100,it)}
                assertEquals(before,entry.toString())
            }
            assertTrue(actualWidths[1]<actualWidths[0]);assertEquals(actualWidths[0],actualWidths[2])
            assertEquals(before,entry.toString());assertFalse(System.out.checkError())
        } finally {controller.pause().stop().destroy();bitmap?.recycle();ShadowChoreographer.setPaused(paused)}
    }
}
