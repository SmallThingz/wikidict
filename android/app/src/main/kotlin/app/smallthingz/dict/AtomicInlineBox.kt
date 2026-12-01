package app.smallthingz.dict

/** DPRa 0x04000000. A source inline-block, separate from fixed-size atomic_layout. */
data class AtomicInlineBox(val nowrap: Boolean, val textAlign: InlineBoxOverlayTextAlign? = null,
    val shadow: AtomicInlineBoxShadow? = null) {
    init { require(nowrap && (textAlign == null || textAlign == InlineBoxOverlayTextAlign.Left)) {
        "Atomic action box requires a proved unbroken left-aligned interior"
    } }
}

data class AtomicInlineBoxShadow(val xPx: Float, val yPx: Float, val blurPx: Float,
    val spreadPx: Float, val alpha: Float, val color: String) {
    init {
        require(listOf(xPx, yPx, blurPx, spreadPx).all { it.isFinite() && kotlin.math.abs(it) <= 1024f } &&
            blurPx >= 0f && alpha.isFinite() && alpha in 0f..1f && Regex("#[0-9a-f]{6}").matches(color)) {
            "Invalid atomic box shadow"
        }
    }
}

internal fun validAtomicActionChild(span: Span): Boolean = span.ruby == null &&
    span.inlineBoxGroup == null && span.inlinePaddingGroup == null && span.inlineActionGroup == null &&
    span.clippedAbsolute == null && (if (span.audioControl != null) span.audioControl.iconOnly else validRubyBodyChild(span))

/** Exact byte spelling of the source title; '+' is never form-decoded to a space. */
internal fun validPhonosCreditDestination(target: String, title: String?): Boolean {
    if (title == null || title.indexOf(':') !in 1 until title.lastIndex ||
        target.any { it in "?#\\\r\n\t " }) return false
    val prefix = Regex("^https://[a-z][a-z0-9]*(?:-[a-z0-9]+)*\\.wiktionary\\.org/wiki/").find(target) ?: return false
    val path = target.substring(prefix.value.length).toByteArray(Charsets.UTF_8)
    val expected = title.toByteArray(Charsets.UTF_8)
    var at = 0
    for (raw in expected) {
        if (at == path.size) return false
        var byte = path[at++].toInt() and 255
        if (byte == 37) {
            if (path.size-at < 2) return false
            val high = path[at++].toInt().toChar().digitToIntOrNull(16) ?: return false
            val low = path[at++].toInt().toChar().digitToIntOrNull(16) ?: return false
            byte = high * 16 + low
        }
        val wanted = raw.toInt() and 255
        if ((if (byte == 95) 32 else byte) != (if (wanted == 95) 32 else wanted)) return false
    }
    return at == path.size
}
