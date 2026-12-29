package app.smallthingz.dict

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import org.junit.Assert.*
import org.junit.Test

/** Caption disclosure controls. Literal bytes, not a shared-encoder fixture or UI proof. */
class TableCaptionDisclosureContractTest {
    private val captionBit = 0x80000000L
    private fun text(value: String) = Span("text", value)
    private fun policy(collapsed: Boolean = true) = TableCaptionDisclosure(collapsed, "прикажи", "собери")
    private fun sourceRows() = listOf(
        listOf(Cell(listOf(Span("link", "r0", "Target0")), true, 1, 1)),
        listOf(Cell(listOf(Span("link", "r1", "Target1")), false, 1, 1)))
    private fun model(value: TableCaptionDisclosure? = policy()) =
        Table(listOf(text("Caption")), sourceRows(), captionDisclosure = value)
    private fun read(bytes: ByteArray) = BlobDecoder.decode(bytes, "Caption", "language", "Macedonian", "mk")
    private fun tables(bytes: ByteArray) = read(bytes).sections.single().blocks.map { it.table }
    private fun invalid(label: String, action: () -> Any?) = assertTrue(label, runCatching(action).isFailure)
    private fun reject(label: String, bytes: ByteArray) = invalid(label) { read(bytes) }
    private fun changed(bytes: ByteArray, at: Int, value: Int) = bytes.copyOf().also { it[at] = value.toByte() }
    private fun changed32(bytes: ByteArray, at: Int, value: Long) = bytes.copyOf().also { result ->
        repeat(4) { result[at + it] = (value ushr (8 * it)).toByte() }
    }

    /** Only the existing plain Table payload and exact 0x40 tail; intentionally allows negatives. */
    private data class Spec(val marker: Int = 0x40, val caption: List<String> = listOf("Caption"),
        val rich: List<String>? = null, val rows: Int = 2, val cells: Int = 1,
        val collapsed: Int = 1, val expand: String = "прикажи", val collapse: String = "собери",
        val child: Spec? = null, val inline: Boolean = false, val minimumWidth: Float? = null,
        val rowsHidden: Long = 640L)

