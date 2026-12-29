package app.smallthingz.dict

import java.io.ByteArrayOutputStream
import org.junit.Assert.*
import org.junit.Test

/** Explicitly constructed wire controls. No producer or genuine Sun fixture is reconstructed. */
class PrincipalViewportAndCellPaintDecoderTest {
    private data class Fixture(val bytes: ByteArray, val marks: Map<String, Int>)
    private class Wire {
        val out = ByteArrayOutputStream()
        val marks = linkedMapOf<String, Int>()
        fun mark(name: String) { check(marks.put(name, out.size()) == null) }
        fun byte(v: Int) { out.write(v) }
        fun u16(v: Int) { repeat(2) { byte(v ushr (8 * it)) } }
        fun u32(v: Long) { repeat(4) { byte((v ushr (8 * it)).toInt()) } }
        fun string(v: String) { val b = v.toByteArray(Charsets.UTF_8); u32(b.size.toLong()); out.write(b) }
        fun rgb(v: Int) { byte(v ushr 16); byte(v ushr 8); byte(v) }
        fun finish() = Fixture(out.toByteArray(), marks.toMap())
    }

    private fun fixture(principal: Boolean = false, inherited: Long = 0L,
        heading: Boolean = false, principalPresent: Boolean = true, paintTag: Int = 1,
        day: String = "#112233", dark: Int = 0x010203, print: Int = 0xa0b0c0,
        cellStyle: Boolean = false, threshold: Long = 639): Fixture = Wire().run {
        out.write((if (principal) "DPRc" else "DPRM").toByteArray(Charsets.US_ASCII))
        if (principal) { u32(inherited); byte(2) }
        fun span(text: String, kind: Int = 0) {
            byte(kind); byte(0); byte(0)
            listOf(text, "", "", "", "", "", "").forEach(::string)
            repeat(6) { byte(0) } // foreground, background, font fields, image, target fragment, tooltip
            if (principal) repeat(3) { byte(0) } // ruby, padding group, action group
        }
        fun margins() {
            byte(1); byte(0); u32(0); byte(0)
            byte(1); byte(0); u32(0); byte(0)
        }
        fun principalPolicy() {
            mark("threshold"); u32(threshold); byte(1); string("test")
            mark("narrowDisplay")
            listOf(1, 1, 1, 1, 1, 1).forEach(::byte); margins()
            listOf(0, 0, 0, 0, 0, 1).forEach(::byte); margins()
        }
        fun table() {
            byte(1); byte(0) // table present, no legacy geometry
            u32(1); span("caption")
            u32(1); u32(1); byte(1); u16(1); u16(1)
            mark("paintTag"); byte(paintTag)
            if (paintTag != 0) string(day)
            if (paintTag in 2..4) {
                mark("rgb")
                if ((paintTag - 1) and 1 != 0) rgb(dark)
                if ((paintTag - 1) and 2 != 0) rgb(print)
            }
            u32(1); span("Body")
            byte(0); byte(0) // nested table, ordered cell blocks
            if (cellStyle) { byte(1); byte(4); byte(1) } else byte(0)
            byte(0); byte(0) // table style, rich caption
            if (principal) {
                mark("principalPresence"); byte(if (principalPresent) 1 else 0)
                if (principalPresent) principalPolicy()
            }
        }
        fun block(kind: Int) {
            val isHeading = kind == 9
            byte(kind); byte(0); byte(if (isHeading) 2 else 0)
            when (kind) {
                9 -> { u32(2); span("Title"); span("\n", 3) }
                0 -> { u32(1); span("Columns") }
                else -> u32(0)
            }
            byte(0); string(""); string("")
            if (kind == 12) table() else byte(0)
            string(if (isHeading) "Title" else ""); string("")
            repeat(4) { byte(0) } // block alignment/style, Figure, flow
            if (inherited and 4096L != 0L) {
                if (kind == 12) mark("tableBreak")
                byte(if (kind == 0) 1 else 0)
            }
        }
        u32(0) // display
        u32(1); byte(2); string("Title"); string("Title"); string("")
        if (inherited and (1L shl 30) != 0L) { mark("destination"); string(if (heading) "toc" else "") }
        val columns = inherited and 4096L != 0L
        u32(1L + (if (heading) 1 else 0) + (if (columns) 1 else 0))
        if (heading) block(9)
        if (columns) block(0)
        block(12)
        repeat(5) { u32(0) } // preamble, lexemes, unassigned organization, references, media
        if (principal) byte(0) // unchanged P feature census
        finish()
    }
    private fun wrap(f: Fixture, flag: Int = 1): ByteArray =
        "DPRd".toByteArray(Charsets.US_ASCII) + byteArrayOf(flag.toByte()) + f.bytes
    private fun decode(b: ByteArray) = BlobDecoder.decode(b, "constructed", "supplemental", null, "")
    private fun table(b: ByteArray) = checkNotNull(decode(b).sections.single().blocks.last().table)
    private fun refuses(b: ByteArray) { assertThrows(Exception::class.java) { decode(b) } }

