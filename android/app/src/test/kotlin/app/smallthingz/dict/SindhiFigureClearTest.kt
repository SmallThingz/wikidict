package app.smallthingz.dict

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.RectF
import android.text.SpannableString
import android.text.TextPaint
import android.os.SystemClock
import android.view.Choreographer
import android.view.InputDevice
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.platform.ViewRootForTest
import androidx.compose.ui.platform.WindowInfo
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.unit.IntSize
import java.io.File
import java.security.MessageDigest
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
import org.robolectric.shadows.ShadowLog
import org.robolectric.shadows.ShadowLooper

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[31],qualifiers="en-rUS-w480dp-h860dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@LooperMode(LooperMode.Mode.PAUSED)
class SindhiFigureClearTest {
    @get:org.junit.Rule val files=org.junit.rules.TemporaryFolder()
    private fun entry():Entry {
        val bytes=requireNotNull(javaClass.getResourceAsStream("/sd-alizee/0a6cc0522ccc.dpr"))
            .use { it.readBytes() }
        assertEquals(3083,bytes.size)
        assertEquals("0a6cc0522cccf7418089609154bc51e9653b46fe22f2eb0c85451cfcc2554abb",
            MessageDigest.getInstance("SHA-256").digest(bytes).joinToString(""){"%02x".format(it)})
        return BlobDecoder.decode(bytes,"Alizée","language","Unclassified","").copy(edition="sdwiktionary-20261001")
    }
    private fun figure(entry:Entry)=entry.sections.flatMap{it.blocks}.mapNotNull{it.figure}.single()

    @Test fun clearWithoutMatchingPredecessorRetainsExactGeometry() = checkClearBoundaries(false)

    @Test fun oppositeSideNativeLaneRefusalRemainsIndependent() = checkClearBoundaries(true)