    // Framing follows retained RubyModelCodecTest.Wire; this writer has no production encoder dependency.
    private class Wire(private val version: Char = 'a', private val features: Long = 0x80000000L) {
        private val out = ByteArrayOutputStream()
        val at = linkedMapOf<String, Int>()
        private fun mark(name: String) { check(at.put(name, out.size()) == null) }
        private fun byte(value: Int) { out.write(value) }
        private fun u16(value: Int) { repeat(2) { byte(value ushr (8 * it)) } }
        private fun u32(value: Long) { repeat(4) { byte((value ushr (8 * it)).toInt()) } }
        private fun string(value: String, label: String? = null) {
            if (label != null) mark(label)
            val bytes = value.encodeToByteArray(); u32(bytes.size.toLong())
            if (label != null) mark("$label.bytes")
            out.write(bytes)
        }
        private fun span(value: String, target: String = "") {
            byte(if (target.isEmpty()) 0 else 1); byte(0); byte(0)
            string(value); string(target); repeat(5) { string("") }
            repeat(6) { byte(0) } // foreground, background, font fields, image, fragment, tooltip
            if (version == 'a') repeat(3) { byte(0) } // ruby, padding, action
        }
        private fun spans(values: List<String>) { u32(values.size.toLong()); values.forEach { span(it) } }
        private fun prefix(kind: Int, words: List<String> = emptyList()) {
            byte(kind); byte(0); byte(0); spans(words); byte(0); string(""); string("")
        }
        private fun blockTail() { string(""); string(""); repeat(4) { byte(0) } }
        private fun paragraph(value: String) { prefix(0, listOf(value)); byte(0); blockTail() }
        private fun table(spec: Spec?, label: String) {
            mark("$label.marker")
            if (spec == null) { byte(0); mark("$label.end"); return }
            byte(spec.marker); byte(0) // unchanged ordinary geometry, no hints
            spans(spec.caption); u32(spec.rows.toLong())
            repeat(spec.rows) { row ->
                u32(spec.cells.toLong())
                repeat(spec.cells) { cell ->
                    byte(if (row == 0) 1 else 0); u16(1); u16(1); byte(0)
                    val child = if (row == spec.rows - 1 && cell == 0) spec.child else null
                    u32(if (child == null) 1L else 0L)
                    if (child == null) span("r$row", "Target$row")
                    table(child, "$label.r$row.c$cell.child")
                    byte(0); byte(0) // no cell blocks or style
                }
            }
            when {
                spec.inline -> { byte(1); byte(0); byte(1); byte(2) } // existing InlineTable display
                spec.minimumWidth != null -> {
                    byte(1); byte(0); byte(64); byte(0)
                    u32(spec.minimumWidth.toRawBits().toLong() and 0xffff_ffffL)
                }
                else -> byte(0)
            }
            byte(if (spec.rich == null) 0 else 1)
            spec.rich?.let { words -> u32(words.size.toLong()); words.forEach { paragraph(it) } }
            mark("$label.tail")
            if (spec.marker == 0x40) {
                mark("$label.collapsed"); byte(spec.collapsed)
                string(spec.expand, "$label.expand"); string(spec.collapse, "$label.collapse")
            }
            if (spec.marker and 0x20 != 0) u32(spec.rowsHidden)
            if (spec.marker == 0x41) {
                u32(0); u32(0); byte(spec.collapsed)
                string(spec.expand); string(spec.collapse); string("legacy")
                repeat(spec.rows) { byte(if (it == 0) 0 else 2) }
            }
            mark("$label.end")
        }
        fun tableBytes(spec: Spec): ByteArray { table(spec, "table"); return out.toByteArray() }
        fun document(vararg specs: Spec?): ByteArray {
            out.write("DPR$version".encodeToByteArray())
            if (version == 'a') u32(features) else check(version == 'M')
            u32(0); u32(1); byte(2); string("Caption"); string(""); string("")
            u32(specs.size.toLong())
            specs.forEachIndexed { index, spec ->
                prefix(if (spec == null) 0 else 12); table(spec, "table$index"); blockTail()
            }
            repeat(5) { u32(0) } // preamble, lexemes, other sections, references, media
            if (version == 'a') byte(0) // existing P feature byte, no features
            return out.toByteArray()
        }
    }

    @Test fun modelRetainsAllOriginalRowsHeadersAndActionsInBothInitialStates() {
        for (collapsed in listOf(false, true)) {
            val original = model(policy(collapsed))
            val spans = mutableListOf<Span>()
            original.visitSpans { spans.addAll(it) }
            assertEquals(listOf("Caption", "r0", "r1"), spans.map { it.text })
            assertEquals(listOf("Target0", "Target1"), spans.filter { it.kind == "link" }.map { it.target })
            assertTrue(original.rows[0][0].header); assertFalse(original.rows[1][0].header)
            assertSame(original.rows[1][0].spans.single(), spans.last())
            assertEquals(policy(collapsed), original.captionDisclosure)
            assertNull(original.disclosure) // no fabricated header owner or rowModes
        }
        val bew = TableCaptionDisclosure(true, "Tèmprakin", "Gulung")
        assertEquals("Tèmprakin", model(bew).captionDisclosure!!.expandLabel)
        assertEquals("Gulung", model(bew).captionDisclosure!!.collapseLabel)
    }

    @Test fun modelRequiresRealFlatOrRichCaptionAndPhysicalCellsAtDeepValidationToo() {
        val original = model()
        val paragraph = Block("paragraph", 0, listOf(text("Rich caption")))
        assertEquals(listOf(paragraph), original.copy(caption = emptyList(), captionBlocks = listOf(paragraph)).captionBlocks)
        invalid("no caption") { original.copy(caption = emptyList()) }
        invalid("empty rich caption") { original.copy(caption = emptyList(), captionBlocks = emptyList()) }
        invalid("two caption owners") { original.copy(captionBlocks = listOf(paragraph)) }
        invalid("no rows") { original.copy(rows = emptyList()) }
        invalid("only empty rows") { original.copy(rows = listOf(emptyList())) }
        // Null absence keeps ordinary empty Table semantics.
        assertNull(Table(emptyList(), emptyList()).captionDisclosure)
        val mutableCaption = mutableListOf(text("Caption"))
        val retained = original.copy(caption = mutableCaption)
        mutableCaption.clear()
        invalid("visitor revalidates caption owner") { retained.visitSpans { } }
        val mutableRows = sourceRows().toMutableList()
        val retainedRows = original.copy(rows = mutableRows)
        mutableRows.clear()
        invalid("visitor revalidates cells") { retainedRows.visitSpans { } }
    }

