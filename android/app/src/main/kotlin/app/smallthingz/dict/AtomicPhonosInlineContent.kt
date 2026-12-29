package app.smallthingz.dict

import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.text.TextPaint
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.text.InlineTextContent
import androidx.compose.foundation.text.appendInlineContent
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.layout.AlignmentLine
import androidx.compose.ui.layout.FirstBaseline
import androidx.compose.ui.layout.LastBaseline
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.SubcomposeLayout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.Placeholder
import androidx.compose.ui.text.PlaceholderVerticalAlign
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.BaselineShift
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.sp
import kotlin.math.ceil
import kotlin.math.roundToInt

/** The original group is one paragraph item. Only its two children own actions.
 * Placeholder alternate text is the real credit, not an invented playback label. */
@Composable
internal fun AtomicPhonosInlineContent(source: List<Span>, modifier: Modifier, weight: FontWeight?,
    style: TextStyle, owners: MediaOwners, settings: AppSettings, onLink: (EntryLink) -> Unit) {
    val density = LocalDensity.current
    val edition = LocalEntryEdition.current
    val contexts = checkNotNull(rubyStyledTextContexts(source, weight, style))
    val atoms = source.indices.filter { source[it].inlineBoxGroup?.atomic != null }
    val ordinary = source.map { if (it.inlineBoxGroup?.atomic == null)
        styledTextAnnotation(listOf(it), weight, style, onLink) else null }
    val bodySize = MaterialTheme.typography.bodyLarge.fontSize
    val childStyles = atoms.associateWith { i -> contexts.groups.getValue("ruby/spans/$i").style }
    SubcomposeLayout(modifier) { constraints ->
        val children = atoms.associateWith { i ->
            subcompose("atomic-$i") {
                AtomicPhonosBox(source[i], childStyles.getValue(i), bodySize, owners, settings, edition,
                    onLink, "atomic-inline-box-$i")
            }.single().measure(Constraints())
        }
        val ranges = mutableMapOf<Int, Int>()
        val placeholders = mutableMapOf<String, InlineTextContent>()
        val text = buildAnnotatedString {
            for (i in source.indices) {
                val child = children[i]
                if (child == null) append(checkNotNull(ordinary[i])) else {
                    val baseline = child[LastBaseline]
                    require(baseline != AlignmentLine.Unspecified && baseline in 0..child.height)
                    val height = child.height
                    // TextCenter supplies a finite band. The private replacement's
                    // baseline shift gives that band the child's actual ascent/descent.
                    // This font paints no glyph and never alters a source run.
                    val paint = TextPaint().apply {
                        typeface = Typeface.DEFAULT
                        textSize = with(density) { 1.sp.toPx() }
                    }
                    val fm = paint.fontMetricsInt
                    val ascent = fm.ascent - maxOf(0, height - (fm.descent - fm.ascent)) / 2
                    val shift = -baseline - ascent
                    val ratio = shift.toFloat() / paint.ascent()
                    val start = length
                    appendInlineContent("atomic-$i", rubyBaseText(checkNotNull(source[i].inlineBoxGroup).spans))
                    ranges[i] = start
                    addStyle(SpanStyle(fontFamily = FontFamily.Default, fontSize = 1.sp,
                        fontWeight = FontWeight.Normal, fontStyle = FontStyle.Normal,
                        letterSpacing = 0.sp, baselineShift = BaselineShift(ratio)), start, length)
                    placeholders["atomic-$i"] = InlineTextContent(Placeholder(
                        with(density) { child.width.toSp() }, with(density) { height.toSp() },
                        PlaceholderVerticalAlign.TextCenter)) { Box(Modifier) }
                }
            }
        }
        var result: TextLayoutResult? = null
        val paragraph = subcompose("paragraph") {
            Text(text, style = style, inlineContent = placeholders,
                onTextLayout = { result = it })
        }.single().measure(constraints.copy(minHeight = 0))
        val layout = checkNotNull(result) { "Atomic paragraph did not publish its actual text layout" }
        val positions = atoms.mapIndexed { rank, i ->
            val rect = checkNotNull(layout.placeholderRects[rank]) { "Atomic owner was truncated" }
            val child = children.getValue(i)
            val y = layout.getLineBaseline(layout.getLineForOffset(ranges.getValue(i))) - child[LastBaseline]
            require(y >= -1f && y + child.height <= paragraph.height + 1f) {
                "Atomic paragraph lost its child ascent/descent"
            }
            Triple(i, rect.left, y)
        }
        layout(paragraph.width, paragraph.height, mapOf(
            FirstBaseline to paragraph[FirstBaseline], LastBaseline to paragraph[LastBaseline])) {
            paragraph.place(0, 0)
            positions.forEach { (i, x, y) ->
                children.getValue(i).placeWithLayer(x.roundToInt(), y.roundToInt()) {
                    translationX = x - x.roundToInt(); translationY = y - y.roundToInt()
                }
            }
        }
    }
}