    @Test fun principalArmPreservesBoxesHeadingAndColumnCensuses() {
        val h = fixture(principal = true, inherited = 1L shl 30, heading = true)
        val entry = decode(h.bytes)
        assertEquals("toc", entry.sections.single().headingContentDestination)
        val t = checkNotNull(entry.sections.single().blocks.last().table)
        assertEquals("caption", t.caption.single().text); assertEquals("Body", t.rows.single().single().spans.single().text)
        val p = checkNotNull(t.principalViewport)
        assertEquals(639L, p.maxViewportWidthPx); assertEquals("test", p.language)
        assertEquals(TableContainingDirection.Rtl, p.containingDirection)
        assertEquals(TablePrincipalDisplay.Block, p.atViewport(639f).display)
        assertEquals(TablePrincipalDisplay.Table, p.atViewport(639.5f).display)
        assertNotNull(table(fixture(principal = true).bytes).principalViewport)
        val columnFixture = fixture(principal = true, inherited = 4096)
        val blocks = decode(columnFixture.bytes).sections.single().blocks
        assertEquals(listOf("paragraph", "table"), blocks.map { it.kind })
        assertEquals(ColumnBreakInside.Auto, blocks.first().columnBreakInside)
        assertNull(blocks.last().columnBreakInside)
        assertNotNull(blocks.last().table?.principalViewport)
        val badTable = columnFixture.bytes.copyOf()
        badTable[columnFixture.marks.getValue("tableBreak")] = 1
        refuses(badTable)
        refuses(fixture(principal = true, inherited = 1L shl 30, heading = false).bytes)
        refuses(fixture(principal = true, principalPresent = false).bytes)
        for (bound in listOf(0L, 16777217L)) refuses(fixture(principal = true, threshold = bound).bytes)
        val wrongBox = h.bytes.copyOf(); wrongBox[h.marks.getValue("narrowDisplay")] = 0
        refuses(wrongBox)
        for (census in listOf(0, 1, 3, 4, 5, 6, 7, 0x82)) {
            val bad = h.bytes.copyOf(); bad[8] = census.toByte(); refuses(bad)
        }
        for (flags in listOf(0L, 0x02000000L, 0x40001000L, 0x40000004L, 0xffffffffL)) {
            val bad = h.bytes.copyOf()
            repeat(4) { bad[4 + it] = (flags ushr (8 * it)).toByte() }
            refuses(bad)
        }
        refuses(h.bytes + byteArrayOf(0))
    }

    @Test fun paintEnvelopeUsesBigEndianChannelsAndPreservesOldCellStyle() {
        for (tag in 2..4) {
            val cell = table(wrap(fixture(paintTag = tag, cellStyle = true))).rows.single().single()
            assertEquals("#112233", cell.background); assertEquals(CellTextAlign.Center, cell.style!!.textAlign)
            val colors = checkNotNull(cell.style!!.backgroundAlternates)
            assertEquals(if ((tag - 1) and 1 != 0) 0x010203 else null, colors.dark)
            assertEquals(if ((tag - 1) and 2 != 0) 0xa0b0c0 else null, colors.print)
        }
        val black = table(wrap(fixture(paintTag = 4, dark = 0, print = 0))).rows.single().single()
        assertEquals(0, black.style!!.backgroundAlternates!!.dark)
        assertEquals(0, black.style!!.backgroundAlternates!!.print)
        val p = fixture(principal = true, inherited = 1L shl 30, heading = true, paintTag = 4)
        val nested = decode(wrap(p))
        assertEquals("toc", nested.sections.single().headingContentDestination)
        assertNotNull(nested.sections.single().blocks.last().table!!.principalViewport)
    }

    @Test fun oldTagsStayOldAndEmptyRepeatedUnknownEnvelopesRemainRefused() {
        for (tag in 0..1) {
            val f = fixture(paintTag = tag)
            val c = table(f.bytes).rows.single().single()
            assertEquals(if (tag == 0) null else "#112233", c.background)
            assertNull(c.style)
            refuses(wrap(f)) // Claiming DPRd requires an actual alternate cell.
        }
        for (tag in 2..4) refuses(fixture(paintTag = tag).bytes)
        val good = fixture(paintTag = 4)
        for (flag in listOf(0, 2, 255)) refuses(wrap(good, flag))
        refuses("DPRd".toByteArray() + byteArrayOf(1) + wrap(good))
        refuses(wrap(fixture(paintTag = 5)))
        refuses(wrap(fixture(paintTag = 2, day = "#ABCDEF")))
        refuses(wrap(fixture(paintTag = 2, day = "#00000000")))
        refuses("DPRd".toByteArray() + byteArrayOf(1))
        refuses(wrap(good).copyOf(5 + good.marks.getValue("rgb") + 2))
        refuses("DPRe".toByteArray() + byteArrayOf(1) + good.bytes)
        refuses("DPRd".toByteArray() + byteArrayOf(1) + "DPRe".toByteArray() + byteArrayOf(1) + good.bytes)
        // DPRc native cell-height/empty-Phonos arms are deliberately outside this receiver.
        for (census in listOf(1, 4, 5, 7)) {
            val nativeArm = fixture(principal = true).bytes.copyOf(); nativeArm[8] = census.toByte()
            refuses(nativeArm)
        }
    }
}