    @Test fun modelRejectsSameTablePoliciesWithoutChangingIndependentOwners() {
        val original = model()
        val legacy = TableDisclosure(0, 0, listOf(TableRowMode.Always, TableRowMode.Expanded),
            true, "show old", "hide old", "legacy")
        assertNotNull(original.copy(captionDisclosure = null, disclosure = legacy).disclosure)
        invalid("header and caption policy on same Table") { original.copy(disclosure = legacy) }
        invalid("rows-hidden and caption policy") { original.copy(rowsHiddenMaxWidthPx = 640) }
        invalid("inline Table") { original.copy(style = TableStyle(display = TableDisplay.InlineTable)) }
        val zero = StyleLength(StyleLengthUnit.Px, 0f)
        val box = TableStyle(width = StyleWidth(StyleWidthUnit.Px, 120f),
            marginValues = ContainerMargins(ContainerMargin.Length(zero), ContainerMargin.Auto,
                ContainerMargin.Length(zero), ContainerMargin.Auto), containingDirection = TableContainingDirection.Ltr)
        val viewport = TableBlockViewport(640, box, ContainerBoxSizing.ContentBox,
            StyleWidth(StyleWidthUnit.Percent, 100f), TableStyle(collapse = TableCollapse.Collapse),
            TableContainingDirection.Ltr, "mk")
        assertNotNull(original.copy(captionDisclosure = null, blockViewport = viewport).blockViewport)
        invalid("independent block viewport") { original.copy(blockViewport = viewport) }
        val float = TableFloatViewport(640, TableContainingDirection.Ltr, TableContainingDirection.Ltr, "mk")
        val floating = Table(emptyList(), sourceRows(), style = TableStyle(floatSide = TableFloatSide.Right,
            margins = StyleEdges(zero, zero, zero, zero)), floatViewport = float)
        assertNotNull(floating.floatViewport)
        invalid("independent float viewport") { floating.copy(caption = original.caption, captionDisclosure = policy()) }
    }

    @Test fun labelsMatchSharedUtf8ControlDomainWithoutInventingTrimmingOrDecoration() {
        for (bad in listOf("", "a\u0000b", "a\nb", "a\u007fb", "\ud800", "\udc00")) {
            invalid("expand label $bad") { TableCaptionDisclosure(true, bad, "collapse") }
            invalid("collapse label $bad") { TableCaptionDisclosure(true, "expand", bad) }
        }
        assertEquals(" ", TableCaptionDisclosure(true, " ", "\u00a0").expandLabel)
        assertEquals("прикажи", policy().expandLabel)
        assertEquals("собери", policy().collapseLabel)
    }

    @Test fun exact40DPRa31DecodesFlatAndRichCaptionsAndBothStatesWithoutRowProjection() {
        for (collapsed in listOf(0, 1)) {
            for (spec in listOf(Spec(collapsed = collapsed),
                Spec(collapsed = collapsed, caption = emptyList(), rich = listOf("Rich caption")),
                Spec(collapsed = collapsed, expand = "Tèmprakin", collapse = "Gulung"))) {
                val decoded = tables(Wire().document(spec)).single()!!
                assertEquals(TableCaptionDisclosure(collapsed == 1, spec.expand, spec.collapse), decoded.captionDisclosure)
                assertEquals(sourceRows(), decoded.rows)
                assertEquals(spec.caption, decoded.caption.map { it.text })
                assertEquals(spec.rich, decoded.captionBlocks?.map { it.spans.single().text })
                assertNull(decoded.disclosure)
            }
        }
    }

