package app.smallthingz.dict

import org.junit.Assert.*
import org.junit.Test

class HeadingContentDestinationTest {
    private fun fixture() = checkNotNull(javaClass.getResourceAsStream("/za-cungzcoj.dpra")).use { it.readBytes() }
    private fun decode(bytes: ByteArray) = BlobDecoder.decode(bytes, "Cungzcoj", "language", "Vahcuengh", "za")

    @Test fun compiledContentIdAndGeneratedIdsShareOneRichHeading() {
        val entry = decode(fixture())
        val section = entry.sections.single { it.headingContentDestination == "toc" }
        val row = entry.readingRows.single { it.heading === section }
        assertSame(section.blocks.first(), row.headingBlock)
        val visible = section.headingDisplaySpans(checkNotNull(row.headingBlock))
        assertEquals(section.title, visible.joinToString("") { it.text + it.trail })
        assertTrue(visible.any { it.kind == "link" && it.target == "Vahcuengh" })
        assertFalse(entry.readingRows.any { it.block === row.headingBlock })
        for ((id, kind) in listOf("toc" to HeadingAnchorKind.Content,
                "Vahcuengh_(za)" to HeadingAnchorKind.Primary,
                "Vahcuengh_.28za.29" to HeadingAnchorKind.Fallback)) {
            val dest = checkNotNull(headingDestination(entry, "#$id"))
            assertEquals(row.key, dest.rowKey)
            assertTrue(dest.compiledId)
            assertEquals(HeadingAnchorSelection(id, kind, null), dest.anchorMatch)
        }
        assertNull(headingDestination(entry, "#TOC"))
        assertNull(headingDestination(entry, "#toccolours"))
    }

    @Test fun contentIdRequiresExactCarrierAndUniqueDestination() {
        val entry = decode(fixture())
        val owned = entry.sections.last()
        fun checkId(id: String) = entry.copy(sections = entry.sections.dropLast(1) + owned.copy(headingContentDestination = id))
        for (id in listOf(owned.anchor, owned.anchorFallback, "has space", "x\u007f", "x\ud800", "é".repeat(128))) {
            assertThrows(IllegalArgumentException::class.java) { checkId(id) }
        }
        assertEquals("heading-1", headingScrollKey(checkId("犬".repeat(85)), "#" + "犬".repeat(85)))
        assertThrows(IllegalArgumentException::class.java) { entry.copy(sections = listOf(owned, owned)) }
        assertThrows(IllegalArgumentException::class.java) { owned.copy(title = owned.title + "!") }
        val heading = owned.blocks.first()
        assertThrows(IllegalArgumentException::class.java) {
            owned.copy(blocks = listOf(heading.copy(spans = heading.spans.dropLast(1))))
        }
    }

    @Test fun wideFlagRequiresPresentDestination() {
        val bytes = fixture()
        val id = byteArrayOf(3, 0, 0, 0, 116, 111, 99)
        val pos = (0..bytes.size-id.size).single { at -> id.indices.all { bytes[at+it] == id[it] } }
        val unowned = bytes.copyOfRange(0, pos) + ByteArray(4) + bytes.copyOfRange(pos+id.size, bytes.size)
        assertThrows(IllegalArgumentException::class.java) { decode(unowned) }
    }
}