    private fun checkClearBoundaries(nativeLaneCase:Boolean) {
        org.robolectric.nativeruntime.DefaultNativeRuntimeLoader.injectAndLoad()
        val original=figure(entry());val before=original.toString()
        val current=figureTableViewport(original,320.0)
        assertEquals(FigurePlacement.None,current.placement);assertEquals(FigureClear.Left,current.clear)
        val paint=TextPaint().apply{textSize=16f;isAntiAlias=true}
        val context=AnonymousFlowContext(BidiResolvedDirection.Ltr,null,null)
        val child=NativeFloatGeometry.build(SpannableString("Figure"),paint,60,emptyList())
        fun build(clear:FigureClear,prior:TableFloatSide?=null,later:TableFloatSide?=null,
            carried:List<NativeFloatExclusion> = emptyList()):NativeAnonymousFlowGeometry {
            val events=mutableListOf<AnonymousFlowEvent>()
            fun add(model:Figure){events+=AnonymousFlowEvent.FigureObject(events.size,model,context)}
            fun floated(side:TableFloatSide)=current.copy(placement=if(side==TableFloatSide.Left)
                FigurePlacement.FloatLeft else FigurePlacement.FloatRight,clear=FigureClear.None)
            prior?.let{add(floated(it))};add(current.copy(clear=clear));later?.let{add(floated(it))}
            return NativeAnonymousFlowGeometry.build(AnonymousFlowContent(Block("paragraph",0,emptyList()),events,context),
                paint,320,inline={SpannableString("")},figure={_,_->MeasuredAnonymousFigure(child,FloatMargins(0f,0f,0f,0f))},
                carriedExclusions=carried)
        }
        fun image(g:FloatTextGeometry):IntArray {
            val b=Bitmap.createBitmap(maxOf(1,g.width),maxOf(1,g.height),Bitmap.Config.ARGB_8888)
            try {g.paint(Canvas(b));return IntArray(b.width*b.height).also{b.getPixels(it,0,b.width,0,0,b.width,b.height)}}
            finally{b.recycle()}
        }
        if(nativeLaneCase) {
            // Retained03 failure: a full-band replacement beside an earlier right
            // float already refuses with clear:none. Do not hide or "fix" that
            // independent native lane limitation by changing figure clearance.
            for(clear in listOf(FigureClear.None,FigureClear.Left)) {
                try {build(clear,prior=TableFloatSide.Right);fail("Retained opposite-side lane must still refuse")}
                catch(error:UnsupportedFloatLayout){assertEquals("Native text exceeds the remaining float lane",error.message)}
            }
            assertEquals(before,original.toString())
            println("SD_OPPOSITE_LANE retained clear:none and clear:left native lane refusals")
            return
        }
        fun same(clear:FigureClear,prior:TableFloatSide?=null,later:TableFloatSide?=null,
            carried:List<NativeFloatExclusion> = emptyList()) {
            val a=build(FigureClear.None,prior,later,carried);val b=build(clear,prior,later,carried)
            assertEquals(a.text.toString(),b.text.toString());assertEquals(a.height,b.height)
            assertEquals(a.figures.map{it.bounds},b.figures.map{it.bounds})
            assertEquals(a.rectsForRange(0,a.text.length),b.rectsForRange(0,b.text.length))
            assertArrayEquals(image(a),image(b))
        }
        for(clear in listOf(FigureClear.Left,FigureClear.Right,FigureClear.Both))same(clear)
        // These original no-effect fixtures may encounter the same separate
        // native lane limit. Compare the baseline first; never grant a clear
        // pass merely because any exception occurred.
        fun sameOrRetainedLane(name:String,clear:FigureClear,prior:TableFloatSide?=null,later:TableFloatSide?=null,
            carried:List<NativeFloatExclusion> = emptyList()) {
            var originalError:UnsupportedFloatLayout?=null
            try {build(FigureClear.None,prior,later,carried)}catch(error:UnsupportedFloatLayout){originalError=error}
            if(originalError==null){same(clear,prior,later,carried);println("SD_CLEAR_PAIR $name exact geometry/paint");return}
            assertEquals("Native text exceeds the remaining float lane",originalError.message)
            try {build(clear,prior,later,carried);fail("Existing native lane refusal must remain")}
            catch(error:UnsupportedFloatLayout){assertEquals(originalError.message,error.message)}
            println("SD_CLEAR_PAIR $name retained native lane refusal")
        }
        sameOrRetainedLane("left-predecessor-clear-right",FigureClear.Right,prior=TableFloatSide.Left)
        sameOrRetainedLane("later-left-clear-left",FigureClear.Left,later=TableFloatSide.Left)
        sameOrRetainedLane("later-right-clear-both",FigureClear.Both,later=TableFloatSide.Right)
        val left=NativeFloatExclusion(TableFloatSide.Left,NativeFloatBounds(0f,0f,20f,30f))
        val right=NativeFloatExclusion(TableFloatSide.Right,NativeFloatBounds(300f,0f,320f,30f))
        sameOrRetainedLane("carried-right-clear-left",FigureClear.Left,carried=listOf(right))
        sameOrRetainedLane("carried-left-clear-right",FigureClear.Right,carried=listOf(left))
        for((clear,side) in listOf(FigureClear.Left to TableFloatSide.Left,FigureClear.Right to TableFloatSide.Right,
            FigureClear.Both to TableFloatSide.Left,FigureClear.Both to TableFloatSide.Right)) {
            for(incoming in listOf(false,true)) {
                try {
                    build(clear,prior=side.takeUnless{incoming},carried=if(incoming)listOf(if(side==TableFloatSide.Left)left else right)else emptyList())
                    fail("Matching predecessor must retain explicit clearance refusal")
                }catch(error:UnsupportedFloatLayout){assertEquals("In-flow figure clear needs a line-position constraint",error.message)}
            }
        }
        assertEquals(before,original.toString())
        println("SD_CLEAR_BOUNDARIES 3 unconditional geometry/paint pairs; 5 baseline-joined cases; 8 matching-exclusion refusals")
    }