    @Test fun mixedRecordKeepsLegacy41OrdinaryAbsentAndRowsHiddenPayloadsIndependent() {
        val legacy = Spec(marker = 0x41, expand = "old expand", collapse = "old collapse")
        val specs = arrayOf(null, Spec(marker = 1), legacy, Spec(), Spec(marker = 0x21),
            Spec(marker = 1, minimumWidth = 24f))
        val wire = Wire(features = captionBit or 512L)
        val bytes = wire.document(*specs)
        val decoded = tables(bytes)
        assertNull(decoded[0]); assertNull(decoded[1]!!.captionDisclosure)
        val old = tables(Wire('M', 0).document(legacy)).single()!!
        assertEquals(old, decoded[2]); assertNull(decoded[2]!!.captionDisclosure)
        assertEquals(listOf(TableRowMode.Always, TableRowMode.Expanded), decoded[2]!!.disclosure!!.rowModes)
        assertEquals(policy(), decoded[3]!!.captionDisclosure)
        assertNull(decoded[4]!!.captionDisclosure); assertEquals(640L, decoded[4]!!.rowsHiddenMaxWidthPx)
        assertEquals(StyleWidth(StyleWidthUnit.Px, 24f), decoded[5]!!.style!!.minWidth)
        assertEquals(wire.at.getValue("table1.tail"), wire.at.getValue("table1.end"))
        val end = wire.at.getValue("table1.end")
        reject("no uniform null suffix on ordinary Table", bytes.copyOfRange(0, end) + byteArrayOf(0) + bytes.copyOfRange(end, bytes.size))
        reject("whole record must be consumed", bytes + byteArrayOf(0))
    }

    @Test fun exactMarkerCapabilityCensusAndUnallocatedHighBitsAreStrict() {
        val wire = Wire(); val bytes = wire.document(Spec())
        assertNotNull(read(bytes))
        for (marker in listOf(0x20, 0x42, 0x43, 0x60, 0x61, 0x80, 0x81, 0xa1, 0xc0, 0xc1, 0xff))
            reject("whole marker is exact: $marker", changed(bytes, wire.at.getValue("table0.marker"), marker))
        reject("M cannot acquire caption policy", Wire('M', 0).document(Spec()))
        reject("31 without occurrence", Wire().document(Spec(marker = 1)))
        reject("legacy41 does not satisfy31 census", Wire().document(Spec(marker = 0x41)))
        reject("absent Table does not satisfy31 census", Wire().document(null))
        reject("missing wide capability", changed32(bytes, 4, 0))
        for (bit in listOf(10, 11, 23, 24, 25, 26, 27, 28, 29, 30))
            reject("unallocated bit $bit", changed32(bytes, 4, captionBit or (1L shl bit)))
        reject("unfulfilled old capability retains its census", changed32(bytes, 4, captionBit or 0x10000L))
    }

    @Test fun markedTailRejectsBadBooleanLabelsUtf8LengthAndTruncation() {
        val wire = Wire(); val bytes = wire.document(Spec())
        reject("strict bool", changed(bytes, wire.at.getValue("table0.collapsed"), 2))
        for (spec in listOf(Spec(expand = ""), Spec(collapse = ""), Spec(expand = "a\nb"), Spec(collapse = "\u007f")))
            reject("shared label domain", Wire().document(spec))
        reject("strict UTF-8", changed(bytes, wire.at.getValue("table0.expand.bytes"), 0xff))
        reject("32MiB string limit before allocation", changed32(bytes, wire.at.getValue("table0.expand"), 32L * 1024 * 1024 + 1))
        val tail = wire.at.getValue("table0.tail"); val end = wire.at.getValue("table0.end")
        for (cut in listOf(tail, tail + 1, end - 1)) reject("truncated marked tail $cut", bytes.copyOf(cut))
        reject("marked tail cannot be removed", bytes.copyOfRange(0, tail) + bytes.copyOfRange(end, bytes.size))
    }

