package app.smallthingz.dict

import java.io.ByteArrayOutputStream
import org.junit.Assert.*
import org.junit.Test

/** Synthetic contract controls. These bytes are not a retained AY dictionary record. */
class ContainerStaticRadiusTest {
    private fun px(value: Float) = StyleLength(StyleLengthUnit.Px, value)
    private fun rounded(radius: Float = 12f): ContainerStyle {
        val pad = px(3f)
        return ContainerStyle(padding = StyleEdges(pad, pad, pad, pad),
            background = ContainerColor.Rgb("#ffffff"),
            border = ContainerBorder.Solid(px(1f), ContainerColor.Rgb("#000000")),
            cornerRadiusPx = radius)
    }

    @Test fun authoredRadiusKeepsTheExistingNarrowStaticContract() {
        for (radius in listOf(0f, -0f, 12f, 16777215f)) {
            val style = rounded(radius)
            assertEquals(radius.toRawBits(), checkNotNull(style.cornerRadiusPx).toRawBits())
            assertTrue(style.requiresPositionedContainers())
            assertEquals(style, style.atViewport(300f).box)
        }
        assertFalse(rounded().copy(cornerRadiusPx = null).requiresPositionedContainers())
        assertEquals(0f, rounded().copy(layout = ContainerLayout.Flow,
            textAlign = CellTextAlign.Center, ownerFontScale = 0f).ownerFontScale!!, 0f)
        for (bad in listOf(-1f, .5f, 16777216f, Float.NaN,
                Float.POSITIVE_INFINITY, Float.NEGATIVE_INFINITY))
            assertThrows(IllegalArgumentException::class.java) { rounded(bad) }
        val style = rounded()
        val em = StyleLength(StyleLengthUnit.Em, 1f)
        val invalid: List<() -> ContainerStyle> = listOf(
            { style.copy(padding = null) },
            { style.copy(padding = StyleEdges(em, em, em, em)) },
            { style.copy(background = ContainerColor.Transparent) },
            { style.copy(border = ContainerBorder.None) },
            { style.copy(border = ContainerBorder.Solid(em, ContainerColor.Rgb("#000000"))) },
            { style.copy(border = ContainerBorder.Solid(px(1f), ContainerColor.Transparent)) },
            { style.copy(layout = ContainerLayout.FlexRow) },
            { style.copy(width = ContainerWidth.Auto) },
            { style.copy(maxWidth = ContainerMaxWidth.None) },
            { style.copy(overflow = ContainerOverflow.Hidden) },
            { style.copy(positioning = ContainerPositioning.RelativeAuto) },
            { style.copy(height = px(10f)) },
            { style.copy(minHeight = px(0f)) },
            { style.copy(textWrap = TextWrap.NoWrap) })
        invalid.forEach { change -> assertThrows(IllegalArgumentException::class.java) { change() } }
        assertFalse(validFigureViewportWrapper(style))
        assertFalse(validFigureCaptionBefore(style))
    }

    @Test fun syntheticPositionedShapeKeepsExactFlagsScalarsAndBody() {
        for (radius in listOf(0f, 12f, 16777215f)) {
            val owner = decode(fixture(radius)).sections.single().blocks.single().container!!
            assertEquals(rounded(radius), owner.style)
            assertEquals("retained child", owner.blocks.single().spans.single().text)
        }
        for (shape in listOf(0, 1, 3, 4, 8, 16, 255))
            assertThrows(IllegalArgumentException::class.java) { decode(fixture(12f, shape = shape)) }
        for (bad in listOf(-1f, .5f, 16777216f, Float.NaN,
                Float.POSITIVE_INFINITY, Float.NEGATIVE_INFINITY))
            assertThrows(IllegalArgumentException::class.java) { decode(fixture(bad)) }
        assertThrows(IllegalArgumentException::class.java) { decode(fixture(12f, extension = 0x30)) }
        // A declared positioned capability without any owned operand still fails its census.
        assertThrows(IllegalArgumentException::class.java) { decode(fixture(null)) }
        val bytes = fixture(12f)
        for (end in bytes.indices)
            assertThrows(Exception::class.java) { decode(bytes.copyOf(end)) }
        assertThrows(IllegalArgumentException::class.java) { decode(bytes + byteArrayOf(0)) }
        // The old unrounded M body has no new header or extension, and retains identical text.
        val old = decode(fixture(null, version = 77)).sections.single().blocks.single().container!!
        assertEquals(rounded().copy(cornerRadiusPx = null), old.style)
        assertEquals("retained child", old.blocks.single().spans.single().text)
    }