    @Test fun realAlizeeNarrowAndWideRetainsCaptionAndAction() {
        val entry=entry();val before=entry.toString();val sourceFigure=figure(entry)
        val label="فائل:alizée.jpg";val caption="اَيلِيزي"
        assertEquals(label,sourceFigure.content.span.text);assertEquals(caption,sourceFigure.caption.joinToString(""){it.text+it.trail})
        val target="//commons.wikimedia.org/wiki/Special:UploadWizard?uselang=sd&wpDestFile=aliz%C3%A9e.jpg"
        assertEquals(target,sourceFigure.content.span.target)
        val output=System.getProperty("wikidict.whole.output")?.let(::File) ?: files.newFolder("sindhi-figure")
        val paused=ShadowChoreographer.isPaused();ShadowChoreographer.setPaused(true)
        val controller=Robolectric.buildActivity(ComponentActivity::class.java)
        var bitmap:Bitmap?=null
        try {
            val activity=controller.setup().visible().get();val width=mutableStateOf(320)
            val state=EntryReadingState();val external=mutableListOf<String>();val links=mutableListOf<EntryLink>()
            var observed=IntSize.Zero
            activity.setContent { MaterialTheme(colorScheme=lightColorScheme()) {
                val inherited=LocalWindowInfo.current
                val window=object:WindowInfo by inherited {override val containerSize=IntSize(width.value,1200)}
                CompositionLocalProvider(LocalWindowInfo provides window,LocalUriHandler provides object:UriHandler {
                    override fun openUri(uri:String){external+=uri}
                }) {
                    SideEffect{observed=window.containerSize}
                    key(width.value){EntryView(entry,false,{},onLink={links+=it},readingState=state,
                        settings=AppSettings(collapsePronunciation=false,collapseEtymology=false,
                            collapseOtherSections=false,collapseDetails=false,allowImages=false,allowAudio=false))}
                }
            } }
            val decor=activity.window.decorView
            fun frames() {
                if(bitmap?.width!=width.value){bitmap?.recycle();bitmap=Bitmap.createBitmap(width.value,1200,Bitmap.Config.ARGB_8888)}
                repeat(12){
                    Snapshot.sendApplyNotifications();var delivered=false
                    val callback=Choreographer.FrameCallback{delivered=true};val clock=Choreographer.getInstance()
                    clock.postFrameCallback(callback)
                    try{repeat(4){if(!delivered)ShadowLooper.idleMainLooper(16,MILLISECONDS)};check(delivered)}
                    finally{clock.removeFrameCallback(callback)}
                    decor.measure(View.MeasureSpec.makeMeasureSpec(width.value,View.MeasureSpec.EXACTLY),
                        View.MeasureSpec.makeMeasureSpec(1200,View.MeasureSpec.EXACTLY))
                    decor.layout(0,0,width.value,1200);bitmap!!.eraseColor(android.graphics.Color.WHITE);decor.draw(Canvas(bitmap!!))
                    ShadowLooper.idleMainLooper();Thread.sleep(1)
                }
            }
            fun views():List<Pair<NativeFloatTextView,FloatTextGeometry>> = buildList {
                fun visit(v:View){if(v is NativeFloatTextView)v.currentMeasuredGeometry?.let{add(v to it)}
                    if(v is ViewGroup)for(i in 0 until v.childCount)visit(v.getChildAt(i))};visit(decor)
            }
            fun semantic():List<SemanticsNode> = buildList {
                fun node(n:SemanticsNode){add(n);n.children.forEach(::node)}
                fun visit(v:View){if(v is ViewRootForTest)node(v.semanticsOwner.unmergedRootSemanticsNode)
                    if(v is ViewGroup)for(i in 0 until v.childCount)visit(v.getChildAt(i))};visit(decor)
            }
            for((pass,w) in listOf(320,640,320).withIndex()) {
                width.value=w;state.scroll.requestScrollToItem(0);ShadowLog.clear();frames()
                assertEquals(IntSize(w,1200),observed)
                val expectedTarget=MissingLinkTarget("","external_link",target,null)
                fun owners()=views().flatMap{(v,g)->g.nodes.filter{
                    it.kind==FloatInteractionKind.LINK && it.missingLinkPaint?.actionIdentity?.target==expectedTarget
                }.map{Triple(v,g,it)}}
                fun shown(view:View,box:RectF):Boolean {
                    val clip=android.graphics.Rect()
                    if(!view.isShown || !view.getLocalVisibleRect(clip) || !clip.contains(box.centerX().toInt(),box.centerY().toInt()))return false
                    val at=IntArray(2);val base=IntArray(2);view.getLocationInWindow(at);decor.getLocationInWindow(base)
                    val x=box.centerX()+at[0]-base[0];val y=box.centerY()+at[1]-base[1]
                    return x>=0f && x<w && y>=0f && y<1200f
                }
                fun reachable()=owners().any{(view,g,n)->n.bounds.any{it.width()>0f&&it.height()>0f&&shown(view,it)} &&
                    g.text.indexOf(caption).let{start->start>=0 && g.rectsForRange(start,start+caption.length).any{shown(view,it)}}}
                while(!reachable() && state.scroll.canScrollForward) {
                    val i=state.scroll.firstVisibleItemIndex;val o=state.scroll.firstVisibleItemScrollOffset
                    state.scroll.requestScrollToItem(i,o+500);frames()
                    check(i!=state.scroll.firstVisibleItemIndex||o!=state.scroll.firstVisibleItemScrollOffset||!state.scroll.canScrollForward)
                }
                File(output,"alizee-$pass-$w.png").outputStream().use{bitmap!!.compress(Bitmap.CompressFormat.PNG,100,it)}
                val warnings=ShadowLog.getLogsForTag("WikiDictLayout").map{it.msg}
                println("SD_ALIZEE width=$w css=${observed.width} warnings=$warnings owners=${owners().size} text="+views().map{it.second.text})
                assertEquals(emptyList<String>(),warnings)
                assertFalse(semantic().any{it.config.getOrNull(SemanticsProperties.Text).orEmpty().any{t->t.text=="Unable to display this layout."}})
                val owned=owners();assertEquals("Exactly one source missing-file action",1,owned.size)
                val (view,g,n)=owned.single();assertTrue(g.text.contains(caption));assertTrue(n.bounds.isNotEmpty())
                val isolatedLabel="\u2067$label\u2069"
                assertEquals("Original RTL label remains in its owned native range",isolatedLabel,g.text.subSequence(n.start,n.end).toString())
                assertEquals(isolatedLabel,n.label.toString())
                val action=checkNotNull(n.missingLinkPaint?.actionIdentity)
                assertEquals(expectedTarget,action.target)
                val occurrence=action.occurrence as NativeLinkOccurrenceIdentity
                assertEquals(sourceFigure.content.span,occurrence.span)
                assertEquals(0,occurrence.spanIndex);assertEquals(0,occurrence.start);assertEquals(label.length,occurrence.end)
                assertEquals(sourceFigure.tableCaptionLayout!!.missingLinkPaint,n.missingLinkPaint!!.fixedPolicy)
                assertEquals(1,views().count{it.second.text.contains(caption)})
                assertTrue("The action and caption intersect the painted viewport",reachable())
                val box=n.bounds.first{it.width()>0f&&it.height()>0f&&shown(view,it)}
                assertEquals(n.id,g.interactionNodeAt(box.centerX(),box.centerY())?.id)
                val captionStart=g.text.indexOf(caption);assertTrue(captionStart>=0)
                val captionRects=g.rectsForRange(captionStart,captionStart+caption.length)
                val at=IntArray(2);val base=IntArray(2);view.getLocationInWindow(at);decor.getLocationInWindow(base)
                val painted=captionRects.any { rect ->
                    val left=maxOf(0,kotlin.math.floor(rect.left+at[0]-base[0]).toInt())
                    val right=minOf(w,kotlin.math.ceil(rect.right+at[0]-base[0]).toInt())
                    val top=maxOf(0,kotlin.math.floor(rect.top+at[1]-base[1]).toInt())
                    val bottom=minOf(1200,kotlin.math.ceil(rect.bottom+at[1]-base[1]).toInt())
                    (top until bottom).any{y->(left until right).any{x->val pixel=bitmap!!.getPixel(x,y)
                        kotlin.math.abs(android.graphics.Color.red(pixel)-32)<=8 &&
                        kotlin.math.abs(android.graphics.Color.green(pixel)-33)<=8 &&
                        kotlin.math.abs(android.graphics.Color.blue(pixel)-34)<=8}}
                }
                assertTrue("Original caption foreground has real ink in its visible native ranges",painted)
                val old=external.size;val down=SystemClock.uptimeMillis()
                for((action,time) in listOf(MotionEvent.ACTION_DOWN to down,MotionEvent.ACTION_UP to down+16)) {
                    val event=MotionEvent.obtain(down,time,action,box.centerX(),box.centerY(),0);event.source=InputDevice.SOURCE_TOUCHSCREEN
                    try{view.dispatchTouchEvent(event)}finally{event.recycle()}
                }
                assertEquals(listOf(if(target.startsWith("//"))"https:$target" else target),external.drop(old))
                assertEquals(emptyList<EntryLink>(),links);assertEquals(before,entry.toString())
            }
        }finally{controller.pause().stop().destroy();bitmap?.recycle();ShadowChoreographer.setPaused(paused)}
    }
}