    @Test fun decodedPolicyRequiresCaptionCellsAndOrdinarySameOwnerShape() {
        for (spec in listOf(Spec(caption = emptyList()), Spec(caption = emptyList(), rich = emptyList()),
            Spec(rich = listOf("Duplicate")), Spec(rows = 0), Spec(cells = 0), Spec(inline = true)))
            reject("caption owner shape $spec", Wire().document(spec))
        // A valid policy in another Table does not change an ordinary empty Table's semantics.
        val decoded = tables(Wire().document(Spec(), Spec(marker = 1, caption = emptyList(), rows = 0)))
        assertTrue(decoded[1]!!.caption.isEmpty()); assertTrue(decoded[1]!!.rows.isEmpty())
        assertNull(decoded[1]!!.captionDisclosure)
    }

    /** Tiny exact budget controls on the decoder Reader/visitor, avoiding million-row fixtures. */
    private fun readTableWithBudget(spec: Spec, budget: Int): Pair<Table?, Int> {
        val type = BlobDecoder::class.java.declaredClasses.single { it.simpleName == "Reader" }
        val reader = type.getDeclaredConstructor(ByteArray::class.java).apply { isAccessible = true }
            .newInstance(Wire().tableBytes(spec))
        fun bool(name: String) { type.getDeclaredField(name).apply { isAccessible = true }.setBoolean(reader, true) }
        for (name in listOf("explanations", "colors", "spanBackgrounds", "nestedTables", "cellBlocks",
            "fontScales", "fontScaleBases", "tableStyles", "inlineImages", "targetFragments", "tooltips",
            "imageMaps", "tableFlows", "containerFonts", "rubySpans", "inlinePaddingGroups", "inlineActionGroups")) bool(name)
        bool("tableCaptionDisclosures")
        val remaining = type.getDeclaredField("remainingItems").apply { isAccessible = true }
        remaining.setInt(reader, budget)
        val result = type.getDeclaredMethod("table", Int::class.javaPrimitiveType!!).apply { isAccessible = true }
            .invoke(reader, 1) as Table?
        val buffer = type.getDeclaredField("buffer").apply { isAccessible = true }.get(reader) as ByteBuffer
        assertFalse("table slice consumed", buffer.hasRemaining())
        return result to remaining.getInt(reader)
    }

    private fun visitWithBudget(table: Table, budget: Int): Int {
        val visitor = PresentationSpanVisitor { _, _ -> }
        val remaining = PresentationSpanVisitor::class.java.getDeclaredField("remaining").apply { isAccessible = true }
        remaining.setInt(visitor, budget); visitor.table(table)
        return remaining.getInt(visitor)
    }

    @Test fun captionPolicyCostsExactlyOneItemInWireAndModelWithoutHidingAnyRow() {
        // Caption span + two rows + two Cells + two original row spans = seven, plus one policy.
        assertEquals(0, visitWithBudget(model(null), 7))
        assertEquals(0, visitWithBudget(model(), 8))
        invalid("model one-short") { visitWithBudget(model(), 7) }
        assertEquals(0, readTableWithBudget(Spec(marker = 1), 7).second)
        val decoded = readTableWithBudget(Spec(), 8)
        assertEquals(0, decoded.second); assertEquals(sourceRows(), decoded.first!!.rows)
        invalid("wire one-short") { readTableWithBudget(Spec(), 7) }
        invalid("wire no policy item available") { readTableWithBudget(Spec(), 0) }
    }

    @Test fun nestedCaptionOwnersRetainSharedDepthLimitAndRecursiveCensus() {
        fun chain(depth: Int): Spec {
            var spec = Spec()
            repeat(depth - 1) { spec = Spec(marker = 1, child = spec) }
            return spec
        }
        val entry = read(Wire().document(chain(MaxTableDepth)))
        val depths = mutableListOf<Int>()
        PresentationSpanVisitor { _, _ -> }.apply { onTable = { _, depth, _ -> depths.add(depth) } }
            .blocks(entry.sections.single().blocks)
        assertEquals((1..MaxTableDepth).toList(), depths)
        reject("caption cannot reset table depth", Wire().document(chain(MaxTableDepth + 1)))
    }
}
