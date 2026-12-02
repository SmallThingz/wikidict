package app.smallthingz.dict

import org.junit.Assert.assertEquals
import org.junit.Test

class DefinitionQuotationMarkersTest {
    private fun samuel(): Entry {
        val bytes = javaClass.getResourceAsStream("/definition-quotation/Samuel.dpr")!!.use { it.readBytes() }
        return BlobDecoder.decode(bytes, "Samuel", "language", "Gaelg", "gv", "gvwiktionary-20261001")
    }

    private fun marker(entry: Entry, index: Int): String {
        val row = entry.readingRows.single { it.key == "block-1-$index" }
        return DefinitionQuotationMarkers(entry).prefix(row.block!!, row.key)
    }

    private fun replaceBlock(entry: Entry, index: Int, block: Block): Entry =
        entry.copy(sections = entry.sections.mapIndexed { i, section ->
            if (i != 1) section else section.copy(blocks = section.blocks.toMutableList().apply { set(index, block) })
        })

    @Test fun decodedSamuelOwnsTwoQuotationOccurrences() {
        val entry = samuel()
        val marks = DefinitionQuotationMarkers(entry)
        val sense = entry.organization!!.lexemes.single().definitions.first()
        assertEquals(1, sense.block)
        assertEquals(listOf(2, 3), sense.quotations)
        for (row in entry.readingRows) {
            val block = row.block ?: continue
            val expected = if (row.key in setOf("block-1-2", "block-1-3")) "• " else blockPrefix(block)
            assertEquals(expected, marks.prefix(block, row.key))
        }
        val quote = entry.readingRows.single { it.key == "block-1-2" }.block!!
        assertEquals("│ ", marks.prefix(quote.copy(), "block-1-2"))
        assertEquals("│ ", marks.prefix(quote, "block-1-3"))
        assertEquals("│ ", marks.prefix(quote, "block-1-2/block-0"))
        assertEquals("│ ", marks.prefix(quote, null))
    }

    @Test fun preservesUnattachedExamplesAndNumberedQuotations() {
        val entry = samuel()
        val quote = entry.sections[1].blocks[2]
        assertEquals("│ ", marker(entry.copy(organization = null), 2))
        val example = replaceBlock(entry, 2, quote.copy(kind = "example", listPath = "#:"))
        assertEquals("│ ", marker(example, 2))
        assertEquals("• ", marker(example, 3))
        assertEquals("│ ", marker(replaceBlock(entry, 2, quote.copy(number = "A")), 2))
        assertEquals("│ ", marker(replaceBlock(entry, 2, quote.copy(depth = 3)), 2))
        assertEquals("│ ", marker(replaceBlock(entry, 1, entry.sections[1].blocks[1].copy(listPath = "")), 2))
        val interrupted = replaceBlock(entry, 2, entry.sections[1].blocks[4])
        assertEquals("│ ", marker(interrupted, 3))
    }

    @Test fun preservesSameBlockOutsideItsDeclaredAddress() {
        val entry = samuel()
        val organization = entry.organization!!
        val lexeme = organization.lexemes.single()
        val first = lexeme.definitions.first()
        val sections = entry.sections.toMutableList()
        val blocks = sections[1].blocks.toMutableList()
        blocks[3] = blocks[2]
        sections[1] = sections[1].copy(blocks = blocks)
        val onlyFirst = lexeme.copy(definitions = listOf(first.copy(quotations = listOf(2)), lexeme.definitions.last()))
        val partial = entry.copy(sections = sections, organization = organization.copy(lexemes = listOf(onlyFirst)))
        assertEquals("• ", marker(partial, 2))
        assertEquals("│ ", marker(partial, 3))
    }
}