    @Test fun transientSizingDoesNotRevalidateRadiusAsAuthoredWidthOrLoseSourcePaint() {
        val source = rounded()
        val resolved = source.atViewport(200f)
        val plain = source.copy(cornerRadiusPx = null).atViewport(200f)
        val intrinsic = ContainerWidths(20f, 80f)
        for (maximum in listOf(false, true))
            assertEquals(containerFlexIntrinsicContribution(plain, intrinsic, 1f, 16f, maximum),
                containerFlexIntrinsicContribution(resolved, intrinsic, 1f, 16f, maximum), 0f)
        assertEquals(containerFlexMeasure(plain, 200f, intrinsic, 1f, 16f),
            containerFlexMeasure(resolved, 200f, intrinsic, 1f, 16f))
        for (alignment in listOf(ContainerAlignItems.Start, ContainerAlignItems.Stretch)) {
            val policy = NativeFlexColumnPolicy(alignment)
            assertEquals(containerFlexColumnMeasure(plain, 200f, intrinsic, 1f, 16f, policy),
                containerFlexColumnMeasure(resolved, 200f, intrinsic, 1f, 16f, policy))
        }
        assertEquals(source, resolved.box)
        assertEquals(12f, source.cornerRadiusPx!!, 0f)
        assertThrows(IllegalArgumentException::class.java) { source.copy(width = ContainerWidth.Auto) }
        assertThrows(IllegalArgumentException::class.java) { source.copy(maxWidth = ContainerMaxWidth.None) }
    }

    private fun decode(bytes: ByteArray) =
        BlobDecoder.decode(bytes, "synthetic radius", "language", "Synthetic", "en")

    private class Wire(val version: Int) {
        val out = ByteArrayOutputStream()
        fun byte(value: Int) { out.write(value) }
        fun short(value: Int) { byte(value); byte(value ushr 8) }
        fun int(value: Int) { repeat(4) { byte(value ushr (8 * it)) } }
        fun float(value: Float) = int(value.toRawBits())
        fun text(value: String) { val raw = value.encodeToByteArray(); int(raw.size); out.write(raw) }
        fun length(value: Float) { byte(0); float(value) }
        fun span(value: String) {
            byte(0); byte(0); byte(0); text(value); repeat(6) { text("") }
            repeat(if (version == 77) 6 else 9) { byte(0) } // Z adds ruby, padding and action presence
        }
        fun blockPrefix(kind: Int, value: String? = null) {
            byte(kind); byte(0); byte(0); int(if (value == null) 0 else 1)
            value?.let(::span)
            byte(0); text(""); text(""); byte(0); text(""); text("")
            repeat(4) { byte(0) } // alignment, style, figure, flow
        }
    }

    private fun fixture(radius: Float?, shape: Int = 2, extension: Int = 0x10,
        version: Int = 90): ByteArray = Wire(version).apply {
        require(version == 77 || version == 90)
        byte(68); byte(80); byte(82); byte(version)
        if (version == 90) short(0x0100)
        int(0) // display spans
        int(1); byte(2); text("Synthetic"); text(""); text(""); int(1)
        blockPrefix(13)
        int(2 or 1024 or 2048)
        repeat(4) { length(3f) }
        byte(1); text("#ffffff")
        byte(1); length(1f); byte(1); text("#000000")
        if (version == 90) {
            byte(if (radius == null) 0 else extension)
            if (radius != null) { byte(shape); float(radius) }
        }
        int(1); blockPrefix(0, "retained child")
        repeat(5) { int(0) } // preamble, lexemes, other sections, references, media
        if (version >= 80) byte(0) // legacy feature census
    }.out.toByteArray()
}