@Composable
private fun AtomicPhonosBox(owner: Span, style: TextStyle, bodySize: androidx.compose.ui.unit.TextUnit,
    owners: MediaOwners, settings: AppSettings, edition: String, onLink: (EntryLink) -> Unit, tag: String) {
    val box = checkNotNull(owner.inlineBoxGroup)
    val atomic = checkNotNull(box.atomic)
    val density = LocalDensity.current
    val lineHeight = when (val value = owner.inlineStyle?.lineHeight) {
        null -> style.lineHeight
        is InlineLineHeight.FontRelative -> rubyFontSnapshotStyle(value.font, style).fontSize * value.factor
        is InlineLineHeight.Computed -> with(density) {
            cellTextMetricPixels(value.value.value, value.value.fontScaleBasis, bodySize, density, LocalCssPixelTextZoom.current).toSp()
        }
    }
    val ownerStyle = style.copy(lineHeight = lineHeight)
    val em = with(density) { style.fontSize.toPx() }
    fun length(value: StyleLength) = value.value * if (value.unit == StyleLengthUnit.Px) density.density else em
    fun border(value: InlineBoxBorderEdge): NativeInlineBoxBorder = when (value) {
        InlineBoxBorderEdge.None, InlineBoxBorderEdge.Hidden -> NativeInlineBoxBorder(0f, 0)
        else -> {
            val (width, color) = when (value) {
                is InlineBoxBorderEdge.Solid -> value.width to value.color
                is InlineBoxBorderEdge.Dotted -> value.width to value.color
                is InlineBoxBorderEdge.Dashed -> value.width to value.color
                else -> error("Unknown atomic border")
            }
            val ink = when (color) {
                InlineBoxColor.CurrentColor -> canonicalColorArgb(owner.foreground)?.toInt() ?: android.graphics.Color.BLACK
                InlineBoxColor.Transparent -> 0
                is InlineBoxColor.Rgb -> checkNotNull(canonicalColorArgb(color.value)).toInt()
                is InlineBoxColor.LightDark -> error("Atomic themed border lacks its proved owner")
            }
            NativeInlineBoxBorder(length(width), ink, value is InlineBoxBorderEdge.Dotted, value is InlineBoxBorderEdge.Dashed)
        }
    }
    val borders = NativeInlineBoxBorders(border(box.border.top), border(box.border.right), border(box.border.bottom), border(box.border.left))
    val top = length(box.padding.top) + borders.top.width
    val bottom = length(box.padding.bottom) + borders.bottom.width
    val left = length(box.padding.left) + borders.left.width
    val right = length(box.padding.right) + borders.right.width
    val radius = box.radius
    val background = canonicalColorArgb(owner.background)?.toInt() ?: 0
    val modifier = Modifier.testTag(tag).drawBehind {
        val canvas = drawContext.canvas.nativeCanvas
        val rect = RectF(0f, 0f, size.width, size.height)
        val r = when (radius?.unit) {
            StyleWidthUnit.Px -> radius.value * density.density
            StyleWidthUnit.Percent -> minOf(size.width, size.height) * radius.value / 100f
            else -> 0f
        }.coerceAtMost(minOf(size.width, size.height) / 2f)
        atomic.shadow?.let { shadow ->
            val p = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = background
                setShadowLayer(shadow.blurPx * density.density, shadow.xPx * density.density,
                    shadow.yPx * density.density, (checkNotNull(canonicalColorArgb(shadow.color)).toInt() and 0xffffff) or
                        ((shadow.alpha * 255).roundToInt() shl 24))
            }
            val spread = shadow.spreadPx * density.density
            val bounds = RectF(-spread, -spread, size.width + spread, size.height + spread)
            canvas.drawRoundRect(bounds, r + spread, r + spread, p)
        }
        if (radius != null) {
            // Reuse the native unsplit contour, including dotted borders and
            // independent percentage radii. The atom has exactly one fragment.
            val slice = nativeInlineBoxEllipseSlices(listOf(NativeFloatBounds(0f, 0f, size.width, size.height)),
                false, if (radius.unit == StyleWidthUnit.Px) radius.value * density.density else radius.value,
                radius.unit == StyleWidthUnit.Percent, borders.top.width).single()
            NativeInlineBoxEllipseDecoration(slice.shape, borders.top.dotted).slice(slice)
                .paint(canvas, background, checkNotNull(borders.top.color))
        } else {
            canvas.drawRect(rect, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = background })
            NativeInlineBoxBorderPaint(rect, borders).paint(canvas) { checkNotNull(it.color) }
        }
    }
    Layout(modifier = modifier, content = {
        Row {
            // The declaring inline-block contributes its own empty line strut.
            Text("", Modifier.alignByBaseline(), style = ownerStyle)
            val play = box.spans[0]
            Box(Modifier.alignByBaseline()) {
                MediaView(checkNotNull(owners.media(play)), settings, showFileName = false, edition = edition,
                    showCaption = false, audioControl = play.audioControl, phonosSource = play, phonosStyle = ownerStyle)
            }
            val credit = box.spans[1]
            val creditLine = when (val value = credit.inlineStyle?.lineHeight) {
                null -> style.lineHeight
                is InlineLineHeight.FontRelative -> rubyFontSnapshotStyle(value.font, style).fontSize * value.factor
                is InlineLineHeight.Computed -> with(density) {
                    cellTextMetricPixels(value.value.value, value.value.fontScaleBasis, bodySize, density, LocalCssPixelTextZoom.current).toSp()
                }
            }
            Text(styledTextAnnotation(listOf(credit), null, style, onLink),
                Modifier.alignByBaseline().testTag("$tag-credit"),
                style = style.copy(lineHeight = creditLine), softWrap = false, maxLines = 1)
        }
    }) { measurables, _ ->
        val child = measurables.single().measure(Constraints())
        val baseline = child[LastBaseline]
        require(baseline != AlignmentLine.Unspecified)
        val w = ceil(left + child.width + right).toInt()
        val h = ceil(top + child.height + bottom).toInt()
        layout(w, h, mapOf(FirstBaseline to ceil(top + baseline).toInt(), LastBaseline to ceil(top + baseline).toInt())) {
            child.placeWithLayer(left.roundToInt(), top.roundToInt()) {
                translationX = left-left.roundToInt(); translationY = top-top.roundToInt()
            }
        }
    }
}
